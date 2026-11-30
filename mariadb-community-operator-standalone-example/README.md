# Kasten Blueprint — MariaDB Community Operator (Standalone)

## Tested versions

| Component | Version |
|---|---|
| Kubernetes | 1.33 (EKS) |
| Kasten | 9.0.11 |
| mariadb-operator (Helm charts `mariadb-operator-crds` and `mariadb-operator`) | 25.10.4 |
| MariaDB | 11.8.5 |
| Storage class | `ebs-sc` (EBS CSI, gp3), VolumeSnapshotClass `ebs-vsc` |
| Tools image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` |

> **`restorePrehook` needs Kasten 9.0.10 or later.** Check your version with `helm ls -n kasten-io`
> (or the operator CSV on OpenShift). An older Kasten ignores this action: the backup still
> works, but you must run the [manual steps](#before-a-restore-on-kasten-older-than-9010) before
> every in-place restore. The blueprint was first developed on Kasten 8.5.2 (Kubernetes 1.32);
> the version above is the last full test.

## Scope

This blueprint targets **standalone MariaDB instances** (replicas: 1) managed by the
[mariadb-operator](https://github.com/mariadb-operator/mariadb-operator) community operator.
Galera clusters and replicated topologies are out of scope.

## Chosen pattern: 2 — Quiesce / Unquiesce

### Rationale

| Pattern | Feasible? | Notes |
|---------|-----------|-------|
| 1 — Fence and quiesce a replica | ❌ | Standalone has no replica |
| 2 — Quiesce | ✅ **Chosen** | See below |
| 3/4 — Dump to temp PVC | Feasible | Ruled out: no incrementality |

**Why pattern 2:**

MariaDB exposes a standard quiesce primitive for InnoDB workloads:

```sql
FLUSH TABLES WITH READ LOCK;
FLUSH LOGS;
```

This blocks new writes and flushes all dirty pages and binary logs to disk, producing a
crash-consistent snapshot that InnoDB recovers cleanly on startup. After Kasten completes
the PVC snapshot, `UNLOCK TABLES` is issued in `backupPosthook` to resume normal operation.

Advantages:
- **Incremental**: Kasten snapshots the PVC delta between backups — backup time stays constant
  as the database grows.
- **No extra PVC**: No dump pod or temporary storage needed.
- **Simple restore**: on an in-place restore, a `restorePrehook` deletes the MariaDB CR so the
  operator stops (see [Before a restore](#before-a-restore-what-restoreprehook-does)).
  Kasten restores the PVC; MariaDB starts up cleanly from the snapshot.
  The `FLUSH TABLES WITH READ LOCK` lock is a session-level in-memory state — it does not
  persist on disk. InnoDB sees a clean checkpoint and starts normally without any unlock step.
  A `restorePosthook` puts the owner reference back on the restored StatefulSet (see
  [After a restore](#after-a-restore-the-statefulset-owner)), waits for the operator to
  reconcile the CR to `Ready`, and then verifies the database accepts connections.

Limitation:
- Granular restore (single table or database) is not possible — the whole PVC is restored.
  If granular restore is required, switch to pattern 9 (logical dump on temp PVC).

## Operator ownership chain

```
MariaDB CR  (k8s.mariadb.com/v1alpha1)
  └── StatefulSet  (<name>)
        ├── Pod  (<name>-0)
        └── PVC  (storage-<name>-0)
