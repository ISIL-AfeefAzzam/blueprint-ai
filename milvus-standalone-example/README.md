# Milvus standalone — Kasten blueprint (stop, snapshot, start)

Back up a **single-pod Milvus 2.4 standalone** `StatefulSet` that keeps all its state on one PVC:
embedded etcd, `local` storage and rocksmq, all under `/var/lib/milvus`. There is no MinIO, no
external etcd, no Pulsar or Kafka.

The blueprint stops Milvus just before Kasten snapshots the PVC, and starts it again as soon as
the snapshot is taken. Kasten is the data mover: the blueprint moves no data.

The concept deck: [milvus-standalone.pptx](milvus-standalone.pptx).

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.36.5` (AKS, 2 × `Standard_D4s_v5`) |
| Kasten | `9.0.11` (`helm ls -n kasten-io`) |
| Milvus | `2.4.15` standalone (`milvusdb/milvus:v2.4.15`), `ETCD_USE_EMBED=true`, `COMMON_STORAGETYPE=local`, `MQ_TYPE=rocksmq` |
| Storage | Azure Disk CSI, class `managed-csi-premium`, VolumeSnapshotClass `csi-azuredisk-vsc` (incremental) |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../images/kasten-tools/Dockerfile)) |
| Export target | Azure Blob Storage (Location profile, `objectStoreType: AZ`) |

No operator: Milvus is a plain `StatefulSet`. The Step 3 tests do not use Kasten; some of them ran
while Kasten `9.0.12` was installed on the cluster, before it was replaced by `9.0.11` for Steps 4–6.

## Pattern

**Pattern 2 — Quiesce** ([kasten-kanister.md](../kasten-kanister.md#2-quiesce)), done by
stopping the process. A lighter variant that keeps Milvus running (`sync`, then snapshot) was
tested first and **rejected**: see [Why not just `sync`](#why-not-just-sync).

How this Milvus deployment stores data, as far as it matters for a snapshot:

| | |
|---|---|
| Files | `etcd/` (metadata), `rdb_data/` and `rdb_data_meta_kv/` (rocksmq, the message log), `data/insert_log/`, `data/delta_log/`, `data/stats_log/` (segment files, called binlogs) |
| When an insert is acknowledged | Once it is written to rocksmq. It is not yet in a segment file |
| When a segment file is written | When Milvus seals a segment (size or age limit), or on a `flush` call |
| Who calls `fsync` | etcd does. The segment files and rocksmq did not reach the disk before the snapshot in our tests (see Step 3) |
| Backup tool | `milvus-backup` (Zilliz). Built for Milvus on object storage; with `local` storage it would have to run where the Milvus volume is mounted. **Not tested** with `local` storage. See [Downtime or complexity](#downtime-or-complexity-why-the-blueprint-stops-milvus) |
| Command to pause writes | None. `flush` exists only in the gRPC API; REST v2 on 2.4 has no `flush` |

| | Result |
|---|---|
| Consistency | Clean: no process has the files open when the snapshot is taken |
| Downtime | **About 80 s per backup** in our tests: 31–32 s to stop, a few seconds for the snapshot, 45–50 s to start. The start grows with the data: see [below](#what-the-downtime-is-made-of) |
| Restore | Kasten restores the PVC; Milvus starts on it. `restorePosthook` waits until every collection is loaded again |
| Granularity | The whole Milvus instance: all databases and collections together |

Patterns ruled out:

| Pattern | Why not |
|---|---|
| 1 — Fence a replica | Standalone Milvus has no replica |
| 2b — `sync` in the pod, no stop | Tested: a copy that reports its collection as loaded, with rows missing. See below |
| 3–6 — `milvus-backup` to a PVC or to a RustFS keeper | Possible in principle, with no downtime, but much more to build and a much harder restore, and not tested with `local` storage. Rejected on purpose: see [Downtime or complexity](#downtime-or-complexity-why-the-blueprint-stops-milvus) |
| 7 — dump on the Milvus PVC | Same tool, same trade-off, and the dump would share the database volume |
| 11 / 12 — managed database, vendor data mover | Not a managed database, no operator |

> **Downtime.** Clients get connection errors for about 80 seconds at each backup. In our tests a
> writer that retried each failed request lost nothing: every insert acknowledged before the stop
> was in the restored copy. A client that does not retry loses what it sends during the stop.

### What the backup protects

| Protected | Not protected |
|---|---|
| Everything under `/var/lib/milvus`: etcd metadata, the rocksmq log, segment files, indexes, all databases and collections | Inserts sent while Milvus is stopped, if the client does not retry |
| The StatefulSet, Service, ConfigMap and the other objects of the namespace | A Milvus that uses MinIO, S3 or Azure Blob for its storage: this blueprint does not cover it |

---

## Downtime or complexity: why the blueprint stops Milvus

The blueprint makes Milvus unavailable for about 80 seconds at **every** backup. A backup runs
every day; a restore happens rarely. A daily cost like this one is only worth paying if it buys a
large reduction in complexity. It does here.

### The alternative: `milvus-backup` to a RustFS keeper

The only way to back up this Milvus without stopping it is `milvus-backup`, the backup tool from
Zilliz. It calls `flush`, records the list of segments, and copies the segment files to a backup
location while Milvus keeps serving. It reads from one storage (where Milvus keeps its segments) and
writes to another (the backup), which can be an S3 endpoint. The design would be pattern 5: a
RustFS keeper in the namespace, on its own PVC, that Kasten snapshots.

With `local` storage, the segments are files on the Milvus PVC, not objects in a bucket. So
`milvus-backup` would have to run where that volume is mounted: inside the Milvus pod, or in a Job
on the same node that mounts the same PVC (a `ReadWriteOnce` volume can be mounted by several pods
on one node). **We did not test any of this.**

| | Stop, snapshot, start (this blueprint) | `milvus-backup` to a RustFS keeper |
|---|---|---|
| Downtime per backup | About 80 s, growing with the data | None |
| Kubernetes objects to deploy | Blueprint, binding, ConfigMap of scripts | The same, plus a RustFS Deployment, its PVC and its credentials, and a custom image with the `milvus-backup` binary (a Dockerfile to maintain) |
| Change to the Milvus StatefulSet | A label | A label, plus a sidecar, or a Job that must run on the Milvus node and mount the Milvus PVC |
| Backup logic | Scale to 0, scale back | Run `milvus-backup create`, check its result, delete old backups on RustFS, flush the RustFS volume |
| Restore | Kasten restores the PVC, Milvus starts on it | Kasten restores the RustFS PVC, then a script runs `milvus-backup restore`: collections re-created through bulk import, indexes rebuilt |
| What a restore gives back | The exact volume: every database, collection, index, setting | What `milvus-backup` saves. Users, roles and settings outside collections: not checked |
| Open questions | None in our tests | `local` as a source at all; consistency while Milvus compacts and builds indexes; RustFS compatibility; the restore |

The rare event is the restore, and that is where simplicity matters most. A restore happens under
pressure, often months after anyone last ran one. Here it is a plain Kasten PVC restore, the
operation Kasten is best tested at, with no script that could fail between the restored volume
and a running Milvus. The `milvus-backup` design moves the risk in the wrong direction: no cost
at the daily backup, more steps at the restore.

**Reconsider `milvus-backup` if** the downtime measured on your data (below) is no longer
acceptable, or if you need several backups a day, which multiplies the downtime.

### What the downtime is made of

| Part | Measured | Grows with the data? |
|---|---|---|
| Stop | 31–32 s | **No.** Milvus does not finish its own shutdown within the 30 s `terminationGracePeriodSeconds` of the pod, and the kubelet kills it. 30 s is a fixed limit. Killing it is safe for the snapshot: see Step 3 |
| CSI snapshot | A few seconds | Probably little: Azure incremental snapshots copy only changed blocks. Measured only up to about 470 MiB of used volume |
| Start | 45–50 s | **Yes.** Milvus replays its message log for the rows not yet written to segments, then loads every loaded collection (segments and indexes) into memory. Both grow with the data |

The downtime seen by clients can be **longer than what the blueprint waits for.** `backupPosthook`
waits until the pod is ready, which means `/healthz` answers. Milvus answers `/healthz` before it
has finished loading its collections; until then, queries fail with `may be in recovery`. With our
small datasets (up to 101,000 vectors of 128 dimensions) the difference was small; with three times
the data, expect the load to take longer, roughly in proportion to what Milvus reads from the disk.
We did not measure it.

Measure it on your own deployment, at a quiet time, without a backup:

```bash
NS=<namespace>; T0=$(date +%s)
kubectl scale sts milvus -n $NS --replicas=0
kubectl wait --for=delete pod/milvus-0 -n $NS --timeout=300s
kubectl scale sts milvus -n $NS --replicas=1
kubectl rollout status sts/milvus -n $NS
echo "healthy after $(( $(date +%s) - T0 )) s"
until kubectl exec -n $NS milvus-0 -- curl -s -X POST -H 'Content-Type: application/json' \
  http://127.0.0.1:19530/v2/vectordb/collections/get_load_state \
  -d '{"collectionName":"<your largest collection>"}' | grep -q LoadStateLoaded; do sleep 5; done
