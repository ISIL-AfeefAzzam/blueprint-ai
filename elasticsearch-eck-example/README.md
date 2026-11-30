# Elasticsearch (ECK) — Kasten Blueprint

## Tested versions

| Component | Version |
|---|---|
| Kubernetes | 1.33 (EKS, 3 × m5.2xlarge) |
| Kasten | 9.0.11 (Helm) |
| ECK operator (eck-operator) | 2.16.1 |
| Elasticsearch | 8.17.0 (3 nodes) |
| Storage class | `ebs-sc` (EBS CSI, gp3), VolumeSnapshotClass `ebs-vsc` |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` |

The first version of this blueprint was tested on Kubernetes 1.32 and Kasten 8.5.2, with manual
steps before a restore. The `restorePrehook` action needs Kasten 9.0.10 or later; on an older
Kasten it is ignored, and the manual steps in
[Preparation before a restore](#preparation-before-a-restore) still apply.

> **Test cluster note.** The test cluster had no ReadWriteMany storage class. For the 9.0.11
> test, the snapshot repository PVC used `ebs-sc` (ReadWriteOnce), and a `nodeAffinity` on
> `kubernetes.io/hostname` kept the three Elasticsearch pods on one node, so they could all mount
> it. Do not do this in production: use an RWX class (see below). Use a `nodeAffinity`, not a
> `podAffinity`, for such a test: during the restore, Kasten starts helper pods
> (`affinity-pvc-group-*`) in `kasten-io` with the same affinity as the workload, and a
> `podAffinity` to the Elasticsearch pods can never be met there. The restore then waits forever.

## Pattern: Database snapshot on a permanent workload PVC (Pattern 3)

**Why Pattern 3 (permanent workload PVC), not Pattern 8 (temporary PVC)?**

Pattern 8 (Elasticsearch native snapshot to a new temporary PVC per backup) would be preferred
because Elasticsearch explicitly discourages filesystem-level PVC snapshots of its data volumes:
<https://www.elastic.co/docs/deploy-manage/tools/snapshot-and-restore#other-backup-methods>

However, the Elasticsearch **filesystem repository** requires `path.repo` to be set in
`elasticsearch.yml` at **pod startup**. ECK configures this via the `config` section of the
Elasticsearch CR, which triggers a rolling restart when changed. A per-backup temporary PVC scheme
would require two rolling restarts per backup cycle (add PVC → snapshot → remove PVC), which is
unacceptably disruptive.

Pattern 3 (permanent workload PVC) is used instead: a **permanent snapshot repository PVC** is declared once
in the Elasticsearch pod template as a one-time workload configuration change. This enables
Elasticsearch native snapshots (consistent, append-only) while Kasten CSI-snapshots the repo PVC
alongside the data PVCs. Kasten is the data mover; the ES native snapshot in the repo PVC is the
primary restore artefact.

### Snapshot repository PVC — storage class requirements

The Elasticsearch filesystem repository requires **all master and data nodes to access the same
shared filesystem path simultaneously**. For a multi-node cluster this means the snapshot
repository PVC must use a **ReadWriteMany (RWX) storage class**.

The RWX storage class must also support **CSI snapshots** so that Kasten can snapshot the repo PVC
as part of the restore point. Verify that:
- Your cluster has a `ReadWriteMany`-capable CSI provisioner (e.g. NFS CSI, CephFS, etc.).
- A `VolumeSnapshotClass` exists for that provisioner.
- Kasten has a Retain-policy clone VolumeSnapshotClass registered for that provisioner.

The manifests in `operator/` use `nfs-csi-1` as an example RWX storage class. Replace it with
the appropriate class for your environment.

### Backup flow

1. `backupPrehook`: Registers the filesystem snapshot repository at `/mnt/snapshot-repo`
   (idempotent); deletes the previous `kasten-snapshot` if it exists; takes a new ES native
   snapshot and waits for completion.
2. Kasten CSI-snapshots **all** PVCs in the namespace: the ES data PVCs and the snapshot repo PVC.
3. `backupPosthook`: Logs the final snapshot status.

### Restore flow

4. `restorePrehook` (Kasten 9.0.10+, in-place restore only): pauses ECK reconciliation on the
   Elasticsearch CR, scales the cluster's StatefulSets to 0 and waits until no Elasticsearch pod
   is left, so no pod holds the old PVCs when Kasten replaces them (see
   [Preparation before a restore](#preparation-before-a-restore) below).
5. Kasten restores all PVC contents from backup.
6. `restorePosthook`: Puts back the ownerReference from the StatefulSets, Services and
   PodDisruptionBudgets to the Elasticsearch CR (Kasten restores them without it; see
   [After a restore: the owner of the StatefulSet](#after-a-restore-the-owner-of-the-statefulset));
   resumes ECK reconciliation; waits for Elasticsearch to be healthy; registers
   the snapshot repository on the restored repo PVC; closes existing indices; runs
   `_snapshot/_restore` from the ES native snapshot; waits for restore completion. Using the ES
   native restore (not just the CSI-restored data PVC) is preferred because ES guarantees
   snapshot-level consistency.

---

## Blueprint actions

| Action | What it does |
|---|---|
| `backupPrehook` | Registers the filesystem snapshot repository at `/mnt/snapshot-repo`; deletes the previous `kasten-snapshot` for idempotency; takes a new Elasticsearch native snapshot and waits for completion |
| `backupPosthook` | Logs the final snapshot status after Kasten has taken CSI snapshots of all PVCs |
| `restorePrehook` | (Kasten 9.0.10+, in-place restore only.) Sets `common.k8s.elastic.co/pause=true` on the Elasticsearch CR; scales the cluster's StatefulSets to 0; waits up to 5 minutes for all Elasticsearch pods to be deleted, and fails if they are not |
| `restorePosthook` | Sets the ownerReference to the Elasticsearch CR again on the cluster's StatefulSets, Services and PodDisruptionBudgets that have none; removes the pause annotation to resume ECK reconciliation; waits for the cluster to reach green or yellow health; registers the snapshot repository on the restored repo PVC; closes existing indices; runs ES native restore from `kasten-snapshot`; waits for completion |

## Preparation before a restore

On Kasten `9.0.10` and later, **you do not need to do anything before a restore.** The
`restorePrehook` action prepares the cluster:

1. It sets the annotation `common.k8s.elastic.co/pause=true` on the Elasticsearch CR. ECK stops
   managing this cluster, so it does not scale the StatefulSets back up.
2. It scales every StatefulSet of the cluster (label
   `elasticsearch.k8s.elastic.co/cluster-name=<name>`) to 0.
3. It waits until no Elasticsearch pod is left. A running pod keeps its PVC in use, and Kasten
   cannot replace a PVC that is in use. If pods are still there after 5 minutes, the hook exits
   with an error. Kasten tries the hook 3 times, then fails the restore **before it changes
   anything**.

The hook can run more than once without harm (a retried restore runs it again): it sets the
annotation and the replica count to fixed values.

What happens next, as observed on Kasten `9.0.11`:

- Kasten replaces the PVCs while no pod is running.
- Kasten keeps the Elasticsearch CR (same UID). The pause annotation set by the hook is still
  there after Kasten restores the resources, so ECK stays paused until `restorePosthook`.
- Kasten scales the StatefulSet back to the replica count of the restore point (3). The pods
  start on the restored PVCs, not on the old data, because the old PVCs are already gone.
- `restorePosthook` puts back the ownerReference on the StatefulSet (see the next section),
  removes the pause annotation, so ECK manages the cluster again, then runs the native
  Elasticsearch restore.

### After a restore: the owner of the StatefulSet

When ECK creates the StatefulSet, the Services and the PodDisruptionBudget, it sets the
Elasticsearch CR as their owner (`metadata.ownerReferences`). After an in-place restore on Kasten
`9.0.11`, these objects keep their UID but **have no owner any more**, and ECK does not set it
again.

This breaks the **next backup, without any error**. Kasten finds which blueprint to run by
following the owners of the pods: pod → StatefulSet → Elasticsearch CR, and the BlueprintBinding
matches the CR. Without the owner, the chain stops at the StatefulSet, which no binding matches.
Kasten still snapshots the PVCs and the backup is `Complete`, but `backupPrehook` does not run.
No new native snapshot is taken, so the repository PVC still holds the **previous**
`kasten-snapshot`: a restore from that backup brings back older data than the backup date.

So `restorePosthook` sets the owner again on every StatefulSet, Service and PodDisruptionBudget
of the cluster (label `elasticsearch.k8s.elastic.co/cluster-name=<name>`) that has none, with
the same values ECK uses (`controller: true`, `blockOwnerDeletion: true`). It does not change an
object that already has an owner.

If you restored with a version of this blueprint that did not do this, set the owner by hand
before the next backup (replace the namespace and the name):

```bash
NS=elasticsearch-test; NAME=elasticsearch-sample
UID_=$(kubectl get elasticsearch "${NAME}" -n "${NS}" -o jsonpath='{.metadata.uid}')
for OBJ in $(kubectl get statefulset,service,poddisruptionbudget -n "${NS}" \
    -l "elasticsearch.k8s.elastic.co/cluster-name=${NAME}" -o name); do
  kubectl patch "${OBJ}" -n "${NS}" --type=merge -p "{\"metadata\":{\"ownerReferences\":[{\"apiVersion\":\"elasticsearch.k8s.elastic.co/v1\",\"kind\":\"Elasticsearch\",\"name\":\"${NAME}\",\"uid\":\"${UID_}\",\"controller\":true,\"blockOwnerDeletion\":true}]}}"