```

Kasten discovers PVCs through the ownership chain from the MariaDB CR.
The blueprint is bound to the **MariaDB custom resource** via a BlueprintBinding.

## Blueprint actions

| Action | What it does |
|--------|-------------|
| `backupPrehook` | `FLUSH TABLES WITH READ LOCK; FLUSH LOGS;` — quiesces MariaDB |
| `backupPosthook` | `UNLOCK TABLES;` — unquiesces after Kasten PVC snapshot is ready |
| `restorePrehook` | Kasten 9.0.10+, in-place restore only. Deletes the bound MariaDB CR, then (once the CR is gone) the StatefulSet `<name>`, and waits (up to 300 s) until the CR, the StatefulSet and the pod `<name>-0` are gone, so the operator does not recreate the PVC while Kasten replaces it. Fails if they are still there after 300 s. Runs in a `KubeTask` in `kasten-io` with the `kasten-tools` image |
| `restorePosthook` | 1. `KubeTask` in `kasten-io`: if the StatefulSet `<name>` has no owner reference, sets one to the restored MariaDB CR (its live UID). Without it, the next backups do not call `backupPrehook` / `backupPosthook`. 2. WaitV2 until the MariaDB CR reaches `Ready=True`. 3. `SELECT 1` inside the pod to confirm the database accepts connections |

## Before a restore: what `restorePrehook` does

The operator and Kasten both act on the PVC `storage-<name>-0`. If the operator keeps running
during an in-place restore, it recreates the PVC as soon as Kasten deletes it, and the restore
times out. So the MariaDB CR must be deleted before Kasten replaces the PVC.

On Kasten 9.0.10 and later, the `restorePrehook` action does this. **You do not run anything by
hand before a restore.** Kasten calls the action before it changes anything in the namespace,
once for each bound MariaDB CR, and only if that CR exists in the target namespace:

1. It deletes the MariaDB CR (`kubectl delete --ignore-not-found`, so a retry is safe).
2. When the CR is gone, it deletes the StatefulSet `<name>`, and Kubernetes deletes the pod.
   The PVC has no owner, so it stays.
3. The action waits until the CR, the StatefulSet and the pod `<name>-0` are all gone (up to
   300 s), then waits 5 s more.
4. Kasten replaces the PVC from the restore point, then restores the StatefulSet and the
   MariaDB CR. The operator takes the restored CR back and starts the pod on the restored PVC.

If the objects are still there after 300 s, the action exits with an error
(`restorePrehook: ERROR still present after 300s: ...` in the `kanister-svc` log). Kasten retries
a failed `restorePrehook` (3 attempts in total), then the `RestoreAction` fails. The data is not
changed in that case, but **the MariaDB CR may already be deleted**: Kasten does not undo a
hook. To get the database back, re-apply the CR (`kubectl apply -f operator/mariadb.yaml`) or
fix the cause and run the restore again.

Why step 2 deletes the StatefulSet itself: a StatefulSet created by the operator has an owner
reference to the CR, so Kubernetes deletes it with the CR. But a StatefulSet that **Kasten
restored** has no owner reference, and the operator does not add one when it takes the restored
CR back (seen on Kasten 9.0.11 with operator 25.10.4). So after one Kasten restore, deleting the
CR alone leaves the StatefulSet and its pod running on the PVC, and a hook that only deleted
the CR waited 300 s and failed (this happened during the tests). Deleting the StatefulSet only
after the CR is gone matters: while the CR exists, the operator recreates a deleted StatefulSet.
Since the `restorePosthook` puts the owner reference back (next section), step 2 usually finds
the StatefulSet already gone. It stays as a safety net, for a StatefulSet restored before this
fix.

When the MariaDB CR does not exist (the namespace is lost, you restore into a new namespace, or
you deleted the CR yourself), Kasten does not call `restorePrehook`, and the restore does not
fail because of it. After a namespace loss or into a new namespace there is nothing to stop. If
you delete the CR yourself, wait for the pod to go. If the StatefulSet is still there (it has no
owner reference, see the next section), delete it too (the commands in
[Before a restore on Kasten older than 9.0.10](#before-a-restore-on-kasten-older-than-9010)).

## After a restore: the StatefulSet owner

**Problem.** A StatefulSet that Kasten restores has no owner reference, and the operator does
not add one back (seen on Kasten 9.0.11 with operator 25.10.4). This has a second effect,
worse than the one above: **the next backups no longer run the blueprint.** When the
StatefulSet has no owner, Kasten does not call `backupPrehook` and `backupPosthook` on the MariaDB
CR. The backup is still `Complete`, with no error and no warning, but MariaDB is not quiesced:
the snapshot is only crash-consistent, and the MyISAM system tables (`mysql.*`) are not
protected by the lock.

This was tested: backup, in-place restore, backup. The second backup completed in 1 min 23 s
with no `backupPrehook` or `backupPosthook` in the `kanister-svc` log.

**What the blueprint does.** The first phase of `restorePosthook` reads the UID of the restored
MariaDB CR and sets it as the controller owner of the StatefulSet `<name>`, if the StatefulSet
has no owner. The next backups then run the hooks again, and deleting the CR deletes the
StatefulSet again (normal garbage collection).

**If you restored with an earlier version of this blueprint**, your StatefulSet may have no
owner, and your backups may be running without the lock. Check, and repair by hand once:

```bash
kubectl get statefulset mariadb -n mariadb-test -o jsonpath='{.metadata.ownerReferences}'
# Empty output: no owner. Set it to the live MariaDB CR:
CR_UID=$(kubectl get mariadb mariadb -n mariadb-test -o jsonpath='{.metadata.uid}')
kubectl patch statefulset mariadb -n mariadb-test --type=merge -p \
  "{\"metadata\":{\"ownerReferences\":[{\"apiVersion\":\"k8s.mariadb.com/v1alpha1\",\"kind\":\"MariaDB\",\"name\":\"mariadb\",\"uid\":\"${CR_UID}\",\"controller\":true,\"blockOwnerDeletion\":true}]}}"
