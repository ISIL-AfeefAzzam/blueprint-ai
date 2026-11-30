# Couchbase Autonomous Operator — Kasten Blueprint

## Pattern

**Pattern 4 — Database dump or snapshot on a permanent Keeper PVC (PVC mounted by keeper)**

A dedicated `cb-example-keeper` Deployment mounts the `cb-example-keeper` PVC permanently.
The `backupPrehook` uses `KubeExec` to run `cbbackupmgr backup` inside the keeper pod,
which connects to the Couchbase cluster over the network and writes an incremental backup to
`/backup/data/kasten-repo`. Kasten then snapshots both the data PVC and the backup PVC.

On restore, the `restorePrehook` first pauses the CouchbaseCluster and stops the operator, the
admission controller, the keeper and the Couchbase pods (Kasten 9.0.10 and later; see
[Restore](#restore)). Kasten then restores the PVCs and the Deployments from the restore point.
The `restorePosthook` then:
1. Resumes the CouchbaseCluster (`spec.paused=false`)
2. Waits for the Couchbase pods to be `Ready` and the cluster to be `Available`, then for the REST API
3. Runs `cbbackupmgr restore` from the keeper pod to replay all backup data into Couchbase

**Why this pattern?**
- Couchbase pods are managed directly by the operator (no StatefulSet to modify).
  A keeper Deployment is the natural isolation boundary.
- `cbbackupmgr` is available inside the `couchbase/server` image already used by the cluster —
  no custom image is needed for the keeper.
- The backup PVC pre-exists at Kasten discovery time, so it is included in the restore point
  without needing a BackupAction preHook.
- The keeper Deployment provides a stable BlueprintBinding target, satisfying the
  Single Responsibility Principle (SRP) and Open/Closed Principle (OCP).

**Naming convention and multi-keeper support**

The keeper Deployment and its PVC are named after the workload they serve, suffixed with
`-keeper` (`cb-example-keeper` for the `cb-example` cluster). When multiple Couchbase clusters
exist in the same namespace, deploy one keeper per cluster following the same convention.

The BlueprintBinding targets the label `couchbase-keeper: "true"` — not a specific deployment
name — so a single binding covers every keeper in the fleet. Each keeper's `env:` block carries
`USERNAME`, `PASSWORD`, and `CLUSTER` for its specific cluster. `KubeExec` phases inherit these
variables from the pod environment, so the blueprint needs no `objects:` block and no per-cluster
ConfigMap or Secret reference.

**Backup is incremental:** `cbbackupmgr` performs a full backup on the first run,
then incremental backups on subsequent runs. Each restore replays the full chain
from the archive, giving a consistent point-in-time view.

---

## Versions

| Component | Version |
|---|---|
| Kubernetes | 1.33 (EKS) |
| Kasten | 9.0.11 |
| Couchbase Operator Helm chart | `couchbase-operator-2.90.0` |
| Couchbase Operator | 2.9.0 |
| Couchbase Server | 7.6.6 |
| Storage class | `ebs-sc` (AWS EBS CSI, gp3), VolumeSnapshotClass `ebs-vsc` |
| Tool image (`KubeTask` phases) | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../images/kasten-tools/Dockerfile)) |
| Keeper image | `couchbase/server:7.6.6` (no custom image) |