echo "collection loaded after $(( $(date +%s) - T0 )) s"
```

The second number is the downtime your clients see. Repeat the measurement as the data grows, and
schedule the backup policy when traffic is lowest.

---

## Step 2 — Deploy Milvus and create test data

[workload/milvus.yaml](workload/milvus.yaml) is the reference deployment, with two changes: the
namespace (`milvus-test`) and the storage class. The Ingress of the reference deployment is left
out: it is not needed for a backup. [workload/seed-job.yaml](workload/seed-job.yaml) is the seed
Job of the reference deployment: it creates the collection `backup_test` with 3 vectors, and does
nothing if the collection already exists.

```bash
kubectl apply -f workload/milvus.yaml
kubectl rollout status sts/milvus -n milvus-test --timeout=600s
kubectl apply -f workload/seed-job.yaml
kubectl wait --for=condition=complete job/milvus-seed -n milvus-test --timeout=300s

# Check: expected {"count(*)":3}
kubectl exec -n milvus-test milvus-0 -- curl -s -X POST -H 'Content-Type: application/json' \
  http://127.0.0.1:19530/v2/vectordb/entities/query \
  -d '{"collectionName":"backup_test","filter":"","outputFields":["count(*)"]}'
```

> **Storage class**: `managed-csi-premium` is the Azure Disk CSI storage class used in our test
> environment. Replace it with a storage class that supports CSI snapshots on your cluster
> (for example, `ebs-sc` on EKS, `standard-rwo` on GKE, your custom class on bare-metal, and so on).
> The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not support CSI snapshots.

On a new AKS cluster we found no `VolumeSnapshotClass`. We created one:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: csi-azuredisk-vsc
  annotations:
    k10.kasten.io/is-snapshot-class: "true"
driver: disk.csi.azure.com
deletionPolicy: Delete
parameters:
  incremental: "true"
```