```

To confirm a backup really quiesced MariaDB, look for the hook output in the `kanister-svc` log
during the backup:

```bash
kubectl logs -n kasten-io -l run=kanister-svc --since=15m | grep -E 'Lock acquired|Unquiesce complete'
```

### Before a restore on Kasten older than 9.0.10

Only on Kasten before 9.0.10 (the `restorePrehook` action is ignored there). Run these commands
before you trigger the restore. Replace `mariadb-test` and `mariadb` with your namespace and
MariaDB CR name:

```bash
kubectl delete mariadb mariadb -n mariadb-test --ignore-not-found=true
kubectl wait mariadb/mariadb -n mariadb-test --for=delete --timeout=120s 2>/dev/null || true
# After a previous Kasten restore the StatefulSet has no owner and is not deleted with the CR
kubectl delete statefulset mariadb -n mariadb-test --ignore-not-found=true
kubectl wait statefulset/mariadb -n mariadb-test --for=delete --timeout=120s 2>/dev/null || true
kubectl wait pod/mariadb-0 -n mariadb-test --for=delete --timeout=120s 2>/dev/null || true
sleep 5
```

## Test results (Kasten 9.0.11, EKS 1.33)

All runs through a Kasten `RunAction` / `RestoreAction`, profile `s3-rph` (S3 location
profile), local snapshot (no export).

### Final test: backup and restore in a row, with the current blueprint

Each backup was checked in the `kanister-svc` log for `Lock acquired` and `Unquiesce complete`.

| # | Step | Result |
|---|---|---|
| 1 | Backup (fresh deploy, StatefulSet created by the operator) | `Complete` in 1 min 57 s. Hooks ran: `Lock acquired (PID=153)`, `Lock process 153 killed`, `Unquiesce complete` |
| 2 | In-place restore, blueprint **without** the owner fix | `Complete` in 1 min 25 s. Afterwards the StatefulSet has **no owner** |
| 3 | Backup | `Complete` in 1 min 23 s, but **no `backupPrehook` / `backupPosthook`** in the log: MariaDB was not quiesced. This is the problem the fix solves |
| 4 | In-place restore (table dropped before), current blueprint | `Complete` in 1 min 39 s. `restorePrehook`: CR deleted, `statefulset.apps "mariadb" deleted` (it had no owner), all gone after 3 s. `restorePosthook`: `owner reference set on statefulset/mariadb -> MariaDB/mariadb (<uid>)`, UID equal to the restored CR. 3 rows back |
| 5 | Backup | `Complete` in 1 min 50 s. Hooks ran (`Lock acquired (PID=96)` … `Unquiesce complete`) |
| 6 | In-place restore (one row deleted before) | `Complete` in 1 min 31 s. `restorePrehook`: CR deleted; the StatefulSet now had an owner and was garbage-collected with the CR (no explicit delete needed). `restorePosthook` set the owner again. 3 rows back |
| 7 | Backup | `Complete` in 1 min 44 s. Hooks ran (`Lock acquired (PID=120)` … `Unquiesce complete`) |
| 8 | Restore after deleting only the CR by hand (table dropped before) | The StatefulSet was garbage-collected with the CR. `restorePrehook` **not called**, no error. `Complete` in 1 min 14 s, `restorePosthook` set the owner, 3 rows back |
| 9 | Backup | `Complete` in 1 min 38 s. Hooks ran (`Lock acquired (PID=107)` … `Unquiesce complete`) |
| 10 | Manual repair: owner reference removed, then set again with the commands in [After a restore](#after-a-restore-the-statefulset-owner); backup | `Complete` in 1 min 32 s. Hooks ran (`Lock acquired (PID=355)` … `Unquiesce complete`) |

### Earlier runs that shaped the blueprint

| Test | Result |
|---|---|
| In-place restore, StatefulSet created by the operator, first version of the hook | `restorePrehook`: `MariaDB CR, StatefulSet and pod deleted after 4s` (garbage collection). The `restorePosthook` then timed out (wrong `apiVersion` in its WaitV2, see below); restore cancelled, data already restored |
| In-place restore, StatefulSet restored by Kasten, hook deleting only the CR | `restorePrehook` failed after 300 s: `ERROR still present after 300s: statefulset.apps/mariadb pod/mariadb-0`. Data not changed, CR deleted. Restore cancelled. This is why the hook also deletes the StatefulSet |

> **Fixed during these tests:** the `restorePosthook` WaitV2 used `apiVersion: v1` for the
> MariaDB CR, but the CRD serves only `v1alpha1`. The wait never saw the CR and failed after
> 300 s although the CR was `Ready=True`. It now uses `v1alpha1`.

Not tested: a restore after deleting the namespace, a restore into a new namespace, an export
and a restore from the exported restore point, and Kasten versions before 9.0.10 (where the
manual steps above apply).

---

## Dependencies

- mariadb-operator installed in the cluster (Helm chart `mariadb-operator/mariadb-operator`)
- A Kubernetes Secret holding the MariaDB root password (created by the operator by default)
- The blueprint and BlueprintBinding deployed in the `kasten-io` namespace
- Custom image `ghcr.io/kastenhq/blueprint-ai/kasten-tools:<kasten-version>` for the `restorePrehook`
  `KubeTask`, which needs `kubectl` (the standard `gcr.io/kasten-images/kanister-tools` image does
  not include it).
  Dockerfile: [`../images/kasten-tools/Dockerfile`](../images/kasten-tools/Dockerfile)

## Custom images

| Image | Base | Added | Dockerfile |
|-------|------|-------|------------|
| `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` | `gcr.io/kasten-images/kanister-tools:9.0.11` | `kubectl` v1.32.0, `jq` | [`../images/kasten-tools/Dockerfile`](../images/kasten-tools/Dockerfile) |

To rebuild for a different Kasten version:
```bash
docker build --build-arg KASTEN_VERSION=<version> -t ghcr.io/kastenhq/blueprint-ai/kasten-tools:<version> ../images/kasten-tools/
docker push ghcr.io/kastenhq/blueprint-ai/kasten-tools:<version>
```

> `kasten-tools` is the **shared** tool image — its canonical Dockerfile lives at
> [`../images/kasten-tools/`](../images/kasten-tools/) and is built by this repository's CI, so
> pushing to `ghcr.io/kastenhq/blueprint-ai` will fail with `unauthorized`. Substitute your own
> registry. See [`../images/kasten-tools/README.md`](../images/kasten-tools/README.md) for the
> published tags and the air-gapped build instructions.

## Deploying the test workload

### 1 — Install mariadb-operator

```bash
helm repo add mariadb-operator https://helm.mariadb.com/mariadb-operator
helm repo update
# The CRDs are in a separate chart. Install it first: without the CRDs, the operator pod
# restarts in a loop ("Unable to create controller").
helm install mariadb-operator-crds mariadb-operator/mariadb-operator-crds --version 25.10.4 \
  --namespace mariadb-operator --create-namespace