done
```

**Check every backup**: the `kanister-svc` log must show `Snapshot state  : SUCCESS` for each
backup. A `Complete` backup without this line has no new native snapshot.

**The hook runs only when the Elasticsearch CR exists in the target namespace.** After the
namespace was deleted, or for a restore into another namespace, Kasten does not call it. There
is nothing to prepare in that case: no pod uses the old PVCs.

**If a restore fails after the hook ran**, the CR may stay paused (Kasten does not undo a hook).
Remove the annotation by hand:

```bash
kubectl annotate elasticsearches.elasticsearch.k8s.elastic.co elasticsearch-sample \
  -n elasticsearch-test common.k8s.elastic.co/pause-
```

> **Only on Kasten before 9.0.10** (the `restorePrehook` action is ignored there): run these
> steps by hand before you trigger the restore. Otherwise ECK keeps the pods running while
> Kasten tries to replace the PVCs, and the restore fails. Replace `elasticsearch-test` and
> `elasticsearch-sample` with your namespace and Elasticsearch CR name.

```bash
# Pause ECK reconciliation so the operator stops managing the StatefulSets
kubectl annotate elasticsearches.elasticsearch.k8s.elastic.co elasticsearch-sample \
  -n elasticsearch-test common.k8s.elastic.co/pause=true --overwrite

