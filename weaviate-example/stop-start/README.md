# Weaviate — stop, snapshot, start (pattern 2)

Back up a **Weaviate cluster** (Helm chart, one or several nodes) by stopping every node just before
Kasten snapshots their PVCs, and starting them again as soon as the snapshots are taken. Kasten is
the data mover: the blueprint moves no data. **Weaviate is down at every backup.**

The other blueprint of this folder, [rustfs-keeper](../rustfs-keeper/), backs up with no downtime.
The [index](../README.md) compares the two.

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.36.5` (EKS, 4 × `m5.xlarge`) |
| Kasten | `9.0.11` (`helm ls -n kasten-io`) |
| Weaviate | `1.41.0`, Helm chart `weaviate/weaviate` `17.9.0`, 3 nodes |
| Storage | AWS EBS CSI `v1.68.1`, class `ebs-sc` (gp3), VolumeSnapshotClass `ebs-vsc` |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../../images/kasten-tools/Dockerfile)) |
| Export target | S3 (an in-cluster RustFS in our tests) |

No operator: Weaviate is a plain `StatefulSet` from the Helm chart.

## Pattern

**Pattern 2 — Quiesce** ([kasten-kanister.md](../../kasten-kanister.md#2-quiesce)), done by stopping
the process.

How Weaviate stores data, as far as it matters for a snapshot:

| | |
|---|---|
| Files | One PVC per node, mounted at `/var/lib/weaviate`: objects and inverted index (LSM stores), vector index (HNSW: commit logs and snapshots), the Raft state of the schema |
| When a write is acknowledged | Once it is in the write-ahead log (WAL) of the memtable. The WAL is written to the kernel, **not fsynced**; the fsync comes later, when the memtable is flushed (up to 60 s by default). The HNSW commit log is fsynced only when it rotates. See Weaviate issue [#13563](https://github.com/weaviate/weaviate/issues/13563) |
| Background work | Compaction of LSM segments, condensing of HNSW commit logs, HNSW snapshots, cleanup of deleted objects |
| Node identity | The pod name (`weaviate-0` …). Shards are assigned to node names; the Raft state stores them |

### No online quiesce primitive exists

We looked for a command that makes the files on disk complete and stable while Weaviate runs, on
every node at the same moment. None is public (Weaviate `1.41.0`: documentation, issues and the open-source code
checked on 2026-12-01; the candidates below were not tested on a cluster, except `sync` and the native backup):

| Candidate | What it does | Why it is not enough |
|---|---|---|
| Shard status `READONLY` (`PUT /v1/schema/<collection>/shards/<shard>`) | Rejects writes to that shard; skips LSM compaction | Does **not** flush the memtables: un-flushed data stays in the WAL and the page cache. The vector index keeps condensing its commit logs. Per shard, so you must set every shard of every collection, and set it back |
| `OPERATIONAL_MODE=ReadOnly` | Rejects writes at the API | No flush, no pause of the background work. Needs a restart, or the runtime overrides file |
| Maintenance mode (`MAINTENANCE_NODES`, debug port) | Rejects data requests on a node | Documented as experimental; no flush |
| Native backup (`POST /v1/backups/<backend>`) | Pauses compaction, flushes the memtables, fsyncs the HNSW logs, then **copies** the files | Only inside its own copy window: the files on the PVC are not held still for a CSI snapshot. This is the pattern of [rustfs-keeper](../rustfs-keeper/) |
| `sync` in the pod | Writes the page cache to the disk | Tested below: not enough |

A clean shutdown flushes everything, and the pod object disappears only after its volume is
unmounted. So the blueprint stops Weaviate.

### What the downtime costs

| | |
|---|---|
| Downtime per backup | **About 2 minutes** with little change since the previous backup (103–145 s from 0.6 to 4.1 GiB), **up to 9 minutes** after 2 GiB of new data. [Measured below](#stop-and-start-the-downtime-against-the-data-size) |
| Clients | Get connection errors during the stop. A client that does not retry loses what it sends during that time. We did not test the retry behaviour of the Weaviate client libraries |
| Consistency | Clean: no process has the files open when the snapshot is taken, on every node |
| Restore | Kasten restores the PVCs; Weaviate starts on them. `restorePosthook` waits until every shard is loaded |
| Granularity | The whole cluster: every collection together |

**Is the downtime acceptable?** It depends on what uses Weaviate, not on the number of seconds. A
search index behind an application that falls back to a keyword search, or a batch pipeline that
retries, can lose two minutes at night. A retrieval step inside a customer-facing assistant, used
all day, probably cannot. **Multiply by the backup frequency:** about 2 minutes per backup is 2 minutes a day with a
daily policy, and about 50 minutes a day with an hourly policy, most of it during working hours. For hourly
restore points, or when no downtime is acceptable, use [rustfs-keeper](../rustfs-keeper/).

Patterns ruled out:

| Pattern | Why not |
|---|---|
| 1 — Fence a replica | No command detaches a replica and holds it still |
| 2b — `sync`, no stop | Tested: objects missing from the vector index, gaps in the data. See [Step 3](#step-3--manual-validation-no-blueprint) |
| 3 — `backup-filesystem` on a PVC of the Weaviate pod | Single node only (Weaviate documentation) |
| 5 — native backup to a RustFS keeper | No downtime; more to deploy and a restore through the API. Built as the [second blueprint](../rustfs-keeper/) |
| 6 — late capture | `backup-filesystem` writes from inside the Weaviate pod, which cannot mount a PVC created during the backup |
| 12 — vendor data mover | `backup-s3` to S3 directly: Kasten would not move the data |

## Step 2 — Deploy Weaviate and create test data

```bash
NS=weaviate-test
kubectl apply -f ../workload/storageclass.yaml          # only if you do not have these classes
helm repo add weaviate https://weaviate.github.io/weaviate-helm
helm install weaviate weaviate/weaviate --version 17.9.0 -n $NS --create-namespace \
  -f ../workload/values.yaml