helm install mariadb-operator mariadb-operator/mariadb-operator --version 25.10.4 \
  --namespace mariadb-operator \
  --wait
```

### 2 — Deploy MariaDB

```bash
kubectl create namespace mariadb-test
kubectl apply -f operator/mariadb-root-secret.yaml
kubectl apply -f operator/mariadb.yaml
# Wait for the instance to be ready
kubectl wait mariadb/mariadb -n mariadb-test --for=condition=Ready --timeout=120s
```

> **Storage class**: `ebs-sc` (in `operator/mariadb.yaml`) is the AWS EBS CSI storage class used
> in our test environment. Replace it with a storage class that supports CSI snapshots on your
> cluster (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom class on
> bare-metal, and so on). The class must have a matching `VolumeSnapshotClass` registered with
> Kasten. Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not
> support CSI snapshots.

### 3 — Create test data

```bash
kubectl exec -n mariadb-test mariadb-0 -c mariadb -- bash -c '
mariadb -uroot -p"${MARIADB_ROOT_PASSWORD}" -e "
  CREATE DATABASE IF NOT EXISTS test;
  USE test;
  CREATE TABLE IF NOT EXISTS employees (id INT, name VARCHAR(50), dept VARCHAR(50));
  INSERT INTO employees VALUES
    (1, '"'"'Alice'"'"', '"'"'Engineering'"'"'),
    (2, '"'"'Bob'"'"',   '"'"'Marketing'"'"'),
    (3, '"'"'Carol'"'"', '"'"'Engineering'"'"');
  SELECT * FROM employees;
