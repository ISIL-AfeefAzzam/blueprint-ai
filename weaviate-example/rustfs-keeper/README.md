# Weaviate — native backup to a RustFS keeper (pattern 5)

Back up a **Weaviate cluster** (Helm chart, one or several nodes) **with no downtime**. Weaviate
writes its own backup (module `backup-s3`) to a small S3 server, RustFS, that runs in the same
namespace. RustFS stores the backup on a permanent PVC, the *keeper* PVC. Kasten snapshots that PVC
only, and exports it. Kasten is the data mover; Weaviate prepares a consistent copy of its files.

The other blueprint of this folder, [stop-start](../stop-start/), stops Weaviate at every backup. The
[index](../README.md) compares the two.

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.36.5` (EKS, 4 × `m5.xlarge`) |
| Kasten | `9.0.11` (`helm ls -n kasten-io`) |
| Weaviate | `1.41.0`, Helm chart `weaviate/weaviate` `17.9.0`, 3 nodes, module `backup-s3` |
| Keeper | RustFS `1.0.7` (`rustfs/rustfs:1.0.7`) |
| Storage | AWS EBS CSI `v1.68.1`, class `ebs-sc` (gp3), VolumeSnapshotClass `ebs-vsc` |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../../images/kasten-tools/Dockerfile)) |
| Export target | S3 (an in-cluster RustFS in our tests) |

Incremental backups need **Weaviate 1.37 or later**. Older versions ignore the base backup and write
a full backup every time, without an error.

## Pattern

**Pattern 5 — Database snapshot through a local S3 keeper**
([kasten-kanister.md](../../kasten-kanister.md#5-database-dump-or-snapshot-through-local-minio-keeper-pvc-mounted-by-keeper-keeper-exposes-s3-protocol)).

```
 namespace weaviate-keeper-test
 ┌──────────────────────────────────────────────────────────────────────┐
 │  Weaviate StatefulSet (3 nodes)           RustFS keeper Deployment    │
 │  weaviate-0  weaviate-1  weaviate-2 ──S3──► weaviate-backup-keeper     │
 │  data PVCs: NOT in the backup                     │                   │
 │                                         PVC weaviate-backup-keeper ◄──┼── Kasten snapshot
 │                                         /data/weaviate-backups/<id>/  │   + export
 └──────────────────────────────────────────────────────────────────────┘
```

How a Weaviate backup works, as far as it matters here:

| | |
|---|---|
| What it copies | The files of every shard on every node, plus the schema. Before it copies a shard, Weaviate pauses its background compaction and flushes its memtables, so the copied files are complete |
| Writes during the backup | Accepted. A backup takes 5–6 s at the sizes we tested |
| Incremental | Since 1.37. A backup names a base backup (`incremental_base_backup_id`); a file the base already holds is stored as a pointer. The base can itself be incremental: this forms a **chain**. Deleting a backup of the chain breaks every backup after it |
| Compression | gzip by default. Kopia cannot compress the export any further |
| Restore | `POST /v1/backups/s3/<id>/restore`. Needs the same node names and node count. **Fails if a collection of the backup already exists**, so the blueprint drops those collections first |

Why the Weaviate data PVCs are left out of the backup: a CSI snapshot of a running Weaviate is not
reliable, even after `sync`. We tested it; see [stop-start Step 3](../stop-start/README.md#step-3--manual-validation-no-blueprint).
The native backup is the copy to restore from. On a restore, Weaviate starts on its existing PVCs
(in-place restore) or on new empty ones (after a namespace loss), then `restorePosthook` restores the
backup.

## Backup chain on the keeper

`backupPrehook` ([backup.sh](scripts/backup.sh)) decides at every run:

| Situation | What it does |
|---|---|
| No backup of this blueprint on the keeper | Full backup |
| Chain shorter than `FULL_EVERY` | Incremental backup, based on the newest one |
| Chain holds `FULL_EVERY` backups | Full backup, then **deletes every older backup from the keeper** |

`FULL_EVERY` is the annotation `blueprint-ai/weaviate-full-every` on the keeper Deployment (default
`7`: a full backup every 7 backups, so once a week with a daily policy).

Deleting the previous chain is safe for the Kasten restore points: each restore point holds its
**own snapshot** of the keeper volume, taken when the backup ran, with the whole chain it needs. The
live keeper only needs the current chain, to build the next incremental backup. So the keeper
volume holds at most one chain, and **there is no `delete` action**: when a restore point expires,
Kasten deletes its snapshot, and nothing remains on the keeper.

The blueprint reads the base of each backup from the keeper (`<id>/<node>/backup.json`, field
`baseBackupId`), not from the Weaviate API: on `1.41.0`, `GET /v1/backups/s3` returned
`incremental_base_backup_id: null` for every backup with anonymous access. The Weaviate
documentation says the field is shown to root users only.

## Step 2 — Deploy Weaviate, the keeper and test data

```bash
NS=weaviate-keeper-test
kubectl create ns $NS
kubectl apply -f ../workload/storageclass.yaml          # only if you do not have these classes
kubectl apply -f workload/keeper.yaml                   # Secret, PVC, RustFS, Service, bucket Job
kubectl wait job/weaviate-backup-bucket -n $NS --for=condition=complete --timeout=300s