For the Step 3 and Step 5 tests, [workload/writer.yaml](workload/writer.yaml) inserts batches of
50 vectors with consecutive ids (1, 2, 3, …) into the collection `stress`, and prints `ACK <id>`
for the highest id Milvus acknowledged.

---

## Step 3 — Manual validation (no blueprint)

### The test

Each round ([workload/snapshot-round.sh](workload/snapshot-round.sh) `none|sync|stop <n>`), with
the writer running:

1. Read the last `ACK` of the writer.
2. Preparation: nothing (`none`), `sync` in the Milvus pod (`sync`), or scale the StatefulSet to 0
   and wait until the pod is deleted (`stop`).
3. CSI snapshot of `data-milvus-0`; wait until it is ready.
4. Stop the original Milvus (see the warning below).
5. Clone the snapshot into a new PVC and start a second Milvus on it.
6. Check the copy: it starts; `backup_test` has its 3 vectors; `stress` holds ids 1..N with no gap
   and no duplicate; N is at least the `ACK` read in step 1; the log has no `[ERROR]`, `[FATAL]` or
   `panic:` line. Counts are read until two reads 20 s apart agree, because the count is not final
   while Milvus is still loading.

> ⚠️ **A copy started next to the original uses the original.** Milvus records the address (pod
> IP and ports) of each of its components in etcd. A copy started from the snapshot reads those
> addresses, and while the original pod is still running at that IP, the copy sends its queries
> to it. In our first round the copy answered with the **original's** data: about 85,000 rows,
> where its own volume held 37,350. When we stopped the original, the copy answered with its own
> data. So the test stops the original before it starts the copy. A Kasten restore into
> **another namespace while the original runs** can do the same; we did not test it. Stop the
> original first, or make sure the copy cannot reach the original pods (NetworkPolicy).