kubectl rollout status sts/weaviate -n $NS --timeout=600s
```

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment
> ([storageclass.yaml](../workload/storageclass.yaml), with its VolumeSnapshotClass `ebs-vsc`).
> Replace it in [values.yaml](../workload/values.yaml) with a storage class that supports CSI
> snapshots on your cluster (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom
> class on bare-metal, and so on). The class must have a matching `VolumeSnapshotClass` registered
> with Kasten. Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not
> support CSI snapshots.

[values.yaml](../workload/values.yaml) sets 3 nodes, 10Gi per node, memory limits, and `ClusterIP`
for both services (the chart default is `LoadBalancer`, which exposes the database).

Test data, with [wv.py](../workload/wv.py) in a pod (standard Python, no package to install):

```bash
kubectl create configmap wv-tool -n $NS --from-file=../workload/wv.py
kubectl apply -n $NS -f ../workload/tools.yaml
kubectl wait pod/wv-tools -n $NS --for=condition=Ready
kubectl exec -n $NS wv-tools -- python3 /tool/wv.py http://weaviate seed        # BackupTest: 3 objects
kubectl exec -n $NS wv-tools -- python3 /tool/wv.py http://weaviate check-seed  # ['alpha', 'beta', 'gamma']
kubectl apply -n $NS -f ../workload/writer.yaml                                 # optional load
```

`BackupTest` has a replication factor of 3 (one copy on each node). The writer inserts objects
`Stress` (3 shards, one per node) with `seq` 1, 2, 3 … in batches of 50, and prints `ACK <n>` once
Weaviate acknowledged every `seq` up to `n`. The vector of each object is derived from its `seq`.
`check-stress <ACK>` checks a copy: `seq` 1..N present with no gap, N ≥ the `ACK` read before the
snapshot, and a vector search (`nearVector`) finds 50 random objects and the 200 newest by their own
vector. The vector search matters: an object can come back without its vector in the index, and a
count would not see it.

## Step 3 — Manual validation (no blueprint)

### The test

Each round ([snapshot-round.sh](workload/snapshot-round.sh) `none|sync|stop <n>`), with the writer
running:

1. Read the last `ACK` of the writer.
2. Preparation: nothing (`none`), `sync` in every Weaviate pod (`sync`), or scale the StatefulSet to
   0 and wait until every pod is deleted (`stop`).
3. CSI snapshots of the 3 PVCs; wait until they are ready. With `stop`, start Weaviate again.
4. Stop the original, so that the copy cannot reach it.
5. Rebuild the snapshots in a second namespace (`weaviate-verify`), with the same PVC names, and
   install the same chart there: the pods get the same names, which Weaviate uses as node names.
6. Check the copy: every node ready, `BackupTest` holds its 3 objects, `check-stress <ACK>`, and the
   errors in the Weaviate logs.

### Results

With the default settings:

| Variant | Rounds | Result |
|---|---|---|
| None | 2, 4, 6 | **3 of 3 fail.** The copy has no gap, but it is behind: **3,950, 1,500 and 750 acknowledged objects missing** |
| `sync`, Weaviate keeps running | 3, 5, 7 | **2 of 3 fail.** Every acknowledged object is there, but the **newest object is missing from the vector index**, and the log shows torn WAL entries: `write-ahead-log ended abruptly, some elements may not have been recovered` |
| Stop | 1, 8 | 2 of 2 pass |

Then with frequent flushes, to make the risky moment frequent
([values-frequent-flush.yaml](workload/values-frequent-flush.yaml): memtables flushed every second,
at 1 MB, HNSW commit logs rotated at 1 MiB):

| Variant | Rounds | Result |
|---|---|---|
| `sync`, Weaviate keeps running | 10, 12 | **Broken.** About **200 of the 200 newest objects missing from the vector index**, and **483 and 606 objects missing** inside the sequence (gaps), with torn WAL entries |
| Stop | 9, 11, 13 | 3 of 3 pass: no gap, every acknowledged object present, every vector found |

Why each variant fails:

- **None:** Weaviate acknowledged the writes, but they were still in the page cache of the kernel,
  which writes dirty pages to the disk about 30 s later. A CSI snapshot captures the disk only, so
  the copy is a consistent but older state: the last 5–30 s of acknowledged writes are lost.
- **`sync`:** the page cache is written, but Weaviate keeps writing between the `sync` and the
  moment each snapshot is taken, and the 3 volumes are captured a few seconds apart. Those writes
  are again only in the page cache. The copy holds WAL entries cut in the middle, and objects whose
  vector did not reach the HNSW commit log on the disk. The copy starts, counts look right, and
  only a vector search finds the problem.
- **Stop:** the process is gone, then the volume is unmounted, which writes the page cache to the
  disk. Nothing is open when the snapshot is taken.

Every copy logged `query: failed to query leader: ... context canceled` once or twice at start: it
appears in the passing rounds too, while the nodes elect a Raft leader.

### Stop and start: the downtime against the data size

[downtime.sh](workload/downtime.sh) measures one stop / snapshot / start, with no client writing:
stop (until every pod is deleted), snapshot (until the 3 snapshots are ready), start (until every pod
is ready), until `/v1/nodes` reports every node `HEALTHY`, and until a vector search answers.
Dataset: objects `Bench` with random 128-dimension vectors (`wv.py load`, 4 loaders), added to the
objects of the earlier rounds. Two measurements per size: **a** just after the data was loaded,
**b** right after **a**, with no change in between.

| `Bench` objects | Used on the 3 volumes | **a**: stop / snapshot / start | **a** total | **b**: stop / snapshot / start | **b** total |
|---|---|---|---|---|---|
| 250,000 | 0.6 GiB | 7 / 137 / 22 s | **169 s** | 13 / 76 / 21 s | **113 s** |
| 500,000 | 1.2 GiB | 9 / 139 / 20 s | **171 s** | 7 / 79 / 23 s | **112 s** |
| 1,000,000 | 2.1 GiB | 29 / 183 / 28 s | **243 s** | 7 / 75 / 19 s | **103 s** |
| 2,000,000 | 4.1 GiB | 7 / 523 / 27 s | **560 s** | 9 / 107 / 26 s | **145 s** |

"start" is the time until every pod is ready. `/v1/nodes` reported every node `HEALTHY` 1–2 s
later, and a vector search answered 1–2 s after that.

What the downtime is made of:

| Part | Grows with | Why |
|---|---|---|
| Stop | Unflushed writes | Weaviate flushes its memtables at shutdown: 29 s once, just after a large load; 7–13 s otherwise |
| Snapshot | **Data changed since the previous snapshot** | An EBS snapshot copies only the blocks changed since the previous snapshot of the same volume, and Kasten waits until the snapshots are ready before it runs `backupPosthook` (checked in Step 5). After 2.1 GiB of new data: 523 s. With no change: 75–107 s |
| Start | Slowly with the data | 19–28 s from 0.6 to 4.1 GiB |

**Decision.** With little change between backups, the downtime grew from about 110 s to 145 s while
the data grew 8 times: much slower than the data, so the pattern is kept (the rule is in
[AGENTS.md](../../AGENTS.md#stop-and-start-measure-the-downtime-against-the-data-size)). But the
snapshot part follows the **amount of data written since the last backup**: on our gp3 volumes,
523 s after 2.1 GiB of new data. A day that imports a large dataset gives a long stop at the next
backup. Estimate it for your own write volume before you choose this blueprint. The first snapshot
of a new volume copies every block: the first backup after a restore takes longer (198 s in
Step 5, against 126 s before the restore).

## Step 4 — The blueprint

```bash
kubectl create configmap weaviate-scripts -n kasten-io --from-file=scripts/ \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f blueprint.yaml -f blueprintbinding.yaml
kubectl label sts <weaviate-statefulset> -n <namespace> blueprint-ai/weaviate-stop-start=true
```

The [BlueprintBinding](blueprintbinding.yaml) matches StatefulSets with the label
`blueprint-ai/weaviate-stop-start=true`. The label is an explicit opt-in: this blueprint stops what
it is bound to, so it must never match a StatefulSet by accident.

The scripts are in [scripts/](scripts/) and reach the KubeTask pods through the ConfigMap. The image
provides the tools only (`kubectl`, `jq`, `curl`): `kasten-tools`, the shared image of this
repository ([Dockerfile](../../images/kasten-tools/Dockerfile)), built for Kasten `9.0.11`. The first
line of each run is a fingerprint of the scripts (`weaviate scripts <hash>`).

### Blueprint actions

| Action | Phase | What it does |
|---|---|---|
| `backupPrehook` | `stopWeaviate` ([stop.sh](scripts/stop.sh)) | Saves the replica count in the annotation `blueprint-ai/weaviate-replicas`, creates the watchdog Job, scales the StatefulSet to 0 and waits until every pod is deleted. Fails if a pod is still there after 900 s |
| `backupPosthook` | `startWeaviate` ([start.sh](scripts/start.sh)) | Scales the StatefulSet back to the saved count, waits until every pod is ready and every node reports `HEALTHY` ([wait-ready.sh](scripts/wait-ready.sh)), removes the annotation, deletes the watchdog Job |
| `restorePosthook` | `startWeaviate` ([start.sh](scripts/start.sh)) | Same script. If the restored StatefulSet carries the annotation (captured at 0 replicas), scales it to the saved count; then waits until Weaviate is ready |
| `restorePosthook` | `checkWeaviateRestored` ([check-restore.sh](scripts/check-restore.sh)) | Waits until every shard on every node is loaded and `READY`; prints each node and the object count of each collection. **Fails if a shard is not ready after 900 s** |

### The watchdog: a cancelled backup must not leave Weaviate down

Kasten does not run `backupPosthook` when a backup is cancelled. `stop.sh` creates a Job in
`kasten-io` before it stops Weaviate. After 900 s, if the StatefulSet is still at 0 replicas with
the annotation, the Job starts Weaviate again. `start.sh` deletes the Job when it runs normally. Set
the annotation `blueprint-ai/weaviate-watchdog-seconds` on the StatefulSet to change the delay, if
your snapshots take longer than 15 minutes.

Tested on Kasten `9.0.11` with a delay of 60 s: the backup was cancelled 9 s after Weaviate was
scaled to 0. The backup became `Cancelled`, `backupPosthook` did not run, and the watchdog started
Weaviate at the end of its delay and removed the annotation. Outage: 79 s. Data intact.

### A Weaviate managed by Flux or Argo CD

`stop.sh` scales the StatefulSet with the scale subresource. A GitOps tool that applies a manifest
with `replicas: 3` during the stop can start Weaviate again before the snapshot is taken, and that
snapshot then has the problems of the `sync` variant. **Not tested** (no GitOps tool on the test
cluster). Do not let the tool manage `replicas`, or do not schedule backups when it reconciles.

## Step 5 — End-to-end test through Kasten

[policy.yaml](policy.yaml): on demand, snapshot then export to the Location profile
`weaviate-stop-start` (replace with yours). Run it:

```bash
kubectl apply -f policy.yaml
kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata: {generateName: run-weaviate-ss-, namespace: kasten-io}
spec:
  subject: {kind: Policy, name: weaviate-stop-start-backup, namespace: kasten-io}