"'
```

Expected output:
```
id  name   dept
1   Alice  Engineering
2   Bob    Marketing
3   Carol  Engineering
```

### 4 — Deploy the blueprint and binding

```bash
kubectl apply -f blueprint.yaml
kubectl apply -f blueprintbinding.yaml
```

### 5 — Back up with Kasten

Create an on-demand policy for the namespace and run it. Replace `s3-rph` with a Location
profile on your cluster:

```bash
kubectl apply -f - <<'EOF'
apiVersion: config.kio.kasten.io/v1alpha1
kind: Policy
metadata:
  name: mariadb-community-operator-standalone
  namespace: kasten-io
spec:
  frequency: '@onDemand'
  selector:
    matchExpressions:
      - key: k10.kasten.io/appNamespace
        operator: In
        values: [mariadb-test]
  actions:
    - action: backup
      backupParameters:
        profile: {name: s3-rph, namespace: kasten-io}
EOF

kubectl create -f - <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-mariadb-
  namespace: kasten-io
spec:
  subject:
    kind: Policy
    name: mariadb-community-operator-standalone
    namespace: kasten-io
EOF
kubectl get restorepoint -n mariadb-test
```

### 6 — Corrupt the data and restore in place

No preparation is needed on Kasten 9.0.10+: `restorePrehook` stops the operator (see
[Before a restore](#before-a-restore-what-restoreprehook-does)).

```bash
kubectl exec -n mariadb-test mariadb-0 -c mariadb -- bash -c '
mariadb -uroot -p"${MARIADB_ROOT_PASSWORD}" -e "USE test; DROP TABLE employees;"'

kubectl create -f - <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-mariadb-
  namespace: mariadb-test
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: <RESTORE_POINT_NAME>
    namespace: mariadb-test
  targetNamespace: mariadb-test
EOF
```

When the `RestoreAction` is `Complete`, re-run the SELECT to confirm the data is back:

```bash
kubectl exec -n mariadb-test mariadb-0 -c mariadb -- bash -c '
mariadb -uroot -p"${MARIADB_ROOT_PASSWORD}" -e "USE test; SELECT * FROM employees;"'
```

## Removing the test workload

```bash
# Remove the policy, the blueprint and the binding
kubectl delete policy mariadb-community-operator-standalone -n kasten-io --ignore-not-found
kubectl delete -f blueprintbinding.yaml --ignore-not-found
kubectl delete -f blueprint.yaml --ignore-not-found

# Delete the MariaDB instance. The operator garbage-collects the StatefulSet and pod it
# created; a StatefulSet restored by Kasten has no owner, so delete it explicitly.
# The PVC is retained by default — delete it explicitly too.
kubectl delete -f operator/mariadb.yaml --ignore-not-found
kubectl delete statefulset mariadb -n mariadb-test --ignore-not-found
kubectl delete pvc storage-mariadb-0 -n mariadb-test --ignore-not-found

# Delete the namespace and the root-password secret
kubectl delete namespace mariadb-test --ignore-not-found

# Uninstall mariadb-operator (only if no other MariaDB instances exist in the cluster)
helm uninstall mariadb-operator -n mariadb-operator
helm uninstall mariadb-operator-crds -n mariadb-operator   # deletes the CRDs
kubectl delete namespace mariadb-operator --ignore-not-found

# Delete the restorepoint content for this namespace 
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=mariadb-test
```

## Files

| File | Description |
|------|-------------|
| `operator/mariadb-root-secret.yaml` | Kubernetes Secret with the MariaDB root password |
| `operator/mariadb.yaml` | MariaDB CR for the test deployment |
| `blueprint.yaml` | Kasten Blueprint |
| `blueprintbinding.yaml` | BlueprintBinding targeting all MariaDB CRs |
| [`../images/kasten-tools/Dockerfile`](../images/kasten-tools/Dockerfile) | Dockerfile for `ghcr.io/kastenhq/blueprint-ai/kasten-tools` |

---

## Initial prompt

> Create a blueprint to back up a MariaDB standalone database using the MariaDB operator
> https://mariadb.com/docs/server/server-management/automated-mariadb-deployment-and-administration/kubernetes-and-mariadb/kubernetes-operators-for-mariadb.