# Scale down all Elasticsearch StatefulSets to release PVCs for replacement
kubectl scale statefulset -n elasticsearch-test \
  -l "elasticsearch.k8s.elastic.co/cluster-name=elasticsearch-sample" \
  --replicas=0

# Wait for all pods to terminate before triggering the Kasten restore
kubectl wait pod -n elasticsearch-test \
  -l "elasticsearch.k8s.elastic.co/cluster-name=elasticsearch-sample" \
  --for=delete --timeout=180s 2>/dev/null || true

echo "Ready — trigger the Kasten restore now."
```

Once these commands complete, trigger the Kasten restore. The `restorePosthook` removes the
pause annotation and ECK manages the cluster again. These manual steps also work on Kasten
`9.0.11`: the hook then finds the cluster already paused and scaled down, and returns at once
(see [Test results](#test-results-kasten-9011)).

---

## Prerequisites

### ECK operator

Install the ECK operator (CRDs + operator) in the `elastic-system` namespace:

```bash
kubectl create -f https://download.elastic.co/downloads/eck/2.16.1/crds.yaml
kubectl apply -f https://download.elastic.co/downloads/eck/2.16.1/operator.yaml
kubectl -n elastic-system wait pod --all --for=condition=Ready --timeout=120s
```

### ReadWriteMany storage class with CSI snapshot support

The snapshot repository PVC requires a RWX storage class that Kasten can snapshot. Ensure:
- A RWX-capable CSI provisioner is installed on the cluster.
- A `VolumeSnapshotClass` exists for that provisioner.
- Kasten has a corresponding Retain-policy VolumeSnapshotClass registered.

Update the `storageClassName` in `operator/snapshot-repo-pvc.yaml` to match your environment.
The value used in this blueprint (`ebs-sc`) is the AWS EBS CSI class from the test environment.
Replace it with a RWX-capable CSI class that has a matching `VolumeSnapshotClass` registered
with Kasten (e.g. `azurefile-csi` on AKS, or an EFS-backed class on AWS).
Do **not** use legacy in-tree classes — they do not support CSI snapshots.

### Custom tool image

The blueprint uses `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11`, which adds `kubectl`, `tar`, `gzip` and `jq` to
`gcr.io/kasten-images/kanister-tools:9.0.11` (the base image already contains `curl`).
See [../images/kasten-tools/Dockerfile](../images/kasten-tools/Dockerfile).

---

## Step 2 — Deploy the workload and create test data

### Deploy

```bash
kubectl create namespace elasticsearch-test