helm repo add weaviate https://weaviate.github.io/weaviate-helm
helm install weaviate weaviate/weaviate --version 17.9.0 -n $NS \
  -f ../workload/values.yaml -f workload/values-backup-s3.yaml
kubectl rollout status sts/weaviate -n $NS --timeout=600s
```

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment
> ([storageclass.yaml](../workload/storageclass.yaml), with its VolumeSnapshotClass `ebs-vsc`).
> Replace it in [values.yaml](../workload/values.yaml) and [keeper.yaml](workload/keeper.yaml) with a
> storage class that supports CSI snapshots on your cluster (for example, `managed-csi` on AKS,
> `standard-rwo` on GKE, your custom class on bare-metal, and so on). The class must have a matching
> `VolumeSnapshotClass` registered with Kasten. Do **not** use legacy in-tree classes (for example,
> `gp2` on AWS) — they do not support CSI snapshots.

[keeper.yaml](workload/keeper.yaml) creates the keeper with:

- the label `blueprint-ai/weaviate-keeper=true` on the Deployment: the BlueprintBinding selects it;
- the annotation `blueprint-ai/weaviate-statefulset: weaviate` on the Deployment: the Weaviate
  StatefulSet the keeper serves;
- the label `blueprint-ai/weaviate-keeper-data=true` on the PVC: the PVC the blueprint flushes;
- the Secret `weaviate-backup-s3`, used both by RustFS (its credentials) and by Weaviate (its S3
  client). **Change the password.**

[values-backup-s3.yaml](workload/values-backup-s3.yaml) enables `backup-s3` and points it at
`weaviate-backup-keeper:9000`, a short name, so that it still works after a restore into another
namespace. The bucket must exist before Weaviate starts: Weaviate checks at start that it can write
to it.

Test data, with [wv.py](../workload/wv.py) in a pod (standard Python, no package to install):

```bash
kubectl create configmap wv-tool -n $NS --from-file=../workload/wv.py
kubectl apply -n $NS -f ../workload/tools.yaml
kubectl wait pod/wv-tools -n $NS --for=condition=Ready
kubectl exec -n $NS wv-tools -- python3 /tool/wv.py http://weaviate seed        # BackupTest: 3 objects
kubectl exec -n $NS wv-tools -- python3 /tool/wv.py http://weaviate check-seed  # ['alpha', 'beta', 'gamma']
# Optional, to back up while a client writes:
kubectl apply -n $NS -f ../workload/writer.yaml
```

`BackupTest` has a replication factor of 3 (one copy on each node). The writer inserts objects
`Stress` with `seq` 1, 2, 3 … in batches of 50, and prints `ACK <n>` once Weaviate acknowledged every
`seq` up to `n`. `check-stress <ACK>` then checks a copy: `seq` 1..N present with no gap, N ≥ the
`ACK` read before the backup, and a vector search (`nearVector`) finds 50 random objects and the 200
newest by their own vector. The vector search matters: an object can be restored without its
vector in the index, and a count would not see it.

## Step 3 — Manual validation (no Kasten)

The scripts were run from a pod in `kasten-io` with the Kasten service account (`executor-svc`),
the same context as the blueprint's KubeTask:

1. With the writer running: [backup.sh](scripts/backup.sh) five times, with
   `blueprint-ai/weaviate-full-every=4`. Result: full, incremental ×3 (each one based on the
   previous), then a full backup, which deleted the 4 older backups from the keeper (65 objects).
2. One more backup (incremental), then a CSI snapshot of the keeper PVC.
3. Writer stopped. Both collections dropped.
4. Keeper PVC deleted and created again from the snapshot. [restore.sh](scripts/restore.sh) run with
   the id of step 2.

| Check | Result |
|---|---|
| Restore of an incremental backup from the snapshot | `SUCCESS` in 5 s |
| `BackupTest` | 3 objects |
| `Stress` | `seq` 1..50,100, no gap; 49,700 acknowledged before the backup started |
| Vector search | 0 missed out of 52 |

## Step 4 — The blueprint

```bash
kubectl create configmap weaviate-rustfs-keeper-scripts -n kasten-io --from-file=scripts/ \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f blueprint.yaml -f blueprintbinding.yaml
```

The scripts are in [scripts/](scripts/) and reach the KubeTask pods through the ConfigMap. The image
provides the tools only (`kubectl`, `jq`, `curl`, `kando`): `kasten-tools`, the shared image of this
repository ([Dockerfile](../../images/kasten-tools/Dockerfile)), built for Kasten `9.0.11`. `curl`
signs the S3 requests to the keeper itself (`--aws-sigv4`), so no S3 client is needed. The first line
of each run is a fingerprint of the scripts (`weaviate-rustfs-keeper scripts <hash>`).

The blueprint reads the bucket and the credentials from the Weaviate StatefulSet
(`BACKUP_S3_BUCKET`, the Secret behind `AWS_ACCESS_KEY_ID`), so it uses exactly what Weaviate uses.

### Blueprint actions

| Action | Phase | What it does |
|---|---|---|
| `backupPrehook` | `backupWeaviate` ([backup.sh](scripts/backup.sh)) | Full or incremental Weaviate backup to the keeper (see [Backup chain](#backup-chain-on-the-keeper)); waits for `SUCCESS` (fails on `FAILED` or `CANCELED`); after a full backup, deletes the older backups from the keeper; then `sync` in every running pod that mounts a PVC labelled `blueprint-ai/weaviate-keeper-data=true` (warns if there is none). Stores the backup id in the artifact `weaviateBackup` |
| `restorePosthook` | `restoreWeaviate` ([restore.sh](scripts/restore.sh)) | Waits for the keeper and for every Weaviate node `HEALTHY`; drops each collection of the backup that exists; restores the backup recorded in `weaviateBackup`; waits for `SUCCESS`; prints the object count of each collection |

There is no `backupPosthook`: Weaviate is never stopped. There is no `delete` action: see
[Backup chain](#backup-chain-on-the-keeper).

### The policy

[policy.yaml](policy.yaml): on demand, backup then export. It **excludes the Weaviate data PVCs**
(label `app.kubernetes.io/name: weaviate`, which the chart puts on its `volumeClaimTemplate`); the
StatefulSet itself stays in the restore point. Replace the Location profile name with yours.

> ⚠️ Do **not** add the label `blueprint-ai/weaviate-keeper-data` or `app.kubernetes.io/name: weaviate`
> to anything else. The first one tells the blueprint which PVC to flush; the second one excludes
> a PVC from the backup.

## Step 5 — End-to-end test through Kasten

```bash
kubectl apply -f policy.yaml
kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata: {generateName: run-weaviate-keeper-, namespace: kasten-io}
spec:
  subject: {kind: Policy, name: weaviate-rustfs-keeper-backup, namespace: kasten-io}