EOF
```

To delete test data before the in-place restore:

```bash
kubectl exec -n weaviate-test wv-tools -- python3 -c "import urllib.request; \
  urllib.request.urlopen(urllib.request.Request('http://weaviate/v1/schema/BackupTest', method='DELETE'))"
```

Then restore from the restore point (UI, or a `RestoreAction` as in
[AGENTS.md](../../AGENTS.md#triggering-restoreaction)).

Tested on Kasten `9.0.11` with 2,000,000 `Bench` objects (4.1 GiB on the volumes). A probe in the
namespace called `/v1/.well-known/ready` every second and recorded each change:

| Test | Result |
|---|---|
| Backup + export, writer running | `Complete` in 296 s. Prehook: stopped in 13 s. Kasten took the 3 snapshots 20 s later, and ran `backupPosthook` when they were ready, about 90 s later. Weaviate was ready 17 s after the posthook started. **Downtime seen by the probe: 126 s.** Annotation and watchdog removed |
| In-place restore after dropping `BackupTest`, writer stopped | `Complete` in 125 s. `BackupTest` 3, `Stress` `seq` 1..228,000 with no gap (222,200 acknowledged before the stop), vector search 0 missed out of 251, `Bench` 2,000,000 |
| Backup after that restore | `Complete`; both hooks ran. Downtime 198 s: the restored PVCs are new EBS volumes, so their first snapshot copies every block |
| Cancelled backup | The watchdog started Weaviate again (see above) |
| `kubectl delete namespace`, then restore from the **exported** restore point | `Complete` in 99 s. `BackupTest` 3, `Stress` 1..232,750 with no gap, vector search 0 missed out of 251, `Bench` 2,000,000 |
| Restore into another namespace while the original runs, no transform | **Unsafe**: see below |
| Same, with the `CLUSTER_JOIN` transform | `Complete` in 82 s. Copy complete (`Stress` 232,750, `Bench` 2,000,000, 0 missed); no message about the copy in the original's log |

Kasten restores every pod of the namespace, clients too. Our writer was in the namespace: we left it
out of the restores (`filters.excludeResources` on the `RestoreAction`). After an in-place restore it
would have continued after its last `seq`, and left a gap that our check would report.

### Restore into another namespace

The Helm chart writes the namespace into the StatefulSet:
`CLUSTER_JOIN=weaviate-headless.<namespace>.svc.cluster.local.`. Kasten restores the StatefulSet as
it was, so a copy in another namespace tries to join the **original** cluster, through the original's
headless service, with the same node names.

Tested on Kasten `9.0.11`, original running: the copy never became ready (9 minutes). The original
logged `memberlist: Conflicting address for weaviate-1. Mine: ... Theirs: ...` for its 3 node names,
136 times `rejecting pre-vote request since we have a leader`, then `failed to heartbeat to`. The
original kept its data and recovered once the copy was deleted, but do not rely on that.

Restore into another namespace with a transform that rewrites `CLUSTER_JOIN`. The path uses the
index of the variable in the `env` list. The `test` operation makes the restore fail, instead of
changing the wrong variable, if the index is not the right one:

```bash
kubectl get sts weaviate -n <namespace> -o json \
  | jq '.spec.template.spec.containers[0].env | map(.name) | index("CLUSTER_JOIN")'   # 19 with chart 17.9.0