# Snapshot repository PVC (must exist before the Elasticsearch CR)
kubectl apply -f operator/snapshot-repo-pvc.yaml

# Elasticsearch cluster
kubectl apply -f operator/elasticsearch.yaml
```

Wait for the cluster to be ready (2–3 minutes):

```bash
kubectl -n elasticsearch-test get elasticsearch elasticsearch-sample -w
# Wait until HEALTH=green and PHASE=Ready
```

### Create test data

```bash
ES_PASSWORD=$(kubectl get secret elasticsearch-sample-es-elastic-user \
  -n elasticsearch-test -o jsonpath='{.data.elastic}' | base64 -d)

kubectl port-forward -n elasticsearch-test svc/elasticsearch-sample-es-http 9200:9200 &
PF_PID=$!
sleep 3

for i in 1 2 3; do
  curl -sk -u "elastic:${ES_PASSWORD}" -X POST \
    "https://localhost:9200/kasten-test/_doc" \
    -H 'Content-Type: application/json' \
    -d "{\"id\": $i, \"message\": \"kasten-backup-test-doc-$i\"}"
  echo
done

# Verify — expect "count" : 3
curl -sk -u "elastic:${ES_PASSWORD}" \
  "https://localhost:9200/kasten-test/_count?pretty"

kill $PF_PID
```

---

## Step 3 — Validate strategy manually (without blueprint)

### Register the repository and take a snapshot

```bash
ES_PASSWORD=$(kubectl get secret elasticsearch-sample-es-elastic-user \
  -n elasticsearch-test -o jsonpath='{.data.elastic}' | base64 -d)

kubectl port-forward -n elasticsearch-test svc/elasticsearch-sample-es-http 9200:9200 &
PF_PID=$!
sleep 3

# Register filesystem repository
curl -sk -u "elastic:${ES_PASSWORD}" -X PUT \
  "https://localhost:9200/_snapshot/kasten-repo?pretty" \
  -H 'Content-Type: application/json' \
  -d '{"type": "fs", "settings": {"location": "/mnt/snapshot-repo"}}'

# Delete previous snapshot if it exists (idempotency).
# Note: ?ignore_unavailable=true is NOT supported by the snapshot DELETE API in ES 8.x.
# Check the error type and only ignore snapshot_missing_exception (snapshot didn't exist yet).
DEL=$(curl -sk -u "elastic:${ES_PASSWORD}" -X DELETE \
  "https://localhost:9200/_snapshot/kasten-repo/kasten-snapshot")
ERR_TYPE=$(echo "${DEL}" | jq -r '.error.type // ""')
if [ -n "${ERR_TYPE}" ] && [ "${ERR_TYPE}" != "snapshot_missing_exception" ]; then
  echo "ERROR: ${DEL}"; exit 1
fi
echo "${DEL}"

# Take snapshot (synchronous — waits for completion)
curl -sk -u "elastic:${ES_PASSWORD}" -X PUT \
  "https://localhost:9200/_snapshot/kasten-repo/kasten-snapshot?wait_for_completion=true&pretty" \
  -H 'Content-Type: application/json' \
  -d '{"indices": "*", "ignore_unavailable": true, "include_global_state": false}'

kill $PF_PID
```

Expected: `"state" : "SUCCESS"`.

### CSI snapshot of the repo PVC (emulate Kasten)

```bash
# Replace the volumeSnapshotClassName with the one matching your RWX storage class
kubectl apply -f - <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: snapshot-repo-manual-test
  namespace: elasticsearch-test
spec:
  volumeSnapshotClassName: csi-nfs-snapclass
  source:
    persistentVolumeClaimName: elasticsearch-snapshot-repo
EOF

kubectl wait volumesnapshot/snapshot-repo-manual-test \
  -n elasticsearch-test --for=jsonpath='{.status.readyToUse}'=true --timeout=120s
