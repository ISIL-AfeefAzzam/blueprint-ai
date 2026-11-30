# CNPG (CloudNativePG) — Kasten Blueprint

Backup and restore for [CloudNativePG](https://cloudnative-pg.io/) PostgreSQL clusters using
**Pattern 1: Fence and quiesce a replica**.

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.33` (EKS) |
| Kasten | `9.0.11` |
| CNPG Helm chart | `cloudnative-pg 0.28.3` |
| CNPG operator | `1.29.1` |
| PostgreSQL | `18.3` |
| Storage | AWS EBS CSI (`ebs-sc`, gp3) |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../images/kasten-tools/Dockerfile)) |

The blueprint was first developed on EKS `1.32` with Kasten `8.5.4` and CNPG `1.29.0`. It was
then validated on OpenShift `4.18.6` with Kasten `9.0.5` (without `restorePrehook`). The
`restorePrehook` action was added later, and the blueprint was validated again end-to-end on the
EKS cluster above. Nothing in `blueprint.yaml` is platform-specific — only the **operator
installation** needs an OpenShift adjustment, described in
[Prerequisites](#install-the-cnpg-operator).

> **On Kasten 9.0.10 or later there is no manual step before a restore.** The `restorePrehook`
> action deletes the `Cluster` CR for you. An older Kasten ignores the action: there you must
> delete the CR by hand before the restore (see
> [Preparation before a restore](#preparation-before-a-restore)).

## Pattern

**Pattern 1 — Fence and quiesce a replica.**
A standby replica's WAL replay is paused immediately before Kasten snapshots the PVCs.
This creates a guaranteed-consistent checkpoint on the replica with zero primary impact.
The quiesced replica's PVC snapshot is the sole source of truth for restore.

## How it works

### Backup

1. `backupPrehook` pauses WAL replay on a replica pod (`pg_wal_replay_pause()`).
2. Kasten snapshots **only the replica PVC** (configured via policy resource filter — see below).
3. `backupPosthook` resumes WAL replay (`pg_wal_replay_resume()`).

### Restore

1. `restorePrehook` deletes the CNPG `Cluster` CR and waits until its pods and PVCs are gone.
   The operator owns the pods and the PVCs, so deleting the CR removes them. Kasten then restores
   into a namespace with no CNPG objects left. Kasten calls this action only when the `Cluster`
   CR exists in the target namespace (in-place restore). After a namespace loss, or for a restore
   into a new namespace, there is nothing to delete and Kasten does not call it.
2. Kasten restores the replica PVC from the quiesced snapshot, with its original CNPG labels.
3. Kasten recreates the Cluster CR from the backup.
4. The CNPG operator detects the existing replica PVC with data (`latestGeneratedNode > 0`),
   **promotes it to primary automatically** — no `initdb` is run.
5. A fresh replica is created via streaming replication.
6. `restorePosthook` waits for the cluster condition `Ready`.

## Blueprint actions

| Action | What it does |
|---|---|
| `backupPrehook` | Finds a replica pod, pauses WAL replay (`pg_wal_replay_pause()`) |
| `backupPosthook` | Resumes WAL replay on the same replica (`pg_wal_replay_resume()`) |
| `restorePrehook` | Kasten 9.0.10+, in-place restore only. Deletes the `Cluster` CR, then waits (up to 10 minutes) until the CR, its pods and its PVCs (label `cnpg.io/cluster=<name>`) are gone. Exits with an error if they are still there after 10 minutes |
| `restorePosthook` | Waits for the cluster condition `Ready` (operator handles primary promotion automatically) |

## Preparation before a restore

On Kasten 9.0.10 or later there is nothing to do by hand.

Why the `Cluster` CR must go before the restore: CNPG owns the PVCs. While the CR and its pods
run, the old PVCs are in use and the operator keeps managing them. Once the CR is deleted, the
operator stops the pods and deletes the PVCs, and Kasten restores into an empty namespace.

`restorePrehook` does this. It is safe to run again: if the CR is already gone, it finds nothing
to delete and the wait ends at once. If the pods or PVCs are still there after 10 minutes, the
hook fails. Kasten tries a failing hook 3 times, then the restore fails before Kasten restores
anything. The CR is already deleted at that point: find out why the pods or PVCs stay (a
finalizer, a stuck volume detach), then run the restore again.

> **Only on Kasten before 9.0.10** (the `restorePrehook` action is ignored there): delete the CR
> by hand and wait until the pods and PVCs are gone before you create the `RestoreAction`:
>
> ```bash
> kubectl delete clusters.postgresql.cnpg.io pg-cluster -n cnpg-test
> kubectl wait pod -n cnpg-test -l cnpg.io/cluster=pg-cluster --for=delete --timeout=5m
> kubectl wait pvc -n cnpg-test -l cnpg.io/cluster=pg-cluster --for=delete --timeout=5m
> kubectl get pods,pvc -n cnpg-test   # must show nothing
> ```

## Kasten policy — PVC resource filter (required)

The backup policy **must** exclude the primary PVC so only the quiesced replica PVC is snapshotted.
Use `excludeResources` in `spec.actions[].backupParameters.filters`:

```yaml
apiVersion: config.kio.kasten.io/v1alpha1
kind: Policy
metadata:
  name: cnpg-backup-policy
  namespace: kasten-io
spec:
  comment: "CNPG backup - quiesced replica PVC only, primary excluded"
  frequency: "@onDemand"
  actions:
    - action: backup
      backupParameters:
        profile:
          name: <LOCATION_PROFILE>
          namespace: kasten-io
        filters:
          excludeResources:
            - matchLabels:
                cnpg.io/instanceRole: primary
  selector:
    matchExpressions:
      - key: k10.kasten.io/appNamespace
        operator: In
        values:
          - <APP_NAMESPACE>
```

This ensures Kasten snapshots only the quiesced replica PVC.
When triggering a RestoreAction, Kasten will restore the replica PVC only — the CNPG operator
then auto-promotes it to primary.

Check the filter did what you expect: after a backup there must be exactly **one** VolumeSnapshot,
and its source must be the replica PVC.

```bash
kubectl get volumesnapshot -n cnpg-test
# NAME                            READYTOUSE   SOURCEPVC      ...
# k10-csi-snap-4bc2xvswcwlbjqr4   true         pg-cluster-2   ...
```

## Prerequisites

### Install the CNPG operator

```bash
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm repo update cnpg
helm install cnpg cnpg/cloudnative-pg \
  --namespace cnpg-system \
  --create-namespace \
  --version 0.28.3 \
  --wait --timeout 3m
```

#### On OpenShift: the operator pod needs one extra value

The command above **fails on OpenShift**. The Helm chart sets a fixed UID and GID on the operator
container:

```yaml
containerSecurityContext:
  runAsUser: 10001
  runAsGroup: 10001
```

OpenShift gives every namespace its own range of allowed UIDs (written in the
`openshift.io/sa.scc.uid-range` annotation on the namespace) and the `restricted-v2` Security
Context Constraint only admits pods whose UID falls inside that range. `10001` is not in the range,
so the pod is never created and `helm install --wait` ends on a timeout:

```
Error: INSTALLATION FAILED: context deadline exceeded
```

The real reason is only visible in the ReplicaSet events, not in the Helm output:

```bash
kubectl get events -n cnpg-system --sort-by=.lastTimestamp
```

```
Error creating: pods "cnpg-cloudnative-pg-..." is forbidden: unable to validate against any
security context constraint: [... provider restricted-v2: .containers[0].runAsUser:
Invalid value: 10001: must be in the ranges: [1001120000, 1001129999] ...]
```

The fix is to remove the two fields and let OpenShift assign the UID and GID itself. The operator
is a Go binary that does not care which UID it runs under:

```bash
cat > cnpg-openshift-values.yaml <<'EOF'
# OpenShift: let the restricted-v2 SCC assign the UID and GID from the namespace range.
# The chart defaults (runAsUser/runAsGroup 10001) are outside that range and the pod is rejected.
containerSecurityContext:
  runAsUser: null
  runAsGroup: null
EOF

helm install cnpg cnpg/cloudnative-pg \
  --namespace cnpg-system \
  --create-namespace \
  --version 0.28.3 \
  -f cnpg-openshift-values.yaml \
  --wait --timeout 5m
```

Do **not** work around this by granting the `anyuid` SCC to the operator service account. That
raises the privileges of the operator for no benefit, while the values override keeps it under
`restricted-v2`.

> **The PostgreSQL cluster pods need nothing.** Only the operator Deployment is affected. The CNPG
> operator detects that it is running on OpenShift (the `SecurityContextConstraints` API is
> present) and leaves `runAsUser` and `runAsGroup` unset on the instance pods it creates, so
> `restricted-v2` assigns them a valid UID. The `Cluster` manifest below is the same on OpenShift
> as anywhere else.

### Deploy the blueprint and binding

```bash
kubectl apply -f blueprint.yaml
kubectl apply -f blueprintbinding.yaml
```

All hooks run in the shared `kasten-tools` image (`kanister-tools` plus `kubectl` and `jq`),
built from [../images/kasten-tools/Dockerfile](../images/kasten-tools/Dockerfile). The tag must
match the Kasten version installed on the cluster — here `9.0.11`. Detect yours with
`helm ls -n kasten-io`, and if it differs, update the three `image:` lines in `blueprint.yaml`.

## Deploy the test workload

```bash
kubectl create namespace cnpg-test

cat <<EOF | kubectl apply -f -
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pg-cluster
  namespace: cnpg-test
spec:
  instances: 2
  storage:
    size: 1Gi
    storageClass: ebs-sc
EOF
```

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment.
> Replace it with a storage class that supports CSI snapshots on your cluster
> (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom class on bare-metal, and so on).
> The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not support CSI snapshots.

Wait for the cluster to be ready:

```bash
kubectl wait cluster.postgresql.cnpg.io pg-cluster -n cnpg-test \
  --for=condition=Ready --timeout=8m
kubectl get pods -n cnpg-test -l cnpg.io/cluster=pg-cluster
```

## Create test data

```bash
kubectl exec -n cnpg-test pg-cluster-1 -- \
  psql -U postgres -c "CREATE DATABASE kasten_test;"

kubectl exec -n cnpg-test pg-cluster-1 -- \
  psql -U postgres -d kasten_test -c "
    CREATE TABLE employees (
      id SERIAL PRIMARY KEY,
      name VARCHAR(50),
      department VARCHAR(50),
      salary INTEGER
    );
    INSERT INTO employees (name, department, salary) VALUES
      ('Alice Martin',   'Engineering', 95000),
      ('Bob Chen',       'Engineering', 88000),
      ('Carol Smith',    'Marketing',   72000),
      ('David Johnson',  'Sales',       68000),
      ('Eve Williams',   'Engineering', 102000);
  "

kubectl exec -n cnpg-test pg-cluster-1 -- \
  psql -U postgres -d kasten_test -c "SELECT * FROM employees ORDER BY id;"
```

## Run a backup

Trigger the on-demand policy with a `RunAction` and wait for it to complete:

```bash
kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-cnpg-
  namespace: kasten-io
spec:
  subject:
    kind: Policy
    name: cnpg-backup-policy
    namespace: kasten-io
EOF

kubectl get backupaction -n cnpg-test
```

Confirm in the Kanister log that both hooks ran:

```bash
kubectl logs -n kasten-io -l component=kanister --tail=2000 | grep -E 'WAL replay'
# Pausing WAL replay on replica pg-cluster-2
# WAL replay paused: t
# Resuming WAL replay on replica pg-cluster-2
# WAL replay paused after resume: f
```

## Corrupt the data

```bash

kubectl exec -n cnpg-test pg-cluster-1 -- \
  psql -U postgres -d kasten_test -c "DELETE FROM employees WHERE department = 'Engineering';"

kubectl exec -n cnpg-test pg-cluster-1 -- \
  psql -U postgres -d kasten_test -c "SELECT * FROM employees ORDER BY id;"

```

## Restore

Create the `RestoreAction` while the cluster still runs. `restorePrehook` deletes the `Cluster`
CR and waits until its pods and PVCs are gone, before Kasten restores anything. (On Kasten before
9.0.10, delete the CR by hand first — see
[Preparation before a restore](#preparation-before-a-restore).)

```bash
RESTORE_POINT=$(kubectl get restorepoint -n cnpg-test \
  -o jsonpath='{.items[-1].metadata.name}')

kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-
  namespace: cnpg-test
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: ${RESTORE_POINT}
    namespace: cnpg-test
  targetNamespace: cnpg-test
EOF
```

> **`profile` on Kasten 9.x and on 8.x.** On Kasten `9.0.5` and `9.0.11` no `profile` is needed in the
> `RestoreAction`: Kasten extracts the location profile from the `RestorePointContent` on its own,
> which is how the restore above was validated. On Kasten `8.x` that extraction is unreliable and
> the restore fails **after the volumes have been restored**, with the `restorePosthook` never
> running. On `8.x`, name the profile explicitly:
>
> ```yaml
>   profile:
>     name: <LOCATION_PROFILE>
>     namespace: kasten-io
> ```

Wait for the restore to finish, then confirm that both hooks ran:

```bash
kubectl get restoreaction -n cnpg-test

# restorePrehook output
kubectl logs -n kasten-io -l component=kanister --tail=5000 \
  | grep -oE '"Pod_Out":"(Deleting CNPG|Waiting: remaining|Cluster pg-cluster)[^"]*"'
# "Pod_Out":"Deleting CNPG Cluster cnpg-test/pg-cluster before the restore"
# "Pod_Out":"Waiting: remaining pod/pg-cluster-1 pod/pg-cluster-2 persistentvolumeclaim/pg-cluster-1 ..."
# "Pod_Out":"Cluster pg-cluster: CR, pods and PVCs are gone after 11s"

# One ActionSet per hook that ran
kubectl logs -n kasten-io -l component=kanister --tail=5000 \
  | grep -oE 'k10-restore(pre|post)hook-cnpg-blueprint-[a-z0-9-]*' | sort -u
```

### Restore tests on Kasten 9.0.11

| Test | Result |
|---|---|
| In-place restore. The `Cluster` CR, both pods and both PVCs exist. No manual step. | `restorePrehook` ran once: the CR, pods and PVCs were gone after 11 s. Kasten then restored the replica PVC and the CR. `restorePosthook` waited 43 s for `Ready`. `RestoreAction` `Complete` in 97 s. The 5 rows are back. |
| Two in-place restores in a row, with no manual step in between | Both `Complete` in 131 s, 5 rows back each time. Kasten restores the PVC without an `ownerReference`, but the CNPG operator adds it back (owner `Cluster`), so the second hook also finds its PVCs deleted by the operator. |
| Restore after deleting the `Cluster` CR by hand (the path for Kasten before 9.0.10) | `restorePrehook` was not called (the CR did not exist), and nothing failed. `restorePosthook` ran. `RestoreAction` `Complete` in 79 s. The 5 rows are back. |

Not tested: the hook failure path (pods or PVCs still there after 10 minutes), and a restore after
deleting the whole namespace. In the second case the CR does not exist, so the restore takes the
same path as the second test above.

The CNPG operator promotes the restored replica PVC to primary, so the primary is now
`pg-cluster-2` and a fresh replica `pg-cluster-3` is built by streaming replication:

```bash
kubectl get clusters.postgresql.cnpg.io -n cnpg-test
# NAME         INSTANCES   READY   STATUS                      PRIMARY
# pg-cluster   2           2       Cluster in healthy state    pg-cluster-2
```

## Validate data after restore


```bash
# The primary pod name changes after restore (CNPG promotes the replica)
PRIMARY=$(kubectl get pods -n cnpg-test \
  -l "cnpg.io/cluster=pg-cluster,cnpg.io/instanceRole=primary" \
  -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n cnpg-test "$PRIMARY" -- \
  psql -U postgres -d kasten_test -c "SELECT * FROM employees ORDER BY id;"
# Expected: 5 rows — Alice, Bob, Carol, David, Eve
```

## Destroy the test workload

```bash
kubectl delete namespace cnpg-test
kubectl delete policy cnpg-backup-policy -n kasten-io

# Clean up restore point contents created by Kasten
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=cnpg-test
```

## Uninstall the operator and blueprint

```bash
helm uninstall cnpg -n cnpg-system
kubectl delete namespace cnpg-system
kubectl delete blueprint cnpg-blueprint -n kasten-io
kubectl delete blueprintbinding cnpg-blueprint-binding -n kasten-io
```

---

## Initial prompt

> Create a blueprint to back up a CNPG instance.