EOF
```

Tested on Kasten `9.0.11`:

| Test | Result |
|---|---|
| Backup + export, writer running | `Complete` in 179 s. Incremental backup (third of its chain) `SUCCESS` in 5 s, keeper synced. The restore point holds one PVC: the keeper's |
| In-place restore after dropping both collections, writer stopped | `Complete` in 124 s. `BackupTest` 3, `Stress` `seq` 1..69,950 with no gap (60,500 acknowledged before the backup), vector search 0 missed out of 251. Kasten re-applied the StatefulSet: **the Weaviate pods restarted** during the restore |
| Backup after that restore | `Complete`, `backupPrehook` ran (incremental backup on the restored chain) |
| `kubectl delete namespace`, then restore from the **exported** restore point | `Complete` in 69 s. Weaviate started on 3 new empty PVCs; `restorePosthook` restored the backup: `BackupTest` 3, `Stress` 69,950 with no gap, vector search 0 missed out of 251 |

Restore from the Kasten UI, or with a `RestoreAction` as in
[AGENTS.md](../../AGENTS.md#triggering-restoreaction). After a namespace loss, use the exported
restore point.

> ⚠️ **Stop the clients that write to Weaviate before you restore.** `restorePosthook` drops the
> collections of the backup, then restores them. A client that writes in between creates a
> collection again, and the restore fails. Kasten restores every pod of the namespace, clients
> included: leave the clients out of the restore (`filters.excludeResources` on the
> `RestoreAction`, or deselect them in the UI) and start them after the restore.

Tested on Kasten `9.0.11`, with the writer running during the restore:

| Test | Result |
|---|---|
| In-place restore, writer running | **`Failed`** after 168 s. Weaviate error: the collection `Stress` `already exists`. The writer had created it again between the drop and the restore. **State left behind:** `Bench` and `BackupTest` were there again (we did not check which attempt of the hook restored them), `Stress` held only the 8,450 objects the writer wrote after the drop: its 69,950 restored objects were lost |
| Same restore again, writer deleted first | `Complete` in 91 s. `Stress` 69,950 with no gap, `Bench` 101,000, `BackupTest` 3 |

So a failed restore is not harmless: the drop already happened. Stop the clients, then restore
again.

### Restore into another namespace

The Helm chart writes the namespace into the StatefulSet:
`CLUSTER_JOIN=weaviate-headless.<namespace>.svc.cluster.local.`. A restore into another namespace
keeps the old value, and the new Weaviate nodes try to join the **original** cluster through its
headless service. We tested it with the [stop-start](../stop-start/README.md#restore-into-another-namespace)
blueprint (same chart, same StatefulSet): the copy never became ready, and the original logged
`memberlist: Conflicting address for weaviate-1` for its three node names. Use the transform
described there. **Not tested with this blueprint.** The backup module uses the short name
`weaviate-backup-keeper:9000`, which resolves to the keeper of the new namespace.

## Step 6 — Export deduplication

Dataset: 100,000 objects `Bench` with random 128-dimension vectors and a random text, loaded with
`wv.py load` (4 loaders in parallel), plus the 69,953 objects of the earlier tests. Vector data:
about 49 MiB. No writer during these backups. Repository = sum of `migration/repo/<namespace-uid>/`
and `migration/weaviate-rustfs-keeper-backup/kopia/` in the export bucket. `transferredBytes` was
not in the status of the export actions on Kasten `9.0.11`.

| Backup | Change since the previous backup | Keeper used | Repository | Growth |
|---|---|---|---|---|
| 1 full | (first backup in the namespace) | 116 MiB | 114.6 MiB | — |
| 2 incremental | +1,000 objects (1%) | 144 MiB | 142.3 MiB | 27.8 MiB (24% of the full) |
| 3 incremental | 1,010 objects updated at random ids (1%) | 207 MiB | 204.4 MiB | 62.1 MiB (54%) |
| 4 incremental | none, right after backup 3 | 241 MiB | 237.8 MiB | 33.4 MiB (29%) |
| 5 incremental | none, right after backup 4 | 253 MiB | 249.5 MiB | 11.7 MiB (10%) |
| 6 incremental | none, after 10 minutes with no write | 257 MiB | 253.3 MiB | 3.8 MiB (3%) |

What the numbers mean:

- **An incremental backup copies every file that changed, and Weaviate keeps changing files after
  a write.** It merges its storage segments in the background (compaction), and writes snapshots of
  its vector index (in our test, a 4 MiB file on one node 4 minutes after the last write). A merged
  segment is a new file, so the backup copies it again in full, although its content was mostly in
  the base. That is why 1% of updates cost 54%, and why backups with no change still cost 29%,
  then 10%, then 3% as the background work finishes.
- **The export does not recover it.** The backup files are compressed, so a segment copied again is
  new data for Kopia too: the export grows almost as much as the keeper.
- **The keeper grows with the chain**, then shrinks at the next full backup. With 1% of changes a
  day and `FULL_EVERY=7`, expect the keeper to hold about 2 to 4 times the full backup before it is
  pruned. Size the keeper PVC for that (20Gi in [keeper.yaml](workload/keeper.yaml)).
- Compare with [stop-start](../stop-start/README.md#step-6--export-deduplication), which snapshots
  the database volumes themselves.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `backupPrehook` fails with `annotation blueprint-ai/weaviate-statefulset missing` | Add the annotation to the keeper Deployment, with the name of the Weaviate StatefulSet |
| `backupPrehook` fails with `has no BACKUP_S3_BUCKET` | Weaviate was installed without [values-backup-s3.yaml](workload/values-backup-s3.yaml) |
| Weaviate does not start after an install | The bucket does not exist yet: run the bucket Job of [keeper.yaml](workload/keeper.yaml) first |
| `restorePosthook` fails, restore `FAILED`, `already exists` | A client created a collection between the drop and the restore. The other collections may be restored, and the one in conflict holds only the client's new writes. Stop the clients, restore again |
| `restorePosthook` fails with `not found as SUCCESS on the keeper` | The keeper volume of this restore point does not hold the backup. Check that the policy did not exclude the keeper PVC |
| `WARNING: no PVC labelled blueprint-ai/weaviate-keeper-data=true` | The keeper PVC lost its label: the backup holds the keeper volume, but it was not flushed |

Logs: `kubectl logs -n kasten-io -l run=kanister-svc --tail=300 | grep -o '"Pod_Out":"[^"]*"'`.

The scripts can call Weaviate with an API key (`WEAVIATE_API_KEY`), but the blueprint does not set
it, and only anonymous access was tested. If your Weaviate requires a key, the backup and restore
calls will fail with `401`: add the key to the KubeTask environment and test it.

## Clean up

```bash
kubectl delete ns weaviate-keeper-test
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=weaviate-keeper-test --wait=false
kubectl delete -f policy.yaml
kubectl delete -f blueprintbinding.yaml -f blueprint.yaml
kubectl delete configmap weaviate-rustfs-keeper-scripts -n kasten-io
```

## Initial prompt

> can you make a blueprint for Weaviate
>
> (then, after the stop-start pattern was chosen) yes build the 2 blueprint