echo "Snapshot ready"
```

### Validate restore

```bash
ES_PASSWORD=$(kubectl get secret elasticsearch-sample-es-elastic-user \
  -n elasticsearch-test -o jsonpath='{.data.elastic}' | base64 -d)

kubectl port-forward -n elasticsearch-test svc/elasticsearch-sample-es-http 9200:9200 &
PF_PID=$!
sleep 3

# Simulate data loss
curl -sk -u "elastic:${ES_PASSWORD}" -X DELETE \
  "https://localhost:9200/kasten-test?pretty"

# Restore from the ES snapshot (repo PVC still mounted with the snapshot)
curl -sk -u "elastic:${ES_PASSWORD}" -X POST \
  "https://localhost:9200/_all/_close?pretty"

curl -sk -u "elastic:${ES_PASSWORD}" -X POST \
  "https://localhost:9200/_snapshot/kasten-repo/kasten-snapshot/_restore?wait_for_completion=true&pretty" \
  -H 'Content-Type: application/json' \
  -d '{"indices": "*", "ignore_unavailable": true, "include_global_state": false}'

# Verify — expect "count" : 3
curl -sk -u "elastic:${ES_PASSWORD}" \
  "https://localhost:9200/kasten-test/_count?pretty"

kill $PF_PID
```

---

## Step 4 — Deploy the blueprint

```bash
kubectl apply -f blueprint.yaml
kubectl apply -f blueprintbinding.yaml
```

---

## Step 5 — Test with Kasten

1. Create a backup policy on the `elasticsearch-test` namespace with a location profile.
2. Run an on-demand backup. Check kanister-svc logs for `backupPrehook`/`backupPosthook`.
3. Delete the `kasten-test` index (simulate data loss).
4. Restore from the restore point **in place, with no manual step**. Check the kanister-svc
   logs for `restorePrehook` and `restorePosthook`.
5. Check that the CR has no `common.k8s.elastic.co/pause` annotation and that the cluster is
   green:

```bash
kubectl get elasticsearch elasticsearch-sample -n elasticsearch-test \
  -o jsonpath='{.metadata.annotations.common\.k8s\.elastic\.co/pause}{"\n"}'   # empty
kubectl get elasticsearch elasticsearch-sample -n elasticsearch-test           # green, Ready
```

6. Verify the restored data:

```bash
ES_PASSWORD=$(kubectl get secret elasticsearch-sample-es-elastic-user \
  -n elasticsearch-test -o jsonpath='{.data.elastic}' | base64 -d)
