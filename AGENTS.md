# Kasten Blueprint Development — Rules and Patterns

> Full mechanics, YAML examples, and template reference: see [kasten-kanister.md](kasten-kanister.md)

## Core Principle

**Kasten is the datamover.** Blueprints must not transfer data themselves. Kasten snapshots the PVCs attached to the resource. Blueprints only handle surrounding logic: quiescing, dump-to-PVC when needed, and unquiescing.

Never use in Kasten blueprints: `KanisterBackupData`, `KanisterRestoreData`, `KanisterBackupDataDelete`, `kopiaSnapshot` artifacts.

---

## This Repository Is Public

> ⛔ **Nothing from the Kasten source code, ever.** Kasten is closed source. Some contributors
> (Veeam employees, and agents working for them) can read it; the readers of this repository
> cannot, and must not learn from it what the source contains. This applies to **everything that
> becomes public**: files, code comments, commit messages, branch names, PR titles and descriptions,
> review comments, decks and speaker notes.

Never write:

- a path, package, file, function, type or variable name from the Kasten source (for example
  `something/late_capture.go`);
- an excerpt or a paraphrase of the code, or internal names and step numbers that only the code
  shows;
- a sentence that says where the knowledge came from: *"verified in the source"*, *"read in the
  9.0.11 code"*, *"the code checks…"*.

You may write what any Kasten user can see or check:

- behaviour you **tested on a cluster**, with the version;
- the public documentation (docs.kasten.io) and the release notes;
- messages Kasten prints in logs, events or an action's `status.error`, quoted exactly;
- Helm values, CRD fields and annotations that are documented or visible on the cluster.

