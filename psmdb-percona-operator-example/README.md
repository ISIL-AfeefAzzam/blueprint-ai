# Kasten Blueprint — Percona Server for MongoDB (PSMDB) Operator

Backup and restore for MongoDB clusters managed by the
[Percona Operator for MongoDB](https://docs.percona.com/percona-operator-for-mongodb/).

> **This version needs Kasten 9.0.10 or later** for a restore without manual steps (it uses the
> `restorePrehook` action). Check your version with `helm ls -n kasten-io` (or the operator CSV
> on OpenShift). An older Kasten ignores `restorePrehook`: the backup still works, but you must
> run the [manual steps](#only-on-kasten-before-9010) before every in-place restore. The
> blueprint was first developed on Kasten 8.5.4 (Kubernetes 1.32); the versions below are the
> last full test.

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.33` (EKS) |
| Kasten | `9.0.11` |
| PSMDB Operator / Helm chart `psmdb-operator` | `1.22.0` |
| Helm chart `psmdb-db` (the cluster) | `1.22.2` |
| Percona Server for MongoDB | `8.0.19-7` |
| Storage class | `ebs-sc` (EBS CSI, gp3), VolumeSnapshotClass `ebs-vsc` |
| Tools image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` |

## When this blueprint is needed — and when it is not

> **TL;DR — do not deploy this blueprint if your storage driver guarantees crash-consistent snapshots.**

Modern CSI drivers (AWS EBS, GCE PD, Azure Disk, Ceph RBD, and most enterprise SANs) capture
a point-in-time block image of the volume. MongoDB's WiredTiger storage engine uses a
write-ahead journal (WAL) stored on the same volume. On restart after a crash-consistent
snapshot, WiredTiger replays the journal and brings the storage engine to a fully consistent
state — exactly as if the server had been powered off suddenly. This is the standard cloud
backup method for MongoDB and is explicitly documented:
https://www.mongodb.com/docs/manual/tutorial/backup-with-filesystem-snapshots/

**If your storage is crash-consistent, `fsyncLock()` and this blueprint add nothing.**
Do not deploy the blueprint or the BlueprintBinding. Let Kasten snapshot the three PVCs
directly — WiredTiger handles recovery automatically.

Two prerequisites make this safe for the PSMDB operator:

1. **Journaling is always enabled.** WiredTiger journaling is on by default in MongoDB 4.0+ and
   cannot be disabled on replica-set members (`--nojournal` is rejected at startup). Verified:
   `getCmdLineOpts` shows no `--nojournal` flag; `journal/WiredTigerLog.*` exists on every node.

2. **Journal and data files are on the same volume.** The PSMDB operator configures a single PVC
   mounted at `dbPath: /data/db`. The `journal/` subdirectory lives inside that same mount point
   (`/dev/nvme4n1 → /data/db`). There is no `--journalPath` override that would split them.
   Verified by inspecting the running pod: `df -h /data/db/journal` reports the same device as
   `/data/db`. Both conditions satisfy the MongoDB snapshot requirement documented at
   https://www.mongodb.com/docs/manual/core/backups/#back-up-with-filesystem-snapshots.

**This blueprint is necessary when your storage backend does NOT guarantee crash-consistent
snapshots.** Some older NFS-backed, CIFS, or certain SAN/NAS implementations capture blocks
from different points in time within the same volume ("fuzzy" snapshot). WiredTiger cannot
reliably replay a journal whose blocks span multiple points in time, so MongoDB may fail to
start from a fuzzy snapshot.

`fsyncLock()` on a secondary flushes all pending writes to disk and halts new I/O before
Kasten takes the snapshot. The result is a perfectly clean volume image that does not require
any journal replay — safe on any storage backend.

---

## Backup/Restore pattern

**Pattern 1 — Fence and quiesce a secondary replica.**

One member of the replica set is the **backup member**: its PVC carries the label
`blueprint-ai/psmdb-backup-member=true`. The backup policy ([policy.yaml](policy.yaml))
excludes every other mongod PVC, so **the restore point holds only the PVC of the backup
member**.

- `backupPrehook` checks that the backup member is a secondary (after a failover it steps it
  down first), runs `db.fsyncLock()` on it, and records its PVC name as a restore-point
  artifact.
- Kasten snapshots that one PVC. Writes continue on the primary: zero primary impact, except
  the short election after a failover.
- `backupPosthook` runs `db.fsyncUnlock()`, then makes sure the label is on a secondary for the
  **next** backup.

On restore, nothing is done by hand on Kasten 9.0.10 and later:

1. `restorePrehook` deletes the PSMDB CR (the operator stops the pods), then the StatefulSet
   and **all** the mongod PVCs of the cluster.
2. Kasten restores the backup member's PVC, the CR and the other objects.
3. The operator starts the replica set. The two other members start on new, empty PVCs and copy
   the data from the restored member (MongoDB *initial sync*).
4. `restorePosthook` puts the owner reference back on the StatefulSet (see
   [below](#after-a-restore-the-statefulset-owner-reference)), waits for a primary and a
   secondary, and puts the label on a secondary for the next backup.

### Why only one PVC is in the restore point

The quiesced secondary's PVC is the only clean copy. The other members were not locked: on
storage that takes fuzzy snapshots, their volume images may not be usable. And they must not
come back next to the clean copy. The primary was still writing during the backup, so its copy
of the data is a little newer than the locked secondary's copy. If the old PVCs are restored,
MongoDB elects a member with the newest data as primary — the primary's unlocked copy, not
the clean one — and the clean copy is then synchronized from it. (This is the MongoDB election
rule; it was not reproduced in the tests, because EBS snapshots are never fuzzy.)

The previous version of this blueprint snapshotted all three PVCs and asked the operator to
exclude two of them by name in every `RestoreAction`. A hook cannot change the filters of a
restore, so this step could not be automated. Keeping the two PVCs out of the **backup**
removes the step, and the restore point is smaller.

### Why the label is set before the backup, not during it

Kasten chooses the PVCs to snapshot (and applies the policy filter) **before** `backupPrehook`
runs. Tested on Kasten 9.0.11: a test version of `backupPrehook` moved the label from `rs0-2` to
`rs0-1` and locked `rs0-1`; Kasten still snapshotted `rs0-2`, the PVC that carried the label
when the backup started. So the blueprint never moves the label for the current backup.
`backupPosthook` and `restorePosthook` move it for the next one.

**`backupPrehook` never moves the label either, even when it fails.** When `backupPrehook`
fails, Kasten retries it (about 30 s later in the tests), but it keeps the PVC specs it
collected at the first attempt, while it takes the snapshot of the PVCs that match the filter
at the retry. Seen on Kasten 9.0.11 with an earlier version of this blueprint, whose
`backupPrehook` moved the label and failed: the retry succeeded, and the restore point held the
**spec of `mongod-data-…-rs0-1` and the snapshot of `mongod-data-…-rs0-2`**. A restore from it
created a PVC `rs0-1` that could not bind (`volume ... already bound to a different claim`) and
never finished. With no label at the first attempt, the restore point held a snapshot and no
PVC spec at all.

So the blueprint handles the two failure cases like this:

| Case | What `backupPrehook` does |
|---|---|
| The backup member is the **primary** (usually a failover since the last backup) | `rs.stepDown()` on it, waits until it is a secondary, then locks it as usual. The replica set elects another primary: **writes wait for the election** (a few seconds). This is the only case where the blueprint touches the primary |
| No PVC, or more than one, carries the label, or the member is down | Fails, locks nothing, moves nothing. Every retry fails the same way, so the backup fails. The error message gives the commands to label one secondary by hand |

`backupPosthook` moves the label only after a successful lock. After a failed attempt it does not
touch it.

> ⚠️ **Do not move the label by hand while a backup is running.** The blueprint cannot detect
> that the PVC Kasten snapshots is not the one it locked.

---

## Blueprint actions

| Action | Function | What it does |
|---|---|---|
| `backupPrehook` | KubeTask | Finds the PVC with `blueprint-ai/psmdb-backup-member=true` (the only mongod PVC the policy keeps). Fails if there is not exactly one. If its member is the primary, runs `rs.stepDown()` and waits until it is a secondary; fails if it does not become one. Calls `db.fsyncLock()` on that member, labels the pod `kasten.io/psmdb-fsync-locked=true`, and emits the PVC name as the restore-point artifact `psmdbMeta.quiescedPVC`. Never moves the PVC label |
| `backupPosthook` | KubeTask | Finds the locked pod, calls `db.fsyncUnlock()`, removes the pod label. Then keeps the `blueprint-ai/psmdb-backup-member` label where it is if that member is still a secondary, or moves it to a secondary (highest ordinal first), for the next backup. If no pod was locked (`backupPrehook` failed), does nothing else |
| `restorePrehook` | KubeTask | Kasten 9.0.10+, in-place restore only. Deletes the bound PSMDB CR; once the CR is gone, deletes the StatefulSet and all PVCs with `app.kubernetes.io/instance=<CR>,app.kubernetes.io/component=mongod`, and waits (up to 600 s) until the CR, StatefulSet, pods and PVCs are gone. Fails if they are still there after 600 s |
| `restorePosthook` | KubeTask | Puts the owner reference to the PSMDB CR back on the StatefulSet when it has none (Kasten restores it without one). Then waits (up to 600 s) until the replica set has a primary and a secondary, and puts the `blueprint-ai/psmdb-backup-member` label on a secondary for the next backup. The label step never fails the restore: if the replica set is not ready in time, it prints a warning (the label stays on the restored member; if that member is the primary, the next backup steps it down) |

All actions run in a `KubeTask` in `kasten-io` with the `kasten-tools` image.

---

## Prerequisites

### Operator namespace separation

Deploy the PSMDB operator in a dedicated namespace and workload clusters in separate
namespaces. This keeps operator lifecycle (GitOps / ArgoCD) independent of application
data managed by Kasten.

```bash
helm repo add percona https://percona.github.io/percona-helm-charts/
helm repo update

helm upgrade --install psmdb-operator percona/psmdb-operator \
  --namespace psmdb-operator --create-namespace \
  --version 1.22.0 \
  --set watchAllNamespaces=true \
  --wait
```

### Custom tool image

The blueprint uses `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11`, which adds `kubectl`
and `jq` to `gcr.io/kasten-images/kanister-tools:9.0.11` (the base image ships without
`kubectl`). Dockerfile: [`../images/kasten-tools/Dockerfile`](../images/kasten-tools/Dockerfile).
KubeTask phases that call `kubectl` must run in the `kasten-io` namespace for RBAC.

---

## Deploy the workload

```bash
kubectl create namespace psmdb-test

helm upgrade --install my-psmdb percona/psmdb-db \
  --namespace psmdb-test \
  --version 1.22.2 \
  --set replsets.rs0.size=3 \
  --set replsets.rs0.resources.requests.cpu=300m \
  --set replsets.rs0.resources.requests.memory=512Mi \
  --set replsets.rs0.resources.limits.cpu=500m \
  --set replsets.rs0.resources.limits.memory=1Gi \
  --set replsets.rs0.volumeSpec.pvc.storageClassName=ebs-sc \
  --set replsets.rs0.volumeSpec.pvc.resources.requests.storage=5Gi \
  --set pmm.enabled=false \
  --set backup.enabled=false \
  --set sharding.enabled=false \
  --wait --timeout=10m
```

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment.
> Replace it with a storage class that supports CSI snapshots on your cluster
> (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom class on bare-metal,
> and so on). The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not support CSI
> snapshots.

Wait for the cluster to become ready (the Helm `--wait` returns before the replica set is up):

```bash
kubectl get psmdb -n psmdb-test -w
# STATUS column should reach: ready
```

### Create test data

```bash
DBADMIN_USER=$(kubectl -n psmdb-test get secret my-psmdb-psmdb-db-secrets \
  -o jsonpath="{.data.MONGODB_DATABASE_ADMIN_USER}" | base64 -d)
DBADMIN_PASS=$(kubectl -n psmdb-test get secret my-psmdb-psmdb-db-secrets \
  -o jsonpath="{.data.MONGODB_DATABASE_ADMIN_PASSWORD}" | base64 -d)

# Run it on the primary (rs0-0 right after the install; check with db.hello().isWritablePrimary)
kubectl exec -n psmdb-test my-psmdb-psmdb-db-rs0-0 -c mongod -- \
  mongosh "mongodb://localhost:27017/admin" -u "$DBADMIN_USER" -p "$DBADMIN_PASS" \
  --quiet --eval '
db.getSiblingDB("testdb").customers.insertMany([
  {name:"Alice",email:"alice@example.com",plan:"gold"},
  {name:"Bob",email:"bob@example.com",plan:"silver"},
  {name:"Carol",email:"carol@example.com",plan:"gold"}
]);
print("count:", db.getSiblingDB("testdb").customers.countDocuments());
'
```

### Verify test data

```bash
kubectl exec -n psmdb-test my-psmdb-psmdb-db-rs0-0 -c mongod -- \
  mongosh "mongodb://localhost:27017/admin" -u "$DBADMIN_USER" -p "$DBADMIN_PASS" \
  --quiet --eval '
db.getMongo().setReadPref("primaryPreferred");
var docs = db.getSiblingDB("testdb").customers.find().toArray();
print("count:", docs.length);
docs.forEach(d => print(d.name, d.email, d.plan));
'
```

### Delete the workload

```bash
kubectl delete policy psmdb-percona-operator-example -n kasten-io --ignore-not-found
kubectl delete -f blueprintbinding.yaml -f blueprint.yaml --ignore-not-found
helm uninstall my-psmdb -n psmdb-test
kubectl delete namespace psmdb-test
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=psmdb-test
# Only if no other PSMDB cluster uses it:
helm uninstall psmdb-operator -n psmdb-operator
kubectl delete namespace psmdb-operator
```

---

## Deploy the blueprint

```bash
kubectl apply -f blueprint.yaml
kubectl apply -f blueprintbinding.yaml
```

---

## Backup policy

Apply [policy.yaml](policy.yaml) (replace the Location profile `s3-rph` with yours; it is
required for the Kanister phases). Its filter is the part that matters:

```yaml
filters:
  excludeResources:
    - resource: persistentvolumeclaims
      matchExpressions:
        - {key: app.kubernetes.io/component, operator: In, values: [mongod]}
        - {key: blueprint-ai/psmdb-backup-member, operator: NotIn, values: ["true"]}
```

It excludes the mongod PVCs that do not carry the label. PVCs of other applications in the
namespace (without `app.kubernetes.io/component=mongod`) are not affected. **Without this
filter, the backup holds all three PVCs and an in-place restore brings back the unlocked
copies** (see [Why only one PVC](#why-only-one-pvc-is-in-the-restore-point)).

**Before the first backup, label the PVC of one secondary** (once; the blueprint moves the label
after that). Without it, the backup fails with
`ERROR: 0 PVC(s) carry blueprint-ai/psmdb-backup-member=true (expected 1)`.

```bash
# Find a secondary
for i in 0 1 2; do
  kubectl exec -n psmdb-test my-psmdb-psmdb-db-rs0-$i -c mongod -- \
    mongosh "mongodb://localhost:27017/admin" -u "$DBADMIN_USER" -p "$DBADMIN_PASS" \
    --quiet --eval 'print("rs0-'$i'", db.hello().secondary ? "secondary" : "not secondary")'
done
kubectl label pvc mongod-data-my-psmdb-psmdb-db-rs0-2 -n psmdb-test \
  blueprint-ai/psmdb-backup-member=true   # the PVC of a secondary
```

Run the policy:

```bash
kubectl apply -f policy.yaml
kubectl create -f - <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-psmdb-
  namespace: kasten-io
spec:
  subject:
    kind: Policy
    name: psmdb-percona-operator-example
    namespace: kasten-io
EOF
kubectl get restorepoint -n psmdb-test
```

### Verify the backup hooks ran

The output of the phases is in the `kanister-svc` log (field `Pod_Out`):

```bash
kubectl logs -n kasten-io -l component=kanister --tail=10000 | \
  grep -E "Backup member|fsyncLock|fsyncUnlock|Next backup member|ERROR"
```

The quiesced PVC name is also in the restore point, as the artifact `psmdbMeta.quiescedPVC`
(visible in the Kasten UI in the restore point details).

---

## Restore

### Before a restore: what `restorePrehook` does

The operator and Kasten both act on the PVCs, and the old PVCs of the two other members must
not stay next to the restored one (an old copy could win the election, see
[Why only one PVC](#why-only-one-pvc-is-in-the-restore-point)). So the PSMDB CR and all mongod
PVCs must be deleted before Kasten restores.

On Kasten 9.0.10 and later, the `restorePrehook` action does this. **You do not run anything by
hand before a restore.** Kasten calls the action before it changes anything in the namespace,
once for each bound PSMDB CR, and only if that CR exists in the target namespace:

1. It deletes the PSMDB CR (`kubectl delete --ignore-not-found`, so a retry is safe). The
   operator stops the pods in order and removes its finalizer.
2. When the CR is gone, it deletes the StatefulSet and the PVCs with the labels
   `app.kubernetes.io/instance=<CR name>,app.kubernetes.io/component=mongod`.
3. It waits until the CR, the StatefulSet, the pods and the PVCs are all gone (up to 600 s).
4. Kasten then restores the backup member's PVC, the CR, the StatefulSet and the other
   objects. The operator takes the CR back; the two other members get new empty PVCs and copy
   the data from the restored member.

Why step 2 deletes by label: a StatefulSet that **Kasten restored** has no owner reference to
the CR, and the operator does not add one back (seen on Kasten 9.0.11 with operator 1.22.0:
before the first restore the StatefulSet was owned by the `PerconaServerMongoDB`, after it, by
nothing). After one Kasten restore, deleting the CR no longer deletes the StatefulSet. The
StatefulSet is deleted only after the CR is gone: while the CR exists, the operator recreates
it. The PVCs of a StatefulSet never have an owner, so they are always deleted explicitly.

If the objects are still there after 600 s, the action exits with an error
(`restorePrehook: ERROR still present after 600s: ...` in the `kanister-svc` log). Kasten
retries a failed `restorePrehook` (3 attempts in total), then the `RestoreAction` fails. **The
CR and some PVCs may already be deleted** in that case: Kasten does not undo a hook. Fix the
cause and run the restore again; the hook passes at once when everything is already gone.

When the PSMDB CR does not exist (the namespace is lost, you restore into a new namespace, or
you deleted the CR yourself), Kasten does not call `restorePrehook`, and the restore does not
fail because of it. If you deleted the CR yourself, also delete the StatefulSet and the PVCs
(the commands in the next section).

### After a restore: the StatefulSet owner reference

A StatefulSet that Kasten restores has no owner reference, and operator 1.22.0 does not add it
back. This has a second effect, worse than the garbage collection one: **Kasten then no longer
calls the blueprint bound to the PSMDB CR at backup time**. This is consistent with Kasten
finding the resource that owns the PVCs by following the owner references (StatefulSet → CR):
without the reference, the StatefulSet is the top resource, and no blueprint is bound to it.

Seen on Kasten 9.0.11, with an earlier version of this blueprint whose `restorePosthook` did not
fix it: the first backup after an in-place restore was `Complete`, it held the labelled PVC, and
**no `backupPrehook` or `backupPosthook` ran** (no `fsyncLock`, no artifact, nothing in the
`kanister-svc` log). After the owner reference was put back on the StatefulSet by hand, the next
backup ran both hooks again.

So `restorePosthook` puts the owner reference back
(`apiVersion: psmdb.percona.com/v1, kind: PerconaServerMongoDB, controller: true`, with the
uid of the restored CR), as the operator had set it before the restore. If you restore without
this blueprint, or on a Kasten that fails before `restorePosthook`, check it yourself:

```bash
kubectl get statefulset -n psmdb-test -l app.kubernetes.io/component=mongod \
  -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.ownerReferences[*].kind}{"\n"}{end}'
# Must print: my-psmdb-psmdb-db-rs0 PerconaServerMongoDB
```

This also concerns the previous version of this blueprint: after any Kasten restore, its
backups ran without `fsyncLock`.

### Only on Kasten before 9.0.10

Only on Kasten before 9.0.10 (the `restorePrehook` action is ignored there). Run these commands
before you create the `RestoreAction`:

```bash
APP_NS=psmdb-test
CR_NAME=my-psmdb-psmdb-db
SEL="app.kubernetes.io/instance=${CR_NAME},app.kubernetes.io/component=mongod"

kubectl delete psmdb ${CR_NAME} -n ${APP_NS} --ignore-not-found
kubectl wait psmdb/${CR_NAME} -n ${APP_NS} --for=delete --timeout=300s 2>/dev/null || true
# After a previous Kasten restore the StatefulSet has no owner and is not deleted with the CR
kubectl delete statefulset,pvc -n ${APP_NS} -l "${SEL}" --ignore-not-found
kubectl wait pod,pvc -n ${APP_NS} -l "${SEL}" --for=delete --timeout=300s
```

### Restore points taken with the previous version of this blueprint

The previous version did not filter the PVCs: its restore points hold all three mongod PVCs.
For those restore points the `RestoreAction` must still exclude the two PVCs that were not
quiesced, by name. The quiesced one is the `psmdbMeta.quiescedPVC` artifact of the restore
point (Kasten UI, restore point details). For example, if it is `rs0-2`:

```yaml
  filters:
    excludeResources:
    - name: "mongod-data-my-psmdb-psmdb-db-rs0-0"
    - name: "mongod-data-my-psmdb-psmdb-db-rs0-1"
```

### Trigger the RestoreAction

No preparation and no filter are needed for a restore point taken with this version.

```bash
kubectl get restorepoint -n psmdb-test

kubectl create -f - --validate=false <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-
  namespace: psmdb-test
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: <RESTORE_POINT_NAME>
    namespace: psmdb-test
  targetNamespace: psmdb-test
  # No profile needed on 9.x — Kasten extracts the location profile from the RestorePointContent.
EOF
```

The RestoreAction restores one volume (the backup member's PVC). When it is `Complete`, the
replica set has a primary and the restorePosthook has labelled a secondary for the next backup.
Check the data with the [Verify test data](#verify-test-data) command.

### What remains manual

On Kasten 9.0.10 and later, with a restore point taken by this version, in place: **nothing**.

- On Kasten before 9.0.10: the commands in [Only on Kasten before 9.0.10](#only-on-kasten-before-9010).
- Restore points taken by the previous version of the blueprint: the `excludeResources` filter
  above. A hook cannot change the filters of a restore.
- The policy must keep the filter from [policy.yaml](policy.yaml). It is part of the blueprint.

---

## Test results (Kasten 9.0.11, EKS 1.33)

All runs through a Kasten `RunAction` / `RestoreAction`, policy [policy.yaml](policy.yaml),
profile `s3-rph` (S3 Location profile), local snapshots (no export). Test data: 3 documents in
`testdb.customers`; before each restore they were replaced by one document (`Mallory`). Times
are from the action's `startTime` to `endTime`.

| Test | Result |
|---|---|
| First backup, no PVC labelled (earlier `backupPrehook`, which moved the label and failed) | Attempt 1 failed and put the label on `rs0-2`. Kasten retried by itself; attempt 2 locked `rs0-2` and the backup was `Complete` in 2 min 32 s. But the restore point held the snapshot of `rs0-2` and **no PVC spec**. Restore point deleted. This is why `backupPrehook` no longer moves the label |
| Is the filter applied before `backupPrehook`? (test version of the hook that moved the label from `rs0-2` to `rs0-1` and locked `rs0-1`) | Kasten snapshotted `rs0-2`, the PVC labelled when the backup started. So the label must be in place before the backup. Restore point deleted |
| Backup | `Complete` in 1 min 32 s: `Backup member: …-rs0-1 … role: secondary`, `fsyncLock lockCount: 1`, then `fsyncUnlock lockCount: 0`, `Next backup member: …-rs0-1 (unchanged)`. One volume |
| In-place restore 1 (StatefulSet created by the operator) | **`Complete` in 2 min 46 s, no manual step.** `restorePrehook`: `CR, StatefulSet, pods and PVCs deleted after 32s`. Kasten restored `rs0-1`; the operator created new PVCs for `rs0-0` and `rs0-2`. `rs0-1` became primary; 3 documents on all three members |
| In-place restore 2, right after (StatefulSet restored by Kasten, **no owner reference**) | **`Complete` in 2 min 32 s.** `restorePrehook` deleted the StatefulSet by label: `deleted after 36s`. Data back on all members |
| Backup after these two restores (earlier `restorePosthook`, without the owner-reference step) | `Complete`, one volume, but **no hook ran**: no `fsyncLock`, no artifact. The StatefulSet had no owner reference. After `kubectl patch` of the owner reference, the next backup ran both hooks. This is why `restorePosthook` now sets it |
| In-place restore 3 (current `restorePrehook` and `restorePosthook`) | `Complete` in 2 min 35 s. `restorePrehook` 37 s. `restorePosthook`: `owner reference set on statefulset.apps/my-psmdb-psmdb-db-rs0 -> PerconaServerMongoDB/my-psmdb-psmdb-db`, `next backup member: …-rs0-1`. Data back |
| Backup after restore 3 | `Complete` in 1 min 29 s, both hooks ran (`fsyncLock` on `rs0-1`) |
| In-place restore 4, right after restore 3 | `Complete` in 2 min 35 s. `restorePrehook` 36 s, owner reference set again, data back on all members |
| Backup with the label on the **primary** (simulated failover), earlier `backupPrehook` | Attempt 1: `ERROR: …-rs0-1 is primary, not a secondary. Nothing is locked.`, label moved to `rs0-2`. Kasten retried 32 s later; attempt 2 locked `rs0-2`; `Complete` in 2 min 01 s. The restore point held the **PVC spec of `rs0-1` and the snapshot of `rs0-2`**. A restore from it (after the manual steps) never finished: the restored PVC `rs0-1` could not bind (`volume "pvc-…" already bound to a different claim`), its pod stayed `Pending`, the CR was not restored, progress stayed at 92 %. Restore cancelled, restore point deleted |
| Restore after the [manual steps](#only-on-kasten-before-9010) were run by hand (namespace left broken by the cancelled restore) | Manual steps took 6 s. `restorePrehook` **not called** (no CR), no error. `Complete` in 1 min 49 s. `restorePosthook` set the owner reference and labelled `rs0-2`. 3 documents on all members |
| Backup with the label on the **primary** (current `backupPrehook`) | `Backup member is the primary: rs.stepDown() before the lock`, `… after stepDown: secondary` (3 s later), `fsyncLock lockCount: 1` on `rs0-1`. `Complete` in 1 min 39 s. Restore point: spec **and** snapshot of `rs0-1`, artifact `rs0-1`. `rs0-0` became primary |
| Backup with **no** labelled PVC (current `backupPrehook`) | 3 attempts, each `ERROR: 0 PVC(s) carry blueprint-ai/psmdb-backup-member=true (expected 1). Nothing is locked.`; `backupPosthook`: `nothing to unlock, label not moved`. `BackupAction` `Failed` after 1 min 35 s, no restore point |
| In-place restore 5 (current blueprint) from the stepDown backup | `Complete` in 2 min 24 s. `restorePrehook` 37 s; owner reference set; data back on all members. The next backup was `Complete` in 1 min 42 s with both hooks (`fsyncLock` on `rs0-2`) |

Not tested: a restore after deleting the namespace, a restore into a new namespace, an export
and a restore from the exported restore point, Kasten versions before 9.0.10 (where the manual
steps apply), a restore point taken by the previous version of the blueprint, a backup while
the backup member is down, a storage backend
that really takes fuzzy snapshots (EBS snapshots are crash-consistent), and a sharded cluster.

---

## Initial prompt

> Create a blueprint for MongoDB deployed with the Percona operator.