> **Kasten 9.0.10 or later is needed for the automatic restore preparation** (`restorePrehook`).
> Check your version with `helm ls -n kasten-io` (or, on OpenShift,
> `kubectl get csv -n kasten-io`). On an older Kasten, the backup and the `restorePosthook` work
> as before, but Kasten ignores `restorePrehook`: follow the manual steps in
> [Restore](#restore) before each restore.

---

## Prerequisites

### Install the Couchbase Autonomous Operator

```bash
# Add the Couchbase Helm repository
helm repo add couchbase https://couchbase-charts.storage.googleapis.com/
helm repo update

# Install the operator and the admission controller into the application namespace.
# install.couchbaseCluster=false: by default the chart also deploys a sample cluster,
# which this example does not use (it creates cb-example below).
helm install couchbase-operator couchbase/couchbase-operator \
  --version 2.90.0 \
  --namespace couchbase-test \
  --create-namespace \
  --set install.couchbaseCluster=false
```

> The operator and the admission controller run in the **same namespace** as the cluster here,
> so Kasten backs them up and restores them with it. The `restorePrehook` stops them before the
> restore, and Kasten starts them again when it restores their Deployments.

### Deploy the Couchbase Cluster

Create the admin secret and the CouchbaseCluster:

```bash
kubectl create secret generic cb-example-auth \
  --namespace couchbase-test \
  --from-literal=username=Administrator \
  --from-literal=password=password

kubectl apply -n couchbase-test -f - <<'EOF'
apiVersion: couchbase.com/v2
kind: CouchbaseCluster
metadata:
  name: cb-example
  namespace: couchbase-test
spec:
  image: couchbase/server:7.6.6
  security:
    adminSecret: cb-example-auth
  buckets:
    managed: true
  servers:
  - name: all-services
    size: 1
    services: [data, index, query]
    volumeMounts:
      default: data
  volumeClaimTemplates:
  - metadata:
      name: data
    spec:
      storageClassName: ebs-sc   # adapt to your cluster — see note below
      resources:
        requests:
          storage: 5Gi
  networking:
    exposeAdminConsole: false
EOF

# Wait for the cluster to become available
kubectl wait couchbasecluster cb-example -n couchbase-test \
  --for=jsonpath='.status.conditions[?(@.type=="Available")].status=True' \
  --timeout=300s
```

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment.
> Replace it with a CSI storage class that supports snapshots on your cluster
> (e.g. `managed-csi` on AKS, `standard-rwo` on GKE).
> The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (e.g. `gp2` on AWS) — they do not support CSI snapshots.

### Create test data

```bash
# Create the bucket. The cluster has buckets.managed=true, so the operator creates in
# Couchbase every CouchbaseBucket of the namespace.
kubectl apply -n couchbase-test -f - <<'EOF'
apiVersion: couchbase.com/v2
kind: CouchbaseBucket
metadata:
  name: default
spec:
  memoryQuota: 100Mi
EOF

CB_POD=$(kubectl get pod -n couchbase-test -l couchbase_cluster=cb-example -o jsonpath='{.items[0].metadata.name}')

# Wait until the bucket exists in Couchbase, then create a primary index (needed by SELECT)
until kubectl exec -n couchbase-test $CB_POD -- curl -sf -u Administrator:password \
  http://localhost:8091/pools/default/buckets/default -o /dev/null; do sleep 5; done
kubectl exec -n couchbase-test $CB_POD -- \
  /opt/couchbase/bin/cbq -u Administrator -p password -e http://localhost:8093 \
  --script='CREATE PRIMARY INDEX ON `default`;'

# Create JSON documents in the default bucket

kubectl exec -n couchbase-test $CB_POD -- \
  /opt/couchbase/bin/cbq -u Administrator -p password -e http://localhost:8093 \
  --script="UPSERT INTO \`default\` (KEY, VALUE)
    VALUES ('user:alice', {'name':'Alice','role':'admin'}),
    VALUES ('user:bob', {'name':'Bob','role':'dev'}),
    VALUES ('user:carol', {'name':'Carol','role':'ops'});"

# Verify
kubectl exec -n couchbase-test $CB_POD -- \
  curl -s -u Administrator:password \
  "http://localhost:8093/query/service" \
  -d 'statement=SELECT * FROM `default`' | python3 -m json.tool
```

### Deploy the backup keeper

```bash
# Create the backup PVC and the keeper Deployment (credentials are injected via env vars)
kubectl apply -f keeper.yaml
```

### Deploy the blueprint and BlueprintBinding

```bash
kubectl apply -f blueprint.yaml
kubectl apply -f blueprintbinding.yaml
```

---

## Blueprint actions

| Action | Phase | Function | Description |
|---|---|---|---|
| `backupPrehook` | `cbBackup` | `KubeExec` | Creates backup repo if absent; runs `cbbackupmgr backup` (full on first run, incremental on subsequent runs) inside the keeper pod. Uses `$USERNAME`, `$PASSWORD`, `$CLUSTER` env vars injected into the keeper container. Calls `sync` after backup completes to flush the OS page cache to the EBS volume — without this, cbbackupmgr's sqlite index files may be 0-byte on the snapshot, causing "invalid Rift index" errors on restore. |
| `backupPosthook` | `cbVerify` | `KubeExec` | Runs `cbbackupmgr info` to confirm the backup was written to the PVC before Kasten takes the PVC snapshot. |
| `restorePrehook` | `stopCluster` | `KubeTask` | **Kasten 9.0.10+.** Runs before Kasten changes anything, and only if the keeper Deployment exists in the target namespace. Derives the cluster name from the keeper name, then: (1) sets `spec.paused=true` on the CouchbaseCluster while the admission controller still runs; (2) scales the operator and the admission controller Deployments to 0; (3) scales the keeper to 0; (4) deletes the Couchbase pods; (5) waits up to 180 s for each group of pods to go away, force-deletes what is left, and **exits 1 if a pod is still there**. Idempotent: on a second run, a cluster already paused, Deployments already at 0 and pods already gone are accepted. |
| `restorePosthook` | `resumeCluster` | `KubeTask` | Derives the cluster name from the keeper Deployment name (strips `-keeper` suffix), patches `spec.paused=false`, then polls (up to 10 min) until **every Couchbase pod is `Ready`** and the cluster is `Available`. The pod check matters: right after a restore, `Available` still holds the value saved before the restore. A Couchbase pod is `Ready` only when the operator sets its readiness gate and port 8091 answers. **Exits 1** with a clear message if that does not happen. |
| `restorePosthook` | `cbRestore` | `KubeExec` | Polls the Couchbase REST API until it accepts connections (up to 5 min), and **exits 1** with the last HTTP code if it never does (`000`: no connection, `401`: wrong credentials). Clears stale archive locks, then runs `cbbackupmgr restore --force-updates --restore-partial-backups --purge` from the keeper pod. `--purge` clears any incomplete restore-progress state left in the backup PVC by a previous failed attempt. Uses `$USERNAME`, `$PASSWORD`, `$CLUSTER` env vars from the keeper container. |

---

## Backup

Create a policy that selects the namespace and uses a Location profile for the Kanister
actions, then run it:

```bash
kubectl apply -f - <<'EOF'
apiVersion: config.kio.kasten.io/v1alpha1
kind: Policy
metadata:
  name: couchbase-blueprint-policy
  namespace: kasten-io
spec:
  frequency: '@onDemand'
  selector:
    matchExpressions:
      - key: k10.kasten.io/appNamespace
        operator: In
        values: [couchbase-test]
  actions:
    - action: backup
      backupParameters:
        profile:
          name: <LOCATION_PROFILE>
          namespace: kasten-io
EOF

kubectl create -f - <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-couchbase-
  namespace: kasten-io
spec:
  subject:
    kind: Policy
    name: couchbase-blueprint-policy
    namespace: kasten-io
EOF
```

---

## Restore

### What happens

The operator, the admission controller and the keeper run in the application namespace, so they
are in the restore point. An in-place restore runs in this order:

1. **`restorePrehook`** (Kasten 9.0.10+) pauses the CouchbaseCluster, then stops the operator,
   the admission controller, the keeper and the Couchbase pods. The order matters:
   - the pause needs the admission controller, because the admission controller checks every
     change to a CouchbaseCluster (its webhook has `failurePolicy: Fail`);
   - the Couchbase pods are deleted only after the operator is stopped, so nothing can start a
     Couchbase pod again on the old PVCs.

   If the pods do not go away within the timeout, the hook fails, and Kasten stops the restore
   **before** it changes anything.
2. **Kasten** replaces the PVCs with the ones from the restore point, and restores the
   Deployments with their original replica counts. The operator and the admission controller
   start again.
3. **`restorePosthook`** sets `spec.paused=false`, waits for the Couchbase pods to be `Ready`, then
   for the REST API, then replays the backup with `cbbackupmgr restore` from the keeper. If a
   wait runs out, or `cbbackupmgr restore` fails, the phase fails and the `RestoreAction` is
   `Failed`: a restore that did not replay the data never reports `Complete`.

No manual step is needed. Start the restore from the Kasten dashboard, or:

```bash
NAMESPACE=couchbase-test
kubectl get restorepoint -n $NAMESPACE        # pick the restore point to use
kubectl create -f - --validate=false <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: couchbase-restore-
  namespace: $NAMESPACE
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: <RESTORE_POINT_NAME>
    namespace: $NAMESPACE
  targetNamespace: $NAMESPACE
EOF
```

### Test results (Kasten 9.0.11, EKS 1.33)

Two in-place restores of the same restore point. Before each one, we deleted `user:alice` and
changed the `role` of `user:bob`. All Kasten operations used a `RunAction` or a `RestoreAction`.

| | Restore 1: no manual step | Restore 2: the manual steps were run first |
|---|---|---|
| State before the restore | Everything running | Deployments at 0, no pod |
| `restorePrehook` | Ran, 35 s. Paused the cluster, scaled the operator, admission controller and keeper to 0, deleted `cb-example-0000`. The keeper pod took 28 s to stop. | Ran, 5 s. The pause was refused (`failed calling webhook "couchbase-operator-couchbase-admission-controller..."`), the operator was already at 0, so the hook printed a warning and went on. Nothing else to stop. |
| Couchbase pod created again by the operator | 2 min 30 s after the start | 1 min 51 s after the start |
| `restorePosthook` REST API wait | 11 attempts (about 100 s) | 8 attempts (about 70 s) |
| `RestoreAction` | `Complete`, 239 s | `Complete`, 157 s |
| After the restore | Replicas back to 1, cluster `Available`, not paused, 3 documents back as they were | Same |

Key lines from the `kanister-svc` log (restore 1):

```
Executing phase stopCluster
=== Couchbase restore pre-hook: stopping cluster cb-example in couchbase-test ===
CouchbaseCluster cb-example paused.
deployment.apps/couchbase-operator-couchbase-admission-controller scaled
deployment.apps/couchbase-operator-couchbase-operator scaled
deployment.apps/cb-example-keeper scaled
pod "cb-example-0000" deleted
Cluster cb-example, its operator and its keeper are stopped. Kasten can restore.
Completed phase stopCluster
...
Executing phase resumeCluster
Executing phase cbRestore
  Attempt 11/30: REST API is ready.
Restore completed successfully.
Completed phase cbRestore
```

> **`Available=True` alone does not prove much.** In the restores above, `resumeCluster` saw
> `Available=True` at its first attempt: the CouchbaseCluster status still held the value from
> before the restore, because the operator had not reconciled the cluster yet. The REST API wait in
> `cbRestore` was then the only real wait. `resumeCluster` now also waits for the Couchbase pods to
> be `Ready`.

#### After the change to `restorePosthook` (Kasten 9.0.11, EKS 1.33)

Two more in-place restores in a row of the same restore point, with no manual step. Before each
one, we deleted `user:alice` and changed the `role` of `user:bob`.

| | Restore 3 | Restore 4 |
|---|---|---|
| `resumeCluster` | 8 attempts. `Ready pods=0/1` while `Available` was still `True` from before the restore, then `Ready pods=1/1 Available=True` | 10 attempts, same picture |
| `cbRestore` REST API wait | Ready at attempt 1 | Ready at attempt 1 |
| `RestoreAction` | `Complete`, 210 s | `Complete`, 203 s |
| After the restore | 3 documents back as they were | Same |
| Backup after the restores | `cbBackup` and `cbVerify` ran, `RunAction` `Complete` | |

What makes the restore fail, tested by running `cbbackupmgr restore` by hand in the keeper:

| Situation | Result |
|---|---|
| Cluster host unreachable | Exit code 1, `failed to bootstrap client: failed to connect to any host(s)` |
| Wrong password | Exit code 1, the same message |
| Bucket missing in Couchbase | Exit code 1, transfer status `Failed` |
| Bucket created a second before (still warming up) | Waits by itself, then `Restore completed successfully` |
| REST API never answers (new check in `cbRestore`) | Exit code 1, `ERROR: the Couchbase REST API (...) did not answer within 5 minutes (last HTTP code: 000 ...)` |

So `cbbackupmgr restore` already failed the phase in these cases. Before the change, the REST
wait ran out silently, and the failure only showed after 5 minutes as a "check username and
password" message, which points to the wrong cause.

### When the hook does not run

Kasten calls `restorePrehook` only if the keeper Deployment exists in the target namespace. It
is **not** called after the namespace was deleted, or for a restore into a new namespace. There
is nothing to stop in those cases: no operator, no Couchbase pod and no old PVC exist yet.
**Not tested** with this blueprint.

### If a restore fails after the hook ran

Kasten does not undo the hook. If the restore fails after `restorePrehook` (for example, during
the volume restore), the cluster stays paused and the operator stays stopped. Run the restore
again, or start them again by hand:

```bash
NAMESPACE=couchbase-test
kubectl scale deployment -n $NAMESPACE --replicas=1 \
  -l 'app.kubernetes.io/name in (couchbase-operator,couchbase-admission-controller)'
kubectl rollout status deployment -n $NAMESPACE \
  -l app.kubernetes.io/name=couchbase-admission-controller
kubectl patch couchbasecluster cb-example -n $NAMESPACE --type=merge -p '{"spec":{"paused":false}}'
kubectl scale deployment cb-example-keeper -n $NAMESPACE --replicas=1
```

### Only on Kasten before 9.0.10 (the action is ignored there)

Kasten before 9.0.10 ignores `restorePrehook`. Stop everything by hand before you start the
restore. Otherwise the operator recreates Couchbase pods while Kasten replaces the PVCs, and the
restore times out:

```bash
NAMESPACE=couchbase-test
kubectl scale deployment --all -n $NAMESPACE --replicas=0
kubectl scale statefulset --all -n $NAMESPACE --replicas=0
kubectl wait pod --all -n $NAMESPACE --for=delete --timeout=120s 2>/dev/null || true
kubectl delete pod --all -n $NAMESPACE --force --grace-period=0 2>/dev/null || true
```

Then start the restore as above. Kasten restores the Deployments with their original replica
counts, and `restorePosthook` does the rest.

---

## Cleanup

### Remove the test namespace and workloads

```bash
# Delete the cluster and the bucket while the operator still runs
kubectl delete couchbasecluster cb-example -n couchbase-test
kubectl delete couchbasebucket default -n couchbase-test

# Remove the operator Helm release (operator and admission controller)
helm uninstall couchbase-operator -n couchbase-test

# Delete the namespace (also removes the keeper and the PVCs)
kubectl delete namespace couchbase-test

# Delete the policy
kubectl delete policy couchbase-blueprint-policy -n kasten-io
```

### Remove blueprint resources from kasten-io

```bash
kubectl delete blueprint couchbase-blueprint -n kasten-io
kubectl delete blueprintbinding couchbase-blueprintbinding -n kasten-io
```

### Remove Kasten restore points for this namespace

```bash
kubectl delete restorepointcontent \
  -l k10.kasten.io/appNamespace=couchbase-test
```

---

## Initial prompt

> Can you make a blueprint for Couchbase based on the installation described here
> https://docs.couchbase.com/operator/current/install-kubernetes.html
>
> A later follow-up prompt in the same effort:
>
> Can you retest the Couchbase solution end to end and start by cleaning up.