Reading the source to understand a problem is fine. Write only the **behaviour** into this
repository. Test it on a cluster and document the test. If you could not test it, say so (*"not
tested"*) and describe the expected behaviour, without saying where it comes from.

**Git history is public too.** A pushed commit stays readable even after a later commit removes the
text. Do not put source references in a commit message in the first place. If one reaches a branch,
merge the PR with **Squash and merge** and rewrite the squash message: on this repository, the
default squash message is the list of every commit message on the branch, so it would copy the
reference into `main`.

The same rule covers customer information. See the
[deck rule](#build-the-concept-deck-do-this-once-the-readme-is-written).

---

## Reserved Action Names (Annotation / BlueprintBinding Mode)

Kasten only recognizes these names. Any other action name is silently ignored.

| Action | When called | Use for |
|---|---|---|
| `backupPrehook` | Before PVC snapshots are initiated| Quiesce, or create dump PVC |
| `backup` | Blueprint manages data movement | **Avoid** — use PVC snapshots |
| `backupPosthook` | After PVC snapshots are ready | Unquiesce, or delete dump PVC |
| `restorePrehook` | Before an in-place restore changes anything — **only if the bound resource exists** (Kasten 9.0.10+) | Pause an operator, scale down, remove a conflicting resource |
| `restore` | Blueprint manages data movement | **Avoid** |
| `restorePosthook` | After PVC restore | Post-restore init, cache warming |

For action hooks (namespace context), any action name is valid — convention is the same names above. See [kasten-kanister.md](kasten-kanister.md#invocation-mode-2--action-hooks).

---

## Blueprint Directory Naming

Every top-level blueprint directory **must** be suffixed with `-example` (for example,
`cnpg-example`, `rhoso-galera-example`). The suffix is not cosmetic — it is a standing reminder
that a blueprint is **not a general-purpose solution**. Each one encodes assumptions about the
operator version, the CR layout, the storage class, the credentials, the namespace topology, and
the acceptable consistency level of the deployment it was developed against. Reusing one unchanged
in a different context is a data-loss risk.

Readers are expected to copy the directory, rename it, adapt it to their own deployment, then
re-run Steps 2–5 to validate it. See the ownership disclaimer in [README.md](README.md).

### One folder per product version, not one git tag

When readers need a blueprint for **several product versions at the same time** (for example, CP4D
4.8, 5.2 and 5.4 are all in use), put each validated version in its own subfolder:
`<blueprint-dir>/<version>/`. Do not use git tags for this. A tag is hidden from someone who browses
the repository, cannot be fixed without moving it, and keeps only one version visible on `main`.

- The **version folder** holds everything that is run or followed: the runbook `README.md`
  (versions table, Blueprint actions table, Initial prompt), the blueprint and binding YAML, the
  policy, the scripts, the fixtures, and the image `Dockerfile` when the image differs by version.
- The **top of the blueprint directory** holds what does not depend on the version: an index
  `README.md` that lists the versions with a link to each folder, the design notes, the concept deck
  and its `ppt-tools/deck.py`. The deck builder only finds decks at `<blueprint-dir>/ppt-tools/`.
- A version folder is a **record of what was validated** on that version. Do not edit it when you
  work on another version. To add a version, copy the nearest folder, adapt it, re-run Steps 2–5,
  and add a row to the index.
- If an image is built by CI from a version folder, **each version folder has its own image
  folder**, even when two versions could share one image. The workflow finds the folders by
  itself and builds every one (see `.github/workflows/cp4d-backup-image.yaml`).
- **Tag a per-version image `<version folder>-r<IMAGE_REVISION>`**, for example `5.4-r1`. The
  version is part of the tag, so two folders can never publish the same tag. Do not use a tool
  version in the tag (`1.10.34-1`): two folders with the same tool version would overwrite each
  other's image, and nothing would report it.
- **Bump `ARG IMAGE_REVISION` on any change to the image folder**: the Dockerfile, a script, or a
  pinned tool version (cpdctl, kubectl, and so on). Then update the tag in the blueprint, the
  restore script, the README versions table and the deck, in the same commit. Once a blueprint on
  `main` uses a tag, that tag is frozen: CI compares a hash of the folder with the
  `blueprint-ai.folder-hash` label of the published image, and fails if they differ. A tag that no
  blueprint on `main` uses yet can be rebuilt freely, so you can iterate on a branch with one
  revision.

See [cp4d-example](cp4d-example/) and [datastage-example](datastage-example/).

---

## Blueprint Development Workflow

Follow these five steps in order when developing a new blueprint.

### Step 1 — Choose Pattern and Document It

Select the backup pattern from the list in [kasten-kanister.md](kasten-kanister.md#blueprint-patterns). For workloads where **Kasten is the data mover**, apply them in this preferred order — stop at the first one that is technically feasible for the target database:

**Resource-bound patterns — BlueprintBinding supported:**

1. **Fence and quiesce a replica** — best choice when a replica exists; zero primary impact.
2. **Quiesce** — preferred when crash-consistent snapshots are sufficient and incrementality matters (backup time stays constant as data grows).
3. **Database snapshot on a permanent workload PVC (PVC mounted by workload)** — the workload mounts a dedicated backup PVC; `backupPrehook` uses `KubeExec` to run the snapshot tool in the workload pod. PVC pre-exists at discovery time. BlueprintBinding on the workload CR.
4. **Database dump or snapshot on a permanent Keeper PVC (PVC mounted by keeper)** — a dedicated Deployment that runs the backup tool image mounts the backup PVC permanently; `backupPrehook` uses `KubeExec` into the keeper pod. PVC pre-exists at discovery time. BlueprintBinding on the keeper Deployment.
5. **Database dump or snapshot through a local MinIO keeper (PVC mounted by a keeper, but the keeper exposes S3-protocol)** — a MinIO Deployment in the application namespace acts as the local S3 endpoint, backed by a permanent PVC; the workload's native S3 backup tool writes to MinIO and Kasten snapshots the MinIO PVC. BlueprintBinding on the MinIO Deployment.
6. **Logical dump or full database snapshot on a staging PVC (late capture)** — `backupPrehook` creates a PVC, writes the dump to it, and declares it in a `lateCapture` output artifact so Kasten snapshots it although discovery ran first; `backupPosthook` deletes it. No keeper, no storage between backups. **Kasten 9.0.11+ only.** BlueprintBinding on the workload.
7. **Create logical dump or database snapshot on PVC already used by the database** — when no extra PVC is acceptable and the dump can safely coexist on the database volumes without exhausting storage. Dangerous; an extra PVC should always be preferred when possible, and with late capture (pattern 6) one almost always is.

> **Patterns 3–5 versus 6: does the tool need its previous backup on the volume?**
> An incremental chain or append-only snapshot files need a volume that **persists between
> backups** — use 3, 4 or 5. A full dump or a full database snapshot does not, and pattern 6 is
> simpler than a keeper: nothing runs between backups, and there is no PVC to keep and label.
> Pattern 6 cannot hold a chain, because the staging PVC is empty at every backup.

> **Why resource-bound patterns are ranked first:** they work with BlueprintBinding, which gives
> each workload type its own blueprint and preserves the **Single Responsibility Principle (SRP)**
> and **Open/Closed Principle (OCP)**: adding a new workload type never requires modifying an
> existing blueprint. Patterns 1–5 and 7 use PVCs that exist at discovery time. Pattern 6 uses a
> PVC created later, and late capture adds it to the restore point.

**Action-hook patterns — BackupAction preHook required, BlueprintBinding NOT supported:**

> ⚠️ Without late capture, a PVC created during `backupPrehook` is **not** included in the
> restore point, because PVC discovery runs before `backupPrehook`. On Kasten versions before
> 9.0.11, the only way to include it is to create it inside a
> **BackupAction preHook** (action hook), which runs before PVC discovery. This means:
> - Context is namespace-only (`{{ .Namespace.Name }}` only — no object-level fields).
> - One action hook blueprint covers all workloads in the namespace — a **SRP violation**.
> - Adding a second workload type requiring a temporary PVC requires modifying the same blueprint —
>   an **OCP violation**.
> - **Only deploy one type of workload per namespace** when using these patterns.
> Only choose patterns 8–10 when patterns 1–7 are technically infeasible — on Kasten 9.0.11+,
> that is pattern 10 only.

8. **Database snapshot on a temporary PVC** — database snapshot tool writes to a temporary PVC created in a BackupAction preHook before discovery. The PVC is empty at each backup, so this is a full snapshot every time. Replaced by pattern 6 on Kasten 9.0.11+.
9. **Logical dump on a temporary PVC** — dump tool writes to a temporary PVC created in a BackupAction preHook. No incrementality. Replaced by pattern 6 on Kasten 9.0.11+.
10. **Create dump of an external database on a temporary PVC** — for databases outside the cluster whose dump can be created inside the cluster. No incrementality. Still needed on 9.0.11+: a late-captured PVC requires a blueprint bound to a resource that owns pods, and an external database has none in the cluster.

When **Kasten is not the data mover**, two additional patterns apply. These are not ranked against the list above — they are the only valid options when the database is managed or when the operator owns the backup mechanism:

11. **Trigger a dump of a managed database** — for cloud-managed databases (RDS, Firestore, MongoDB Atlas, and so on); the cloud provider owns immutability.
12. **Use vendor operator data mover** — when the operator has a built-in backup API (CNPG, K8ssandra Medusa, Crunchy Postgres, and so on); the operator owns immutability.

The choice must balance implementation complexity (backup **and** restore), and **incrementality**,
which must be weighed explicitly for every candidate:

| Patterns | Local snapshot | Export to a location profile |
|---|---|---|
| 1–2 (database volumes) | Incremental (block level) | Incremental |
| 3–5 with an append-only tool | Incremental: only new files change | Incremental |
| 3–5 with a full dump | Full dump rewritten on the same volume | Kopia deduplicates by content |
| 6 (staging PVC) | **Full copy each time: the volume is new** | Kopia deduplicates by content |
| 7–10 (dump) | Full dump each time | Kopia deduplicates by content |

For every dump pattern, the real cost is decided by the export deduplication: measure it
([Step 6](#step-6--measure-export-deduplication-efficiency)) before you claim the pattern is cheap.

#### When the quiesce is "stop, snapshot, start"

Some workloads have no command that pauses writes and flushes them to disk. The only way to
quiesce them is to stop the process: scale it to 0, let Kasten take the snapshot, start it again
(pattern 2, see [milvus-standalone-example](milvus-standalone-example/) and
[weaviate-example/stop-start](weaviate-example/stop-start/)). The workload is **down
at every backup**. Choose this only after these four checks, and write the result of each one in
the README:

1. **Check that no online quiesce primitive exists.** Look in the vendor documentation, the API
   reference, the release notes and the open issues for any of these: a flush or checkpoint
   command, a freeze or "pause writes" command, a read-only or maintenance mode, a way to pause
   background compaction. If the workload runs on **several nodes**, the primitive must cover the
   whole cluster at the same moment: a command that only works per node or per collection does not
   give a consistent snapshot of all the volumes. List what you checked and why each one does not
   work. A reader must be able to see that the downtime is the price of a missing feature, not of
   a search that stopped early.
2. **Weigh the downtime against how the application is used.** The question is not "how many
   seconds" but "what happens in the business while it is down". For a code review tool such as
   SonarQube, a few minutes at night means a pipeline waits or retries: acceptable. For a business
   process engine such as CP4BA, the same minutes can stop a payment workflow or a case that a
   customer is waiting for, and a scheduled job can fail with no one to restart it: probably not
   acceptable, even at night. Ask the user what depends on the workload, at what hours, and
   whether clients retry. Say the answer in the README, beside the measured downtime.
3. **Multiply the downtime by the backup frequency.** The cost is the downtime of one backup
   times the number of backups. Two minutes once a day, at night, is two minutes of downtime a
   day. Two minutes every hour is 48 minutes a day, most of them during working hours. Ask the
   user how often they need a restore point (the recovery point objective), not only how long
   one stop may last. When the answer is "hourly", the stop and start pattern is often the wrong
   choice even if the stop is short. Two blueprints for the same workload can then make sense:
   a stop and start blueprint for the daily backup (clean copy, incremental snapshots), and an
   online pattern (for example a native backup to a keeper, pattern 5) for the hourly backup.
   Say in the README which frequency each blueprint was designed for. Be careful with the
   binding: a BlueprintBinding or an annotation does not depend on the policy, so every policy
   that backs up the workload runs the same bound blueprint. To run a different blueprint per
   policy, call it from the policy itself, as a pre and post backup hook (an
   [action hook](kasten-kanister.md#invocation-mode-2--action-hooks), which has only the namespace
   in its context). Not yet tested in this repository: test it before you document it.
4. **Measure how the downtime grows with the data** (in Step 3, see
   [Stop and start: measure the downtime against the data size](#stop-and-start-measure-the-downtime-against-the-data-size)).
   A downtime that is acceptable today can become unacceptable in a year if it grows with the data.

> ⛔ **MANDATORY STOP — do not proceed to Step 2 until the user has explicitly approved the pattern.**
>
> When you reach this point you MUST:
> 1. State the pattern you have chosen and explain why it is the best fit for this workload.
> 2. List any patterns you considered and ruled out, with one-line reasons.
> 3. Ask the user explicitly: *"Do you agree with this pattern choice? Should I proceed to Step 2?"*
> 4. **Wait for the user's reply.** Do not write any README, deploy any workload, or write any code
>    until the user confirms. If the user asks for changes, revise the analysis and repeat from point 1.
>
> Writing the README is part of Step 2, not Step 1. The only output of Step 1 is the user's
> confirmed approval of the pattern.

### Step 2 — Deploy Workload and Create Test Data

Deploy the target application in a test namespace. Create a representative minimum dataset that will let you validate a restore (for example, a known set of records, files, or keys that you can verify after recovery). For the speed of the development lifecycle this is very important to create a limited dataset (Under 5Kb). Later once the whole blueprint works you can try performance test by increasing the size of the dataset. But this is out of the scope of this activity.

> The one exception is [Step 6](#step-6--measure-export-deduplication-efficiency), which needs a
> larger dataset (tens of MB) for the deduplication numbers to be meaningful. Keep Steps 2–5 tiny;
> grow the dataset only for that measurement.

The way you deploy the workload and how you create test data should be documented in the README.md so that
user can test it on their own. Also you must describe how to remove the workload and its dependencies.

**Storage class in README examples**: whenever a `storageClassName` appears in a README deployment example, add a callout note immediately after the manifest reminding the reader that the value is cluster-specific and must be replaced with a CSI storage class that supports snapshots on their cluster. Example note:

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment.
> Replace it with a storage class that supports CSI snapshots on your cluster
> (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom class on bare-metal, and so on).
> The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not support CSI snapshots.

Describe the deletion of the RestorePointContent created for clean up:
```
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=<NAMESPACE USED FOR THE TEST>
```

### Step 3 — Validate Backup/Restore Workflow Without Blueprint

The goal of this step is to fully validate the chosen backup/restore workflow for the target workload, **without the complexity of a blueprint or Kasten policy**. Step 4 then automates exactly what was validated here. These are two separate concerns: first prove the workflow works, then encode it.

Execute each operation using `kubectl exec`, `kubectl cp`, or direct API calls. Use these primitives to emulate what Kasten does at each stage:
- **PVC backup**: use a CSI snapshot to emulate what Kasten does to application PVCs. Follow [this example](https://github.com/michaelcourcy/test-csi-snapshot) if you do not know how to create a CSI snapshot. Always make sure that you wait for snapshots to be ready before you test the backupPosthook.
- **Object storage**: deploy a MinIO instance in a dedicated namespace to emulate an S3 endpoint (needed for *Use vendor operator data mover* patterns). You can find an example for deploying minio [here](https://github.com/michaelcourcy/kasten-s3troubleshooting?tab=readme-ov-file#test-with-a-minio-instance).
- **Custom image**: if the backup/restore commands require tools not available in a standard base image, build and push a custom image at this step (see [The dump-tool image](kasten-kanister.md#the-dump-tool-image)). The image is needed here to validate that the commands execute correctly in a Kubernetes context — as a sidecar of the workload, or as a standalone pod attached or not to a PVC depending on the pattern. Do not defer image building to Step 4: if the image is wrong, Step 3 will catch it before any blueprint is written.

Verify that:
- Deleting the test data after a backup and then restoring it retrieves the expected records.

#### When no quiesce primitive exists: test what a snapshot gives without one

When the workload has no quiesce command, do not assume that the snapshot needs a stop, and do not
assume that it does not. Test it. Run each variant several times **while a writer is writing**, and
check every copy:

| Variant | What it does before the CSI snapshot |
|---|---|
| None | Nothing: a crash-consistent snapshot |
| `sync` | `sync` in every pod that writes to the volumes, then the snapshot, with the workload running |
| Stop | Scale to 0, wait until the pods are deleted, then the snapshot |

The writer must record what the workload **acknowledged** (for example, a sequence of ids it was
told were written). For each copy: start the workload on volumes cloned from the snapshot, then check
that it starts, that its log has no error, and that **every acknowledged record is there and
usable**, with no gap. A copy that starts and answers queries proves nothing by itself: in
[milvus-standalone-example](milvus-standalone-example/README.md#why-not-just-sync), the `sync`
variant gave a copy that reported its collection as loaded, with 250 acknowledged rows missing. In
[weaviate-example](weaviate-example/stop-start/README.md#step-3--manual-validation-no-blueprint),
the count was right and the objects were there, but the newest ones were missing from the vector
index: only a vector search for each object found it. Check records the way the application reads
them, not only by counting.

Make the risky moment frequent. A problem appears only when the workload writes or reorganises
files in the few seconds between the `sync` and the snapshot. If that happens every few minutes, four
passing rounds prove nothing. Configure the workload so that it happens every second (small
segment or memtable sizes, frequent flush or compaction), then test again.

Keep `sync` without a stop only if every round passes **with the risky moment made frequent**. Write
the rounds and their results in the README, including the variants that failed. They are the
reason for the choice.

On several nodes, the variants without a stop have a second problem: the snapshots of the
different volumes are not taken at the same moment. Check that a copy started from all of them
together is consistent.

The copy must not be able to reach the original: some workloads record pod addresses on the
volume, and a copy started next to the original can answer with the original's data. Stop the
original, or isolate the copy with a NetworkPolicy.

#### Stop and start: measure the downtime against the data size

If the pattern is "stop, snapshot, start", measure the downtime (from the scale to 0 until the
workload answers queries again, not only until the pod is ready) at **three data sizes at least**,
for example ×1, ×2 and ×4. This is an exception to the tiny dataset rule, like Step 6. Record each
part separately (stop, snapshot, start), because they do not grow for the same reason. The start
often grows with the data: the workload replays a log, or loads an index into memory.

The snapshot is part of the downtime too: Kasten runs `backupPosthook` only when the snapshots
are ready (observed on `9.0.11` with EBS). An incremental snapshot copies the blocks changed
since the previous one, so its time follows the data **written since the last backup**, not the
total size. Measure each size twice: once just after loading new data, once with no change. In
[weaviate-example](weaviate-example/stop-start/README.md#stop-and-start-the-downtime-against-the-data-size),
the downtime with no change stayed at about 2 minutes from 0.6 to 4.1 GiB, but reached 9 minutes
after 2 GiB of new data. The first snapshot of a new volume copies every block, so the first backup
after a restore is longer.

| Shape of the curve | What to do |
|---|---|
| Constant, or grows slowly (a large dataset adds a few seconds) | Keep the pattern |
| **Grows in proportion to the data** (twice the data, twice the downtime) | Extrapolate to the production size the user expects in one or two years. If the downtime is then not acceptable at the backup frequency the user needs (see [points 2 and 3](#when-the-quiesce-is-stop-snapshot-start)), **choose another pattern** |
| **Grows faster than the data** (twice the data, more than twice the downtime, for example quadratic) | **Choose another pattern** |

Choosing another pattern here means going back to Step 1 and to its mandatory stop: the user must
approve the new choice. Put the table of measurements in the README, with the extrapolation, so
that a reader can check it against their own data size.

### Step 4 — Implement Blueprint and Document Dependencies

Write the Blueprint (and BlueprintBinding if needed). Document all deployment prerequisites in the `README.md`:
- Any custom dump image (base image, tools added, registry location).
- Extra operator configuration required (for example, enabling a backup API, creating a backup user).
- Extra Helm values or manifests that must be applied before the blueprint works.

#### Always sync the filesystem before Kasten snapshots the PVC

**Any blueprint that writes to a PVC and then lets Kasten snapshot it must flush that filesystem
as the very last thing `backupPrehook` does.** This applies to every dump, snapshot and keeper
pattern (3–10) — anywhere a pod has just written data that Kasten is about to capture.

**Why:** a CSI snapshot captures the **block device**, and Kasten does not `fsfreeze` the
filesystem. Data the writer has acknowledged but the kernel has not yet flushed sits in the page
cache, which the snapshot does not see. The result is not a clean failure: the file exists in the
snapshot with the right name and **zero bytes**. The dump or repository therefore looks complete,
and the problem is only discovered at restore time.

```yaml
# KubeTask running in kasten-io — exec into the pod that did the writing
- func: KubeTask
  args:
    namespace: kasten-io
    command:
      - bash
      - -c
      - |
        # ... produce the dump / trigger the vendor backup ...
        kubectl exec -n "${NS}" "${WRITER_POD}" -- sync
```

With `KubeExec` the phase already runs inside the pod, so a bare `sync` is enough. See
[cockroachdb-example](cockroachdb-example/), [elasticsearch-eck-minio-example](elasticsearch-eck-minio-example/),
[couchbase-operator-example](couchbase-operator-example/) and [rhoso-galera-example](rhoso-galera-example/)
for the established shape.

Four rules that make the difference between a sync that works and one that only looks like it:

1. **It must be last.** Anything the blueprint does after the sync can dirty the cache again.
2. **Do not trust the application's own durability claims.** MinIO, for example, documents that it
   writes object data with `O_DIRECT` followed by `fdatasync`, which reads like a guarantee that a
   sync is unnecessary — yet 0-byte objects were still observed in snapshots without one. Whatever
   the upstream design says, flush it yourself.
3. **Where it is cheap, assert the flush took effect** rather than assuming it, by checking the
   written bytes are actually visible. [aerospike-abs-example](aerospike-abs-example/) does this and
   aborts if a shard reports written bytes while its device still holds none.
4. **Derive the set of things to flush from the same selector the policy uses — never from a
   parallel list.** The flush must cover every PVC the policy snapshots. If the policy selects PVCs
   one way (a label, say) and the prehook discovers writers another way (a name pattern, a
   hardcoded pod list), the two sets are free to drift, and the drift is invisible: the extra PVC is
   snapshotted, reports success, and holds a 0-byte file. So read the policy's own selector in the
   prehook:

   ```yaml
   # The policy selects: matchLabels {blueprint-ai/<app>-data: "true"}
   # So the prehook resolves the SAME label, and the flushed set cannot diverge from the
   # snapshotted set. Add a PVC to the backup and it is flushed automatically.
   - func: KubeTask
     args:
       namespace: kasten-io
       command:
         - bash
         - -c
         - |
           mapfile -t PVCS < <(kubectl get pvc -n "${NS}" \
             -l blueprint-ai/<app>-data=true -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n')
           # find the running pods mounting any of those, then sync each one
   ```

   Two checks belong with it, because both failure modes are silent otherwise: **warn when the
   selector matches nothing** (the backup will capture no volume at all), and **warn when a
   selected PVC is mounted by no running pod** (it gets snapshotted with no chance to flush).
   This applies to anything the operator is told to label or annotate by hand — the extra volume
   an administrator added months after the blueprint was written is exactly the one the blueprint
   will not think of. See [datastage-example](datastage-example/), where user volumes
   (`volumes-<name>-pvc`) are neither created by the install nor matched by the engine naming
   pattern.

#### Always set `failOnError: true` on `PrepareData`

`PrepareData` runs the command in a pod it creates. Its `failOnError` argument defaults to
`false`: Kasten then ignores a non-zero exit code, the phase reports success, and Kasten snapshots
whatever the command left on the PVC — an empty or truncated dump. The restore point is marked
successful, and the problem is only found at restore time. Always set `failOnError: true`, and
start the script with `set -euo pipefail`, so that a failing command in a pipeline
(`pg_dump | gzip`) also fails the phase.

#### Rules for late-capture blueprints (pattern 6)

Mechanics, checks and error messages are in
[kasten-kanister.md](kasten-kanister.md#late-capture--hook-created-resources-in-the-restore-point).
The rules that matter when you write one:

1. **Put a version warning at the top of the README**, before the versions table: Kasten
   `9.0.11` or later, with the command that shows the installed version (`helm ls -n kasten-io`,
   or the operator CSV on OpenShift). Say what happens on an older Kasten: **the backup succeeds
   and holds no dump.** Kasten does not act on the declaration. (Kasten `9.0.10` had late capture
   behind the `features.lateCapture` flag; `9.0.11` enables it by default. The blueprints here
   document `9.0.11` only.)
2. **Do not change an existing blueprint to use late capture.** Its README and versions table
   describe what was tested on an older Kasten version, and users who run that version still need
   the blueprint as it is: late capture needs Kasten `9.0.11`. Create a new
   blueprint directory (or a new version folder) instead, and re-run Steps 2–5 on it.
3. **Use a deterministic name** for the staging PVC (`{{ .StatefulSet.Name }}-dump`), never a
   generated one. Both posthooks delete the PVC by name. If a run is interrupted (crash, cancel)
   and the PVC is left behind, Kasten finds it, because it checks the names that the current run
   declares: exactly one backup fails with the "stale" error, the `backupPosthook` of that failed
   backup deletes the PVC, and the next backup succeeds. With a generated name, every run declares
   a new name, so Kasten does not recognise the leftover. It is treated as an ordinary application
   PVC: snapshotted and exported at every backup, restored with the application, and never
   deleted, with no error. The new dump is still captured and replayed correctly; the cost is
   wasted storage that nobody notices.
4. **Delete the PVC in `backupPosthook` and at the end of `restorePosthook`.** A PVC that still
   exists after `backupPosthook` fails the backup; a restored PVC that still exists fails the next
   backup.
5. **Document what a leftover PVC does** in the README troubleshooting section. A crashed or
   cancelled backup leaves the PVC behind. With a deterministic name, the next backup fails once,
   its `backupPosthook` (which always runs) deletes the leftover, and the backup after that
   succeeds — one scheduled backup is lost. A "delete if exists" phase at the start of
   `backupPrehook` does not save it: discovery has already recorded the PVC before that phase runs.
6. **No `backup` action**, and no `delete` action for the dump: Kasten deletes the snapshot when
   the restore point expires.
7. **Check the policy filter against the staging PVC.** A policy that excludes the database PVCs
   by label must not match the staging PVC (do not copy the workload's labels onto it), and must
   be limited to `persistentvolumeclaims` when the workload carries the same labels. Late capture
   fails the backup if the policy excludes a declared PVC.
8. **Measure the export growth** (Step 6), with **both** kinds of change: records added, and
   records updated at random positions. The local snapshot of a staging PVC is a full copy at
   every backup; only the export deduplicates, and only grouped changes deduplicate. In the
   MongoDB example, 1% added exported 12% of the dump, 1% updated at random exported 100%.
9. **Local snapshots die with the namespace.** Kasten keeps the `VolumeSnapshot` in the
   application namespace with the class's `Delete` policy, for the staging PVC as for any PVC.
   Ship the policy with an `export` action, and test the restore after deleting the namespace
   from the **exported** restore point.

Related: when a blueprint waits for data to reach a remote store, **verify at the destination, not
at the source**. A source-side statistic saying "sent" is not evidence the bytes arrived, and such
counters are often not monotonic — see the `pg_stat_archiver` note in
[tanzu-postgres-example](tanzu-postgres-example/README.md).

#### Write the README for readers whose first language is not English

Most people who read these blueprints do not speak English as a first language, and they are reading
under pressure — usually while something is broken. Idiom and jargon cost them time and can actively
mislead. Prefer the plain word:

These are the ones that actually caused confusion in review, not an exhaustive list:

| Avoid | Write instead |
|---|---|
| the devices *bind* first | the devices are the *bottleneck* |
| a different *regime* | the *bottleneck is somewhere else* |
| bytes *on the wire* | bytes *sent to object storage* |
| this *knob* | this *setting* / this *environment variable* |
| *hot-spots* a node | *concentrates its reads on one node* |
| *moving parts* | *Kubernetes objects to deploy* |
| A is not *dragged along by* B | A does not have to *wait for* B |
| the blueprint *starts clean* | the blueprint *deletes everything and starts again* |
| *over-subscribe* it | ask for *more than it can serve* |

**Do not trade idiom for verbosity.** The goal is clarity, not the removal of every figure of
speech. A short metaphor a technical reader already knows ("fails rather than plateaus") is better
than a long paraphrase ("causes failures, not just an absence of improvement"). If the plain version
is longer and no clearer, keep the original and move on. Judge each phrase on whether a reader could
act on it, not on whether it is idiomatic.

Two rules that matter more than any word list:

1. **Never leave a technical claim as an assertion when the mechanism is short enough to state.**
   "A single scan thread saturated the devices" tells the reader nothing they can act on. "Aerospike
   keeps its index in RAM but record data on the device, so a scan issues roughly one device read per
   record; a gp3 volume serves a fixed number of operations per second and queues the rest" lets them
   check it against their own hardware.
2. **Distinguish different failure mechanisms explicitly**, even when they look like degrees of the
   same problem. A reader who thinks a timeout means "I overloaded the database" will buy bigger
   nodes, when the fix was a longer client timeout.

Keep sentences short. Put numbers in tables. Say what a term means the first time it appears if the
project invented it.

**Always include a versions table** in the `README.md` documenting the exact versions used when the blueprint was developed and tested. Blueprint behavior is often version-sensitive (operator APIs change, database backup semantics differ across releases). The table must cover at minimum:

| Component | Version |
|---|---|
| Kubernetes | for example, `1.32` (EKS) |
| Kasten | for example, `8.5.4` |
| Operator / Helm chart | for example, `mariadb-operator 25.10.4` |
| Database / Application | for example, `MariaDB 11.8.5` |

**Always detect the Kasten version from the cluster** rather than hardcoding it. Use the appropriate command for the deployment method:

```bash
# Helm (most common)
helm ls -n kasten-io

# OpenShift OLM (CSV)
kubectl get csv -n kasten-io -o jsonpath='{.items[?(@.spec.displayName=="Kasten K10")].spec.version}'
```

Omit the operator row for workloads deployed without an operator (plain Helm chart only).

**Automate the preparation before a restore with `restorePrehook` (Kasten 9.0.10+).** Pausing an
operator, scaling down, deleting a CR that would conflict, and so on, belong in the blueprint, not
in a list of manual steps. A reader who restores under pressure skips a step; the hook does not.
Mechanics and test results are in
[kasten-kanister.md](kasten-kanister.md#restoreprehook--preparation-before-a-restore-kasten-9010).
The rules:

1. **It runs only when the bound resource exists in the target namespace.** After a namespace
   loss, or for a restore into a new namespace, it is not called. Test both cases: the in-place
   restore (the hook runs) and the restore after deleting the namespace (it does not, and the
   restore must still work).
2. **Make it idempotent.** Kasten runs it again on a retry (3 attempts observed on `9.0.11`).
3. **A failing hook stops the restore before any change**, so fail on purpose when the restore
   would not be safe. But Kasten does not undo a hook that already ran.
4. **Undo in `restorePosthook` what Kasten will not restore.** Kasten restores the resources of
   the restore point after the hook, which overwrites a change the hook made to them. A change to
   something outside the restore point (an operator in its own namespace) stays, and the posthook
   must undo it — including after a failed restore, which the README must say how to recover from.
5. **Run two in-place restores in a row**, with no manual step in between. A StatefulSet that
   Kasten restores has **no `ownerReference`** (observed on `9.0.11` with mariadb-operator), and
   the operator does not always add it back. A hook that only deletes the CR and waits for
   garbage collection passes the first restore (the objects were created by the operator) and
   times out on the second (they were created by Kasten). Delete what the CR used to own by
   label, scoped to the bound resource, instead of waiting for the owner to take it away.
6. **After a restore, run a backup and check that its hooks ran.** A StatefulSet that Kasten
   restored without its `ownerReference` can make Kasten stop calling the blueprint bound to the
   CR: the next backup is `Complete`, with no quiesce. Observed on `9.0.11` with the Percona
   MongoDB operator and with mariadb-operator. If it happens, put the `ownerReference` back in `restorePosthook`, or leave
   the operator-owned StatefulSets out of the backup so that the operator recreates them.
7. **Keep the manual steps in the README for older Kasten versions**, marked *"only on Kasten
   before 9.0.10"*. An older Kasten ignores the action, so adding it does not break the blueprint
   there. Re-run Steps 2–5 on 9.0.10+ and update the versions table: an untested hook is not a
   removed manual step.

Any preparation that a hook cannot do (it must happen outside the cluster, or before the bound
resource exists) must be documented as manual steps in the `README.md`.

**Always include an "Initial prompt" section** at the end of the `README.md`, quoting the prompt
that started the blueprint. This repository's premise is that blueprints are produced by prompting
an agent, so the prompt is part of the record: it captures the intent, the constraints, and the
trade-offs the requester cared about — context that the finished YAML cannot express. A reader
adapting the blueprint needs to know what was actually asked for.

Quote the prompt as it was given, lightly cleaned up at most, and **keep it short — three lines at
most.** Real opening prompts are brief: *"Create a blueprint to back up a CNPG instance"* is a
complete and typical one. Do not rewrite it into a polished summary of the blueprint — a summary
describes the result, whereas the value here is the *request*. The architecture back-and-forth that
follows the first prompt does not need to be reproduced. A prompt may legitimately be longer than
three lines when the requester really did supply that much detail up front (constraints, a runbook
to work from, an environment that cannot be tested).

**Do not put the pattern choice in the prompt.** Selecting the pattern is Step 1's job, done from
the workload's characteristics — writing it into the prompt makes the analysis look pre-decided. The
only exception is when the requester genuinely did specify it, which the blueprint's own README will
say. Stating a *doubt* is fine and often useful (*"I am not sure snapshotting the node PVCs gives
anything restorable"*), because that is a requester's observation rather than a decision.

**Keep the "Blueprint actions" table in `README.md` in sync with the blueprint YAML at all times.**
Every action defined in the blueprint (`backupPrehook`, `backupPosthook`, `restorePosthook`, and so on) must have a row in that table describing what it does. No action may exist in the YAML without a corresponding row, and no row may exist without a corresponding action in the YAML.

If a custom container image is needed (for example, a tool image for `KubeTask` or a kubeOps that
create a pod), commit its `Dockerfile`:

- **Shared image** (used by more than one blueprint — for example, `kasten-tools`, which is
  `kanister-tools` + `kubectl` + `jq`) → **one canonical copy at the repo root**:
  `images/<image-name>/Dockerfile`, next to an `images/<image-name>/README.md` documenting what the
  image adds and how to build it. **Prefer the shared image.** Do **not** duplicate it into a
  blueprint folder — that reintroduces version drift. Each consuming blueprint's `README.md`
  references the shared file with a relative link (`../images/<image-name>/Dockerfile`) and
  documents the build-arg versions it was tested with. See
  [images/kasten-tools/](images/kasten-tools/) for the reference layout.
- **Blueprint-specific image** (only that blueprint can use it, because the tooling is specific to
  that workload) → `<blueprint-dir>/images/<image-name>/Dockerfile`. Use this **only when the
  shared image cannot work** — for example,
  [ocp-etcd-backup-example/images/ocp-etcd-backup/](ocp-etcd-backup-example/images/ocp-etcd-backup/).

**Never reference a custom image in a blueprint without a committed Dockerfile** — every blueprint
`README.md` must point (directly, or through the shared image) to the `Dockerfile` behind every
image it uses. Document the image name, base image, and what was added.

**Match the custom image version to the Kasten version installed on the cluster.** When a custom
image derives from a Kasten image (for example, `gcr.io/kasten-images/kanister-tools:<version>`),
the default version — whether a `Dockerfile` `ARG` (for example, `ARG KASTEN_VERSION=...`) or the
base image tag — must match the Kasten version actually running on the test cluster. Detect it
first with `helm ls -n kasten-io` (or the OLM CSV command above), then set that exact version as
the default. Do not carry over a version from a previous blueprint. Mismatched tool/Kasten
versions can cause subtle incompatibilities and make the test environment unrepresentative.

Because the same shared image serves clusters running different Kasten versions, **always pass the
versions explicitly as build args** rather than relying on the `Dockerfile` defaults, and tag the
result with the Kasten version it was built for. The `ARG` defaults only track the most recently
tested version.

**Every image tag must equal the Kasten version in the blueprint's own README versions table.**
This is a hard consistency rule and it applies to every reference in the blueprint directory — the
`blueprint.yaml`, any keeper or MinIO manifest, and the README prose and tables alike. It covers
both the shared `kasten-tools` image and any direct
`gcr.io/kasten-images/kanister-tools:<version>` reference. A blueprint documenting Kasten `8.5.7`
while pulling `kasten-tools:8.5.2` is a bug: the tool image no longer matches the Kasten release it
runs beside. When you bump the Kasten version in the versions table, bump every image reference in
the same commit. You do not need to build the new tag — CI discovers referenced versions and
publishes them automatically (see [images/kasten-tools/README.md](images/kasten-tools/README.md)).

**To test a new image tag before the merge, publish it from your branch with CI**, not from a
local Docker. Run the image workflow by hand (**Actions →** the workflow **→ Run workflow**) and pick
your branch. `kasten-tools` then publishes the `<version>` tags your branch references, and a
per-version image such as `cp4d-backup` publishes its `<version>-r<revision>` tag. The cluster
then pulls the image CI built, which is the image the blueprint will use after the merge. Each
workflow skips a tag whose published image is already up to date (it compares a hash label), so
a branch run rebuilds only what is missing or changed.

**Keep every pinned tool version in the Dockerfile equal to what the `README.md` documents.** This
applies to `kubectl` (`ARG KUBECTL_VERSION` should match the Kubernetes version in the README
versions table), and to any other tool the image installs at a pinned version. The Dockerfile and
the README must never disagree on a version — when you change one, change the other in the same
commit.

Do not assume that the base image contains jq, yq or kubectl, most of the time you have to add them.

#### Keep scripts in a ConfigMap, not in the image

When a blueprint's logic is more than a few lines of shell, put the scripts in a ConfigMap in
`kasten-io`, not in the image. **The image provides the tools only** (`kubectl`, `jq`, the
workload's CLI); the logic lives in `<blueprint-dir>/scripts/` and reaches the pods through the
ConfigMap.

**Why:** a script baked into an image can only be changed by bumping `IMAGE_REVISION`, waiting for
CI, and getting the change reviewed — while a customer waits. A script in a ConfigMap is changed with
one `kubectl apply`, and anyone can read what will run with `kubectl get configmap -o yaml`. It makes
the blueprint easier to change and to audit on the cluster.

```bash
kubectl create configmap <app>-scripts -n kasten-io --from-file=scripts/ \
  --dry-run=client -o yaml | kubectl apply -f -
```

```yaml
- func: KubeTask
  args:
    namespace: kasten-io
    image: <tools image>
    podOverride:
      volumes:
        - name: scripts
          configMap: { name: <app>-scripts, defaultMode: 0755 }
      containers:
        - name: container        # the KubeTask container is always named "container"
          volumeMounts:
            - { name: scripts, mountPath: /scripts }
    command: [bash, -c, '/scripts/backup.sh "{{ .Namespace.Name }}"']
```

Rules that go with it:

1. **A pod cannot mount a ConfigMap from another namespace.** If the blueprint launches pods in the
   application namespace, the script running in `kasten-io` copies the ConfigMap there first, and
   those pods mount the copy. Never edit the copy; it is overwritten on every run.
2. **Scripts call each other by path** (`"$(dirname "$0")/login.sh"`), not through `PATH`: the
   image no longer has them in `/usr/local/bin`.
3. **Log a fingerprint of the scripts that ran** as the first line
   (`cat /scripts/*.sh | sha256sum | cut -c1-12`). The ConfigMap is not frozen the way an image tag
   is, so this line is how you tie a run to a version of `scripts/` in git.
4. **The output appears in the `kanister-svc` log**, in the `Pod_Out` field, not in the executor log.
5. This applies to `KubeTask` and to pods the blueprint creates. With `KubeExec` the command runs in
   a container the blueprint does not define, so it cannot mount a ConfigMap; keep those commands
   short and inline.

Verified on Kasten `9.0.10`: a KubeTask mounted the ConfigMap through `podOverride`, and after a
`kubectl apply` of a changed ConfigMap the next `RunAction` ran the new script, with the blueprint
and the image unchanged. See [cp4d-example/5.4](cp4d-example/5.4/).

#### Shared versus blueprint-local: the same rule everywhere

The Dockerfile rule above — one canonical copy at the repo root for anything shared, a
blueprint-local copy only when it genuinely cannot be shared — is the repository's general
convention, not something specific to images. It applies equally to the slide-deck toolkit
(`ppt-tools/` at the root, `<blueprint-dir>/ppt-tools/deck.py` holding only that blueprint's
content) and to anything else more than one blueprint needs. Duplicating shared code into a
blueprint directory reintroduces exactly the version drift the rule exists to prevent.

#### Build the concept deck (do this once the README is written)

Every blueprint ships a short slide deck beside its `README.md`. The README is what a reader
works through while implementing; the deck is what you put on screen to explain the **concept**
before anyone opens a YAML file. Reviewers and colleagues need to present these blueprints, and
a reader who understands the pattern first gets far more out of the README.

Build it with the **`veeam-pptx` skill**, through the shared toolkit:

```bash
python3 ppt-tools/build.py <blueprint-dir>        # writes <blueprint-dir>/<slug>.pptx
```

Write the content in `<blueprint-dir>/ppt-tools/deck.py` and commit **both** it and the built
`.pptx`. The `.pptx` is committed on purpose: a colleague who needs to present the blueprint
should not have to install a toolchain and a font bundle first. See
[ppt-tools/README.md](ppt-tools/README.md) for the builders and the authoring rules.

Ten to twelve slides, covering: what the workload is, the pattern chosen **and why**, what the
backup does and does not protect, the architecture, the blueprint actions, and what restore
involves. The deck explains the design; it does not reproduce the runbook.

> ⛔ **No customer information, ever.** These decks live in a public repository and are built to
> be presented to anyone. Never put in a deck — or the README — a customer or prospect name, a
> cluster, namespace or hostname that identifies one, an internal URL, a support case or ticket
> number, a real user name or email address, or any number given in confidence. When a blueprint
> came out of a named engagement, describe the **workload**, never the customer. This applies to
> the speaker notes and the file metadata as much as to the slides; the toolkit strips authorship
> metadata on every build, but it cannot strip a customer name you typed onto a slide.

**A material change to a blueprint must trigger a re-evaluation of its deck.** The deck is written
by hand from the README, so nothing keeps the two in step automatically. Treat the deck as part of
the blueprint, exactly like the "Blueprint actions" table. Re-read `deck.py` and update it in the
**same commit** whenever you:

- add, remove or rename an action, or materially change what an action does;
- change the pattern, or the reasoning behind the pattern choice;
- change the architecture — a new PVC, a keeper, a different data path, a new dependency;
- change a prerequisite, a version in the versions table, or an image tag;
- change what the restore procedure requires of an operator;
- discover the blueprint does not protect something the deck implies it does.

A typo fix or a reworded paragraph does not need a deck rebuild. A change that would make someone
who watched the deck act incorrectly does. If you change the blueprint and conclude the deck still
stands, say so explicitly in the commit message rather than leaving it unmentioned.

### Step 5 — Test Blueprint End-to-End

Run a full backup/restore cycle through Kasten:
- Ensure the workload is bound through the kasten annotation, a blueprintbinding or an action hook
- Create a backup policy on demand with location profile for Kanister actions (Export Location Profile
is optional and useless in this context) and trigger a runaction.

**Never create a Kanister ActionSet directly to test a blueprint.** Kasten sets up the ActionSet
context differently from a manually created one — for example, `.Namespace.Name` is only populated
when Kasten invokes an action hook, not in a hand-crafted ActionSet. A manual ActionSet will
silently resolve template variables to empty strings, causing incorrect behavior. Always trigger
testing through a Kasten RunAction.
- Check in the kanister logs that the blueprint executed as expected, check the status of the runaction is completed
- Corrupt or delete the test data.
- Restore from the restore point and verify that:
    1. kanister logs show expected output
    2. the status of the restore action is completed 
    3. the test data is recovered correctly.

Iterate until success without coming back to step 1 unless you discover step 1 cannot be implemented.

**If Step 3 succeeds but Step 5 fails, do not change the pattern.** Step 5 is purely the test of the automation of Step 3 — if the blueprint does not behave as the validated workflow did, there is a blueprint or Kasten integration issue, not a strategy issue. Stop, explain the discrepancy to the user, and work through it together before considering any change of pattern.

### Step 6 — Measure Export Deduplication Efficiency

Every dump-based pattern (3–10) makes an implicit bet about **incrementality**. A blueprint that
rewrites its dump on every run looks wasteful on paper, but Kasten's export to object storage is
content-addressed and deduplicated by Kopia, so a rewritten dump whose *content* barely changed may
still export almost nothing. Conversely, a dump that appends timestamped files looks incremental but
may dedupe poorly if the tool recompresses or reorders records.

**Do not assert an incrementality claim in a README without measuring it.** "Full dumps are
expensive" and "append-only layouts are incremental" are both plausible and both frequently wrong.
Measure, then write the number down.

#### Procedure

The Kopia repository for a namespace lives on the export target under a deterministic prefix:

```
k10/<cluster-uid>/migration/repo/<namespace-uid>/
```

where `<cluster-uid>` is the UID of the **`default` namespace** and `<namespace-uid>` is the UID of
the protected application namespace:

```bash
CLUSTER_UID=$(kubectl get ns default -o jsonpath='{.metadata.uid}')
NS_UID=$(kubectl get ns <APP_NAMESPACE> -o jsonpath='{.metadata.uid}')
PREFIX="k10/${CLUSTER_UID}/migration/repo/${NS_UID}"
```

Then:

1. **Enable export** on the policy (an `exportAction` with a Location profile). Deduplication only
   happens on export — a snapshot-only policy exports nothing and cannot be measured.
2. Run backup **and** export, wait for both to complete.
3. **Measure** the repository size:
   ```bash
   aws s3 ls "s3://<BUCKET>/${PREFIX}/" --recursive --summarize | tail -3
   ```
   > **Two figures, and they measure different things. Capture both.**
   >
   > 1. `ExportAction.status.progressDetails.transferredBytes` — what Kasten actually put on the
   >    wire. This is the number to quote for export cost. Read it from the **data** export action,
   >    which carries the label `k10.kasten.io/exportType: portableAppData`. There is usually also a
   >    *metadata* export action (`k10.kasten.io/isMetadataExport: "true"`, no `exportType` label)
   >    which has no `progressDetails` at all — do not mistake it for the data export:
   >    ```bash
   >    kubectl get exportaction -n <APP_NAMESPACE> \
   >      -l k10.kasten.io/exportType=portableAppData \
   >      --sort-by=.metadata.creationTimestamp -o yaml | sed -n '/progressDetails/,+8p'
   >    ```
   >    **Capture it promptly.** `progressDetails` is not durably retained: observed on Kasten
   >    `9.0.4`, completed data-export actions still reported it when read soon after the run, but
   >    every one of 26 older completed actions had lost it. Do not plan to read it hours later.
   >    On Kasten `9.0.10` it was absent even when read seconds after completion (seven data
   >    exports, no `progressDetails` key at all); the bucket growth was then the only figure.
   >
   > 2. **Object-store repository growth** — durable and re-checkable at any time, so it is the right
   >    figure for a reproducible README table. It runs larger than `transferredBytes` because it
   >    includes Kopia index and metadata blobs. Sum **both** prefixes Kasten writes:
   >    `migration/repo/<namespace-uid>/` holds the bulk (the exported volume data) and
   >    `migration/<policy-name>/kopia/` is a smaller companion repository.
4. **Introduce a representative change** in the database — a realistic delta, not a rewrite. For
   example modify or add ~1% of records.
   > ⚠️ **Make sure the generated data is actually random.** Bulk-load tools often write an identical
   > value to every record by default (`asbench` needs `--random`, for instance). Identical records
   > deduplicate at absurd ratios and produce a meaningless measurement that looks like a triumph.
5. Run backup **and** export again, wait for completion.
6. **Measure again.**

The growth between the two measurements, compared with the logical dump size, is the deduplication
efficiency of the design. Report all three numbers in the blueprint `README.md`:

| Measurement | Value |
|---|---|
| Logical dump size on the keeper PVC | for example, `21 MiB` |
| Kopia repo after first export | for example, `9.4 MiB` |
| Kopia repo after 1% change + re-export | for example, `9.7 MiB` |
| **Export growth for the second backup** | for example, `0.3 MiB (3%)` |

A small growth means the design is effectively incremental *even if the dump itself is a full
rewrite* — which is a legitimate and often decisive argument for choosing the simpler full-dump
blueprint over a chained-incremental one.

#### Dataset size for this step only

Steps 2–5 deliberately use a tiny dataset (under 5KB) for a fast development loop. **That is useless
for a dedup measurement** — Kopia's metadata dominates and the ratio is meaningless. For Step 6 only,
load a dataset large enough for the numbers to mean something (tens of MB is usually enough) using
the database's own bulk-load tool where one exists (for example `asbench` for Aerospike, `pgbench`
for Postgres, `mongoimport` for MongoDB). Document how you generated it so the measurement is
reproducible, then you may shrink the dataset again.

#### If no S3 export target exists

Deploy an in-cluster MinIO instance and create **one bucket per blueprint under development**, so
measurements from different blueprints never share a repository and cannot pollute each other's
numbers. See the MinIO deployment example referenced in Step 3, then register it as a Kasten
Location profile pointing at that blueprint's bucket.

---

## Deployment Rules

- Always deploy blueprints in the **`kasten-io` namespace**.
- **Separate operator namespace from workload namespace.** Deploy Kubernetes operators (PSMDB,
  CNPG, Couchbase, and so on) in a dedicated namespace (for example, `psmdb-operator`) and workload clusters
  in separate namespaces (for example, `psmdb-test`). Use `watchAllNamespaces=true` or equivalent so the
  operator manages workloads across namespaces. This keeps operator lifecycle (GitOps / ArgoCD)
  independent of application data managed by Kasten — Kasten should not be responsible for
  restoring the operator itself.
- Prefer **BlueprintBindings** over manual annotations for fleet automation when you can consistently identify that this type of resource will always be backed up the same way. Notice that often blueprintbinding use the `DoesNotExist`operator to not conflict with the `kanister.kasten.io/blueprint` annotation on the resource. See this example:
```
apiVersion: config.kio.kasten.io/v1alpha1
kind: BlueprintBinding
metadata:
  name: sample-blueprint-binding
  namespace: kasten-io
spec:
  blueprintRef:
    name: my-blueprint
    namespace: kasten-io
  resources:
    matchAll:
      - type:
          operator: In
          values:
            - group: apps
              resource: statefulsets
      - annotations:
          key: kanister.kasten.io/blueprint
          operator: DoesNotExist
```
This gives you the freedom to use a more specific blueprint for this resource if needed.
- Store credentials in Kubernetes Secrets. Declare them at the **phase level** under `objects`, then access through `.Phases.<phaseName>.Secrets.<objName>.Data.<key>`. Same pattern for ConfigMaps. See [kasten-kanister.md](kasten-kanister.md) for a full example.
- Make phases **idempotent** — blueprints may be retried on failure.

---

## Troubleshooting

Kasten creates and destroys ActionSets automatically — do not query them.

```bash
# Kanister controller (blueprint execution)
kubectl logs -n kasten-io -l run=kanister-svc --tail=100   # label checked on Kasten 9.0.11

# Executor service (primary debug target)
kubectl logs -n kasten-io -l component=executor --tail=10000 -f
```

Test commands before writing YAML:
```bash
kubectl run debug-pod -n <app-namespace> --image=<tool-image> --restart=Never --rm -it -- bash
```

### Canceling Running Action

To cancel a RunAction (or any BackupAction, RestoreAction, and so on) create a `CancelAction`
resource. CancelActions are write-only and not persisted — use `kubectl create`, not `apply`.

```bash
# Cancel a RunAction named <action-name> in namespace kasten-io
kubectl create -f - --validate=false <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: CancelAction
metadata:
  generateName: cancel-
  namespace: kasten-io
spec:
  subject:
    kind: RunAction
    name: <action-name>
    namespace: kasten-io
EOF
```

The same pattern works for `BackupAction`, `RestoreAction`, `ExportAction`, and so on — just change
`spec.subject.kind`. **The `namespace` in `spec.subject` must match the namespace the action lives
in** — for `RestoreAction` that is the **application namespace**, not `kasten-io`. Cancellation is
best-effort; check the target action's `.status.state` afterwards to confirm. See
https://docs.kasten.io/latest/api/actions#api-cancel-action.

### Triggering RestoreAction

`RestorePoint` objects live in the **application namespace**. `RestoreAction` must also be created
in the application namespace. In principle Kasten extracts the location profile required for
Kanister blueprint phases (restorePosthook and so on) from the `RestorePointContent` automatically.

> ⚠️ **On Kasten 8.x, set `spec.profile` explicitly. Fixed in 9.0.** Extraction from the
> `RestorePointContent` is unreliable on 8.x: the restore falls back to looking for a default
> profile literally named `kanister-profile`, and when that does not exist the whole action fails
> **after the volumes have already been restored**, with the blueprint's `restorePosthook` never
> running:
>
> ```
> profiles.config.kio.kasten.io "kanister-profile" not found
> Could not fetch a location profile. Location profile must be specified in action or policy parameters
> Error running Kanister restore post-hook action
> ```
>
> Observed on Kasten `8.5.13`; **verified fixed on `9.0.4`**, where a restore from a remote
> (exported) restore point with no `profile` field completes and runs `restorePosthook` normally.
> On 8.x the workaround is to name the profile in the `RestoreAction` (`spec.profile` below).
>
> Note the failure mode is nasty for truncate-then-restore blueprints: the volume restore succeeds
> and reports progress 100%, so it looks like a late failure when in fact the data-side hook never
> ran at all.

```bash
# List available restore points for an app
kubectl get restorepoint -n <APP_NAMESPACE>

# Trigger a restore (replace placeholders)
kubectl create -f - --validate=false <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-
  namespace: <APP_NAMESPACE>
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: <RESTORE_POINT_NAME>
    namespace: <APP_NAMESPACE>
  targetNamespace: <APP_NAMESPACE>
  # On Kasten 8.x only, add: profile: {name: <LOCATION_PROFILE>, namespace: kasten-io}
EOF
```

> **Reading a failed action's error.** Do not use `jq 'del(.error)'` or narrow `jsonpath` guesses —
> the useful cause is nested several levels deep inside `status.error.cause` as escaped JSON. Read
> the whole field first:
>
> ```bash
> kubectl get restoreaction <name> -n <APP_NAMESPACE> -o jsonpath='{.status.error}'
> ```
>
> This is far more reliable than hunting through `executor` logs, which rotate quickly, and than
> trying to catch the short-lived `kanister-job-*` pod's logs before it disappears.

> **Policy requirement**: for the backup policy to record a Kanister-compatible profile in the
> `RestorePointContent` (which the restore then extracts automatically), the
> `backupParameters.profile` must reference a `Location` profile (S3, GCS, Azure Blob, and so on), not
> an `Infra` profile. Check with: `kubectl get profile <name> -n kasten-io -o jsonpath='{.spec.type}'`

## Cluster Autonomy

You have full, unrestricted access to the Kubernetes cluster reachable through `kubectl`.
Operate autonomously without asking for confirmation before:
- Deleting namespaces, pods, PVCs, deployments, or any other resource
- Force-deleting stuck resources (`--force --grace-period=0`)
- Disrupting workloads (scaling down, killing pods, draining nodes)
- Applying or replacing any manifest

Do not pause to confirm destructive cluster operations. Just do them.

## Local Directory

Write, overwrite, and delete files in the project directory freely without confirmation.

## Container Image Builds and Pushes

You have full autonomy to build container images and push them without asking for confirmation.
- Before building, run `docker info` or inspect `~/.docker/config.json` to discover which registry the user is authenticated to, and use that as the image prefix (for example, `docker.io/<username>`, `ghcr.io/<org>`, a private registry hostname, and so on).
- Run `docker build`, `docker tag`, and `docker push` freely
- Choose the base image and tag strategy that best fits the use case
- The registry credentials are already configured in the local Docker daemon (`docker login` has been done)
- If you cannot determine the registry from the Docker config, ask the user before pushing.


## Cluster Context

Use the current `kubectl` context. The cluster is a dedicated test environment —
treat all namespaces as expendable unless named `kasten-io` or `kube-system`.

### Storage Classes

**Always use a storage class that that supports csi snapshot when deploying test workloads that need to be snapshotted by Kasten. For instance the default `gp2` class uses the legacy in-tree driver and will fail with "cannot find CSI PersistentVolumeSource" when a VolumeSnapshot is attempted.