kubectl port-forward -n elasticsearch-test svc/elasticsearch-sample-es-http 9200:9200 &
PF_PID=$!; sleep 3
curl -sk -u "elastic:${ES_PASSWORD}" "https://localhost:9200/kasten-test/_count?pretty"
kill $PF_PID
```

```bash
# Debug logs (blueprint output is in the Pod_Out field of the kanister-svc log)
kubectl logs -n kasten-io deploy/kanister-svc --tail=200
kubectl logs -n kasten-io -l component=executor --tail=10000 -f
```

### Test results (Kasten 9.0.11)

Tested on 2026-11-30 with the versions in the [table at the top](#tested-versions): 3
Elasticsearch nodes, 3 test documents, policy with the `s3-rph` location profile, every restore
in place from the same restore point, triggered by a Kasten `RestoreAction`. Before each restore,
the `kasten-test` index was deleted and recreated with one document `{"id": 99, "message":
"corrupted"}`.

| Test | Preparation by hand | Result | Duration |
|---|---|---|---|
| Backup | none | `Complete`; native snapshot `SUCCESS`, then CSI snapshots of the 4 PVCs | 2 min |
| Restore 1 | **none** | `Complete`. Hook paused ECK and scaled to 0; pods gone after 55 s. Data back (3 documents, no `id: 99`), cluster green, no pause annotation | 3 min 43 s |
| Restore 2 | pause + scale to 0 (old manual steps) | `Complete`. Hook found no pod and returned in less than 1 s. Same data, green, no pause annotation | 2 min 32 s |
| Restore 3 | CR deleted | `Complete`. Hook **not called** (no CR). Kasten scaled down the StatefulSet left behind (see below) and recreated the CR. Same data, green | 3 min 12 s |
| Restores 4 and 5 | none, two in a row on a new deployment | Both `Complete`, same result as restore 1 | 3 min 35 s, 3 min 29 s |

Key lines from the `kanister-svc` log (`Pod_Out` field, times in UTC), restore 1:

```
23:45:05 restorePrehook  === Elasticsearch restore prehook: pause ECK and scale down elasticsearch-test/elasticsearch-sample ===
23:45:05 restorePrehook  ECK reconciliation paused for elasticsearch-sample
23:45:05 restorePrehook  statefulset.apps/elasticsearch-sample-es-default scaled
23:46:00 restorePrehook  No Elasticsearch pod left for elasticsearch-sample
23:48:28 restorePosthook ECK reconciliation resumed for elasticsearch-sample
23:48:30 restorePosthook Restore result: {"snapshot":"kasten-snapshot","indices":["kasten-test"],"shards":{"total":1,"failed":0,"successful":1}}
```

What the namespace looked like during restore 1 (sampled every 2 s):

| Time (UTC) | Pause annotation | StatefulSet replicas | Pods | PVCs |
|---|---|---|---|---|
| 23:45:07 | none | 3 | 3 Running | old |
| 23:45:16 | `true` | 0 | 3 Terminating | old |
| 23:46:11 | `true` | 0 | none | deleted |
| 23:47:13 | `true` | 0 | none | 4 restored |
| 23:47:22 | `true` | 3 (set by Kasten) | 3 starting | restored |
| 23:48:37 | none (posthook) | 3 | 3 Running | restored |

Restores 1 to 5 were run with a first version of `restorePosthook` that did not set the owner
again. They showed that the StatefulSet loses its owner (see
[After a restore: the owner of the StatefulSet](#after-a-restore-the-owner-of-the-statefulset)).
The `restorePrehook` does not depend on the owner (it finds the StatefulSets by label and waits
for the pods, which the StatefulSet still owns), so restores 4 and 5, one after the other, both
worked. A side effect: if you delete the Elasticsearch CR while the StatefulSet has no owner,
Kubernetes does not delete the StatefulSet and the Services, and the pods keep running (observed
before restore 3).

**Backup after a restore.** Each line is a new deployment; every restore is in place, with no
manual step. "Hooks" means the `kanister-svc` log shows `backupPrehook` with
`Snapshot state  : SUCCESS` and `backupPosthook`.

| Sequence | Blueprint | Result |
|---|---|---|
| backup → restore → backup | first version (no owner fix) | Both backups `Complete`. First backup: hooks ran. **Second backup: no hook ran, no native snapshot**, no error. StatefulSet and Services: no owner |
| backup → restore → backup → restore → backup | this version | All `Complete`. Hooks ran at **every** backup. After each restore, `restorePosthook` set the owner on the StatefulSet and the 4 Services. The second restore used the backup taken after the first restore. Data back and cluster green after each restore. Restores: 3 min 20 s and 3 min 21 s |

Key lines from the `kanister-svc` log, first restore of the second sequence (UTC):

```
01:47:00 Owner reference set on statefulset.apps/elasticsearch-sample-es-default -> Elasticsearch/elasticsearch-sample
01:47:00 Owner reference set on service/elasticsearch-sample-es-http -> Elasticsearch/elasticsearch-sample
01:47:00 ECK reconciliation resumed for elasticsearch-sample
01:47:34 === Elasticsearch backup prehook: taking native snapshot ===      (next backup)
01:47:34 Snapshot state  : SUCCESS
```

If you delete the Elasticsearch CR after a restore made with the first version, delete what is
left yourself:

```bash
kubectl delete statefulset,service -n elasticsearch-test \
  -l elasticsearch.k8s.elastic.co/cluster-name=elasticsearch-sample
```

Not tested: a restore after deleting the namespace, a restore into another namespace, and a
hook that times out (pods that do not stop within 5 minutes).

---

## Teardown

```bash
kubectl delete namespace elasticsearch-test

kubectl delete -f blueprintbinding.yaml
kubectl delete -f blueprint.yaml

kubectl delete restorepointcontent \
  -l k10.kasten.io/appNamespace=elasticsearch-test

# Uninstall ECK (if no longer needed)
kubectl delete -f https://download.elastic.co/downloads/eck/2.16.1/operator.yaml
kubectl delete -f https://download.elastic.co/downloads/eck/2.16.1/crds.yaml
kubectl delete namespace elastic-system
```

---

## Initial prompt

> Can you make a blueprint for an Elasticsearch cluster deployed with the official operator
> https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s