### Results: no preparation

| Round | Starts | Data |
|---|---|---|
| 2, 8 | yes | ids contiguous. Round 2: **2,900 acknowledged rows missing** (37,350 of 40,250). Round 8: none missing |
| 5, 9 | yes | **collection `stress` never loads**: `loadState` stays `LoadStateLoading` (more than 20 minutes), every query fails with `may be in recovery` |

The log of round 9 shows why:

```
read binlog failed: out range of binlog data
```

Six segment files under `data/insert_log/…` were **0 bytes** in the snapshot. When Milvus seals a
segment, it writes the segment files, and records the segment in etcd. etcd calls `fsync`, so the
record was on the disk; the content of the files was still only in the page cache, which a CSI
snapshot does not capture. The rows missing in round 2 are the same problem in rocksmq: inserts
that Milvus had acknowledged, but that were not on the disk yet.

### Why not just `sync`

With `sync` in the pod just before the snapshot, Milvus keeps running. Four rounds (3, 4, 6, 7)
with the default settings passed. That does not prove much: with the default settings and our
writer, Milvus sealed a segment only every few minutes, and a seal must fall in the few seconds
between the `sync` and the snapshot to cause a problem.

To make that more likely, the server then ran with `dataCoord.segment.maxSize: 1` and
`maxLife: 30` in `/milvus/configs/user.yaml`, so it sealed a segment about every second. (The
environment variable `DATACOORD_SEGMENT_MAXSIZE` had no effect.)

| Variant, frequent seals | Rounds | Result |
|---|---|---|
| `sync`, no stop | 1 of 1 (round 20) | **Broken**: 5 segment files of 0 bytes, 308 `[ERROR]` lines. The collection reports `LoadStateLoaded`, but **250 rows are missing** (`id <= 249650` returns 249,400) |
| Stop, snapshot, start | 4 of 4 (rounds 30–33) | Starts, ids contiguous, every acknowledged row present, no error in the log |

The `sync` failure is the worst kind: Milvus says the collection is loaded, and only a count shows
that rows are missing. With the default settings it is less likely, but one backup in some number
would be silently incomplete, and nothing would say so until someone counts.

**Stop time.** Milvus took 31–32 s to stop in every round. That is the default
`terminationGracePeriodSeconds` (30 s) of the pod: Milvus does not finish its own shutdown within
30 s, and the kubelet kills it. This is safe for the snapshot: the process is gone, then the
volume is unmounted, and the kernel writes the page cache to the disk at unmount. The 4 rounds and
the Kasten tests below found every acknowledged row in the copy.

---

## Step 4 — The blueprint

```bash
kubectl create configmap milvus-standalone-scripts -n kasten-io --from-file=scripts/ \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f blueprint.yaml -f blueprintbinding.yaml
kubectl label sts <milvus-statefulset> -n <namespace> blueprint-ai/milvus-standalone=true
```

The [BlueprintBinding](blueprintbinding.yaml) matches StatefulSets with the label
`blueprint-ai/milvus-standalone=true`. The label is an explicit opt-in: this blueprint stops what it
is bound to, so it must never match a StatefulSet by accident.

The scripts are in [scripts/](scripts/) and reach the pods through the ConfigMap. The image
provides the tools only (`kubectl`, `jq`): `kasten-tools`, the shared image of this repository
([Dockerfile](../images/kasten-tools/Dockerfile)), built for Kasten `9.0.11`.

### Blueprint actions

| Action | Phase | What it does |
|---|---|---|
| `backupPrehook` | `stopMilvus` ([stop.sh](scripts/stop.sh)) | Refuses a StatefulSet with more than 1 replica. Saves the replica count in the annotation `blueprint-ai/milvus-replicas`, creates the watchdog Job, scales the StatefulSet to 0 and waits until its pod is deleted. Fails if a pod is still there after 300 s |
| `backupPosthook` | `startMilvus` ([start.sh](scripts/start.sh)) | Scales the StatefulSet back to the saved count, waits until it is ready, removes the annotation, deletes the watchdog Job |
| `restorePosthook` | `startMilvus` ([start.sh](scripts/start.sh)) | Same script. If the restored StatefulSet has the annotation, scales it to the saved count; then waits until Milvus is ready |
| `restorePosthook` | `checkMilvusRestored` ([check-restore.sh](scripts/check-restore.sh)) | For each collection of the database `default`: waits until it is loaded, prints its row count. **Fails if a collection is still loading after 600 s**, which is what a copy with unreadable segment files does |