```

```yaml
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata: {name: restore-copy, namespace: <new-namespace>}
spec:
  subject: {apiVersion: apps.kio.kasten.io/v1alpha1, kind: RestorePoint, name: <restore-point>, namespace: <namespace>}
  targetNamespace: <new-namespace>
  transforms:
    - subject: {group: apps, resource: statefulsets, name: weaviate}
      name: cluster-join-new-namespace
      json:
        - {op: test, path: /spec/template/spec/containers/0/env/19/name, value: CLUSTER_JOIN}
        - {op: replace, path: /spec/template/spec/containers/0/env/19/value, value: weaviate-headless.<new-namespace>.svc.cluster.local.}
```

Create it with `kubectl create --validate=false`: on `9.0.11`, the published schema of
`RestoreAction` does not list `subject` under `transforms`, but Kasten applies it. The RestoreAction
lives in the **new** namespace and names the restore point of the original namespace.

## Step 6 — Export deduplication

Kasten exports the snapshots of the 3 PVCs to object storage with Kopia, which stores each piece of
content once. The question is how much a new backup adds when little has changed.

Dataset: the 2,000,000 `Bench` objects of the downtime test (random 128-dimension vectors and a
random text, `wv.py load`), plus `Stress` and `BackupTest`: 4,265 MiB used on the 3 volumes. No
writer during these backups. Repository = sum of `migration/repo/<namespace-uid>/` and
`migration/weaviate-stop-start-backup/kopia/` in the export bucket. `transferredBytes` was not in the
status of the export actions on Kasten `9.0.11`.

| Backup | Change since the previous backup | Used on the volumes | Repository | Growth |
|---|---|---|---|---|
| 1 | (first backup in this namespace) | 4,265 MiB | 2,272.6 MiB | — |
| 2 | +20,200 objects (1%) | 4,161 MiB | 2,580.9 MiB | 308.3 MiB (13.6%) |
| 3 | 20,400 objects updated at random ids (1%) | 4,217 MiB | 2,978.9 MiB | 398.0 MiB (17.5%) |
| 4 | none, right after backup 3 | 4,217 MiB | 3,150.4 MiB | 171.5 MiB (7.5%) |

What the numbers mean:

- **The first export is about half the used space**: Kopia compresses the Weaviate files.
- **A small change costs much more than its size.** 1% of the objects is about 40 MiB of data, but
  the export grew by 300–400 MiB. Weaviate merges its storage segments in the background
  (compaction): a merged segment is a new file, at new places on the volume, and Kopia stores the
  parts it has not seen before. Kopia splits files by content, so a merged file that mostly repeats
  old data is partly deduplicated, but not completely.
- **A backup with no change still exported 171 MiB**: the compaction started by the update of
  backup 3 was still running. The [rustfs-keeper](../rustfs-keeper/README.md#step-6--export-deduplication)
  measurements show the same effect fading after 10 minutes with no write.
- The **local** EBS snapshots are incremental at block level: they store the blocks changed since
  the previous snapshot of the same volume.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Weaviate stays at 0 replicas after a backup | The backup was cancelled or failed after the stop. The watchdog starts it after 900 s. To start it now: `kubectl scale sts <name> -n <ns> --replicas=<n>` and `kubectl annotate sts <name> -n <ns> blueprint-ai/weaviate-replicas-` |
| `restorePosthook` fails with `shards not READY after 900s` | A shard did not load. Look at the Weaviate log of that node. If it is a large collection, raise `WAIT_SECONDS` |
| `backupPrehook` fails with `pod(s) still present` | A node did not stop within 900 s. Weaviate flushes its memtables at shutdown; the chart gives it `terminationGracePeriodSeconds: 600` |
| A restored copy in another namespace never becomes ready; the original logs `memberlist: Conflicting address` | The copy joins the original cluster: see [restore into another namespace](#restore-into-another-namespace). Delete the copy, restore again with the transform |

Logs:

```bash
kubectl logs -n kasten-io -l run=kanister-svc --tail=300 | grep -o '"Pod_Out":"[^"]*"'
kubectl logs -n kasten-io job/<weaviate-watchdog-...>
```

## Clean up

```bash
kubectl delete ns weaviate-test
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=weaviate-test --wait=false
kubectl delete -f policy.yaml
kubectl delete -f blueprintbinding.yaml -f blueprint.yaml
kubectl delete configmap weaviate-scripts -n kasten-io
```

## Initial prompt

> can you make a blueprint for Weaviate