`check-restore.sh` checks the database `default` only: REST v2 on Milvus 2.4 has no call that
lists databases.

### The watchdog: a cancelled backup must not leave Milvus down

Kasten does not run `backupPosthook` when a backup is cancelled. `stop.sh` creates a Job in
`kasten-io` before it stops Milvus. After 600 s, if the StatefulSet is still at 0 replicas with the
annotation, the Job starts Milvus again. `start.sh` deletes the Job when it runs normally. Set the
annotation `blueprint-ai/milvus-watchdog-seconds` on the StatefulSet to change the delay, if your
snapshots take longer than 10 minutes.

Tested on Kasten `9.0.11` with a delay of 60 s: the backup was cancelled 0 s after Milvus was
scaled to 0. The backup became `Cancelled`, `backupPosthook` did not run, and the watchdog started
Milvus at the end of its delay and removed the annotation. Data intact.

### A Milvus managed by Flux or Argo CD

`stop.sh` scales the StatefulSet with the scale subresource. A GitOps tool that applies a manifest
with `replicas: 1` during the stop can start Milvus again before the snapshot is taken, and that
snapshot then has the same risk as a snapshot without the blueprint. **Not tested** (no GitOps tool
on the test cluster). To avoid it, remove `replicas:` from the StatefulSet in Git (1 is the
default), so that the tool does not manage the field, or do not schedule backups at the time the
tool reconciles.

---

## Step 5 — End-to-end test through Kasten

[policy.yaml](policy.yaml): on demand, snapshot then export to the Location profile
`azure-backups` (replace with yours). Run it:

```bash
kubectl apply -f policy.yaml
kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata: {generateName: run-milvus-, namespace: kasten-io}
spec:
  subject: {kind: Policy, name: milvus-test-backup, namespace: kasten-io}
EOF
```

To delete the test data before the in-place restore:

```bash
kubectl exec -n milvus-test milvus-0 -- curl -s -X POST -H 'Content-Type: application/json' \
  http://127.0.0.1:19530/v2/vectordb/collections/drop -d '{"collectionName":"backup_test"}'
```

Then restore from the restore point (UI, or a `RestoreAction` as in [AGENTS.md](../AGENTS.md#triggering-restoreaction)).

Tested on Kasten `9.0.11`, with the writer running during each backup:

| Test | Result |
|---|---|
| Backup + export | `Complete` in 104 s. Prehook stopped Milvus in 32 s; posthook started it. Writer outage 79 s. Annotation and watchdog removed |
| Restore in place after dropping `backup_test` | `Complete` in 145 s. `backup_test`: 3 rows. `stress`: ids 1..303,550 = every id acknowledged before the stop, nothing after, no gap, no duplicate |
| Backup after that restore | `Complete`. Both hooks ran (writer outage 79 s) |
| Restore after `kubectl delete namespace`, from the **exported** restore point | `Complete` in 168 s. `backup_test`: 3 rows, vector search works. `stress`: ids 1..16,450 = the last id acknowledged before the stop |
| Cancelled backup | Watchdog started Milvus again (see above) |

Two things we saw during these tests:

- **Kasten restores every pod of the namespace, clients too.** Our writer pod came back with the
  restore and started inserting. Plan for the clients that live in the same namespace as Milvus.
  For the namespace-loss test we left it out of the restore
  (`filters.excludeResources` on the `RestoreAction`).
- **`count(*)` is too high just after a restore.** After the in-place restore, a count read as
  soon as the collection was loaded returned 357,250; the collection held 303,550 rows. A minute
  later the count was right. `check-restore.sh` reports the count once two reads 30 s apart agree.

---

## Step 6 — Export deduplication

Kasten exports the snapshot of the PVC to object storage with Kopia, which stores each piece of
content once. The question is how much a new backup adds when little has changed.

### Dataset

[workload/bulk-load.py](workload/bulk-load.py) writes rows with random 128-dimension vectors into a
collection `bench`, through the REST API, from a `python:3.12-slim` pod:

```bash
kubectl create configmap bulk-load -n milvus-test --from-file=workload/bulk-load.py
# then, in a pod that mounts it:
python3 bulk-load.py http://milvus.milvus-test.svc:19530 load 1 100000        # 100,000 rows
python3 bulk-load.py http://milvus.milvus-test.svc:19530 load 100001 1000     # +1%
python3 bulk-load.py http://milvus.milvus-test.svc:19530 update 101000 1010   # 1% upserted, random ids
```

Vector data: 101,000 × 128 × 4 bytes = 49 MiB. Used on the volume after the load: about 470 MiB
(`etcd/` 124, `rdb_data*` 220, `data/` 124). No writer was running during these backups.

### Measurement

Repository growth: sum of `migration/repo/<namespace-uid>/` and
`migration/milvus-test-backup/kopia/` in the Azure Blob container. `transferredBytes` was not in
the status of the export action on Kasten `9.0.11`.

| Backup | Change since the previous backup | Repository size | Growth |
|---|---|---|---|
| Before | (new namespace, no export yet) | 0.07 MiB | — |
| 1 | +100,000 rows | 167.15 MiB | 167.1 MiB |
| 2 | **none** | 217.42 MiB | **50.3 MiB** |
| 3 | +1,000 rows (1%) | 271.85 MiB | 54.4 MiB |
| 4 | 1,010 rows upserted at random ids (1%) | 277.35 MiB | 5.5 MiB |

### What the numbers mean

- **Most of the cost is not your data.** A backup with no change exported 50 MiB. To find out
  why, we compared checksums of every file on the volume before and after one stop and start, with
  no client writes: the etcd files had changed by **62 MiB**, rocksmq by about 2 MiB, the segment
  files not at all. The etcd WAL (`etcd/member/wal/`, files of 64 MB) receives writes from Milvus
  all the time (timestamps, session renewals), with or without clients. Expect each backup to
  export up to about 50 MiB for that, whatever the size of your collections.
- **Rewritten segments deduplicate well.** The upsert of 1% made Milvus write new segment files
  (`data/` grew from 128 to 182 MiB, compaction then removed the old ones), yet the export grew by
  only 5.5 MiB: the rows Milvus copied into new files have the same content, and Kopia stores it
  once.
- **The first export is smaller than the used volume** (167 MiB of about 470 MiB). Part of it is
  likely the preallocated etcd WAL files, which are mostly zeros; we did not analyse it further.
- The **local** snapshot is an Azure incremental disk snapshot, which stores only changed blocks.

---

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Milvus stays at 0 replicas after a backup | The backup was cancelled or failed after the stop. The watchdog starts it after 600 s. To start it now: `kubectl scale sts <name> -n <ns> --replicas=1` and `kubectl annotate sts <name> -n <ns> blueprint-ai/milvus-replicas-` |
| `restorePosthook` fails with `a collection is still loading after 600 s` | Look for `read binlog failed` in the Milvus log: a segment file in the restore point is empty. This should not happen with this blueprint; it is what a snapshot of a running Milvus produces. Restore an older restore point |
| `backupPrehook` fails with `has N replicas` | This blueprint is for a single-pod standalone Milvus. A Milvus cluster (several pods, MinIO, external etcd) needs a different design |
| A copy of Milvus returns the data of another Milvus | See the warning in Step 3: a copy started while the original runs uses the original's components |

Logs:

```bash
kubectl logs -n kasten-io -l run=kanister-svc --tail=200 | grep -o '"Pod_Out":"[^"]*"'
kubectl logs -n kasten-io job/<milvus-watchdog-...>
```

---

## Clean up

```bash
kubectl delete ns milvus-test
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=milvus-test --wait=false
kubectl delete -f policy.yaml
# Only if no other Milvus uses it:
kubectl delete -f blueprintbinding.yaml -f blueprint.yaml
kubectl delete configmap milvus-standalone-scripts -n kasten-io
```

---

## Initial prompt

> I want to create a blueprint for the milvus database, however take in account that milvus is
> deployed following this approach in the yaml files that I attach to this prompt.
> (Attached: a single-pod standalone StatefulSet with embedded etcd, local storage and rocksmq,
> a Service, an Ingress and a seed Job.)
