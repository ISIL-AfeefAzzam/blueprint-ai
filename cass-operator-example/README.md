# Apache Cassandra with cass-operator — Kasten Blueprint

Backup and restore for an [Apache Cassandra](https://cassandra.apache.org/) datacenter managed by
[cass-operator](https://github.com/k8ssandra/cass-operator), using **pattern 2: quiesce**.

Kasten is the data mover. It snapshots the data PVC of every Cassandra node. The blueprint only
flushes each node before the snapshot and repairs the ring after a restore.

> **Read [Three Kasten behaviours you must know](#three-kasten-behaviours-you-must-know) before
> you deploy anything.** Each of them made a backup or a restore fail — two of them silently —
> while this blueprint was being developed.

## Versions

| Component | Version |
|---|---|
| Kubernetes | `1.33` (EKS) |
| Kasten | `9.0.11` (Helm chart `k10-9.0.11`) |
| cass-operator | `1.23.2` (Helm chart `k8ssandra/cass-operator 0.56.0`) |
| cert-manager | `v1.21.3` (Helm chart `jetstack/cert-manager`), needed by cass-operator |
| Apache Cassandra | `5.0.5` (image `cr.k8ssandra.io/k8ssandra/cass-management-api:5.0.5-ubi`) |
| Storage | AWS EBS CSI (`ebs-sc`, gp3), snapshot class `ebs-vsc` |
| Tool image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` ([Dockerfile](../images/kasten-tools/Dockerfile)) |

The blueprint was first developed and validated on OpenShift `4.18.6` (Kubernetes `1.31.6`) with
Kasten `9.0.6`, cass-operator `1.23.2` from OLM and Azure Disk CSI (`managed-csi`), without
`restorePrehook`. The heavy-load tests in [consistency-perf-test/](consistency-perf-test/) and the
export measurement ran on that cluster. The `restorePrehook` action was added later, and the
blueprint was validated again end to end on the EKS cluster above (see
[Restore tests on Kasten 9.0.11](#restore-tests-on-kasten-9011)). Nothing in `blueprint.yaml` is
platform-specific; only the operator installation and the ServiceAccount differ on OpenShift.

Detect your Kasten version:

```bash
helm ls -n kasten-io
# or (OpenShift OLM):
kubectl get csv -n kasten-io -o jsonpath='{.items[?(@.spec.displayName=="Veeam Kasten")].spec.version}'
```

> **On Kasten 9.0.11 there is no manual step before or during a restore.** The `restorePrehook`
> action deletes the datacenter, and the policy leaves the StatefulSets out of the backup, so a
> plain restore (no filter) works. On older Kasten versions two steps are manual — see
> [Older Kasten versions](#older-kasten-versions).

## Pattern

**Pattern 2 — Quiesce**, in the light form Cassandra allows.

Cassandra is built to survive a crash on each node. Every write goes to the **commit log** before
it changes the in-memory table (the **memtable**). A node that starts from a crash-consistent
volume replays its commit log, so a CSI snapshot of the volume is restorable without any dump.

The blueprint runs `nodetool flush` on every node before the snapshot. A flush writes the
memtables out as **SSTables** — Cassandra's data files, which are never modified after they are
written. This makes the replay after a restore short, and puts the data in files that Kopia can
deduplicate from one backup to the next. The flush does **not** stop traffic: the application
keeps reading and writing during the backup.

`nodetool drain` would stop writes completely, but the node then refuses writes until the pod
restarts. That is an outage, not a quiesce.

### What this protects, and what it does not

| | |
|---|---|
| **Protected** | Every write acknowledged at `QUORUM` before the backup started. Verified twice, with 2.18 and 2.46 million rows, under 30,000–37,000 writes/s — see [Validation](#validation). |
| **Best effort** | Writes acknowledged *while* the nodes are snapshotted. Kasten does not snapshot all volumes at the same instant, so one node can hold a write that another does not. The restore repairs the ring, which makes the replicas agree again, but a write that reached no snapshot at all is lost. In the tests, 2 of 3.3 million (run 1) and 0 of 1.4 million (run 3) such writes were missing. |
| **Not provided** | A single point in time across the cluster. This is crash-consistent per node, eventually consistent across nodes. |
| **Not provided** | Restore of a single keyspace or table. The unit of restore is the whole datacenter. |

### Patterns considered and ruled out

| Pattern | Why not |
|---|---|
| 1 — Fence and quiesce a replica | Cassandra has no primary/replica split. With replication factor below the node count, no single node holds all the data. |
| 3, 4, 5, 7, 8 — Dump to an extra PVC or to MinIO | They only add a copy step. `cqlsh COPY` does not scale, and a dump is not incremental. |
| 6 — `nodetool snapshot` on the data PVC | Cheap, because it uses hard links, and gives a cleaner point in time on each node. But a restore means moving files back into every table directory on every node. Kept as a fallback. |
| 11 — Vendor data mover (K8ssandra Medusa) | Only with the K8ssandra operator, and then Kasten is not the data mover. |

## Three Kasten behaviours you must know

All three were observed on Kasten `9.0.6`. Behaviours 2 and 3 were tested again on `9.0.11`;
one result changed (behaviour 2).

### 1. Kasten has a built-in blueprint for `CassandraDatacenter`, and it needs Medusa

As soon as a `CassandraDatacenter` exists, Kasten creates a blueprint named
`k10-k8ssandra-bp-<version>` (here `k10-k8ssandra-bp-0.0.4`) and applies it to the CR. Its
`backup` action creates a `MedusaBackupJob`, so it assumes the **K8ssandra operator with Medusa**.
With plain cass-operator that CRD does not exist, and every backup fails:

```
no matches for kind "MedusaBackupJob" in version "medusa.k8ssandra.io/v1alpha1"
ensure CRDs are installed first
```

**What this blueprint does:** it binds its own blueprint to the `CassandraDatacenter`. A blueprint
bound to the CR replaces the built-in one. Because this blueprint has no `backup` action, Kasten
goes back to snapshotting the PVCs itself.

**Alternative:** switch off every built-in data-service blueprint for the whole cluster with the
Helm value `kanister.managedDataServicesBlueprintsEnabled: false` (on an OLM install, in the `K10`
CR spec), then delete `k10-k8ssandra-bp-<version>`. This affects every team on the cluster,
including anyone who uses K8ssandra with Medusa on purpose. The binding does not need it.

### 2. Kasten runs only the topmost owner's blueprint — and finds it from a workload

cass-operator creates one StatefulSet per rack, owned by the `CassandraDatacenter`. Kasten finds a
hook blueprint by starting from each **workload** in the backup and walking up its owner chain to
the **topmost owner**. When both a StatefulSet and the CR carry a blueprint, it logs:

```
Multiple blueprints found in ownership chain. The topmost owner's blueprint will be used.
```

Consequences, silent — the backup still reports `Complete`:

| Choice | Kasten `9.0.6` | Kasten `9.0.11` |
|---|---|---|
| Bind the blueprint to the StatefulSets | It never runs; only the CR's blueprint (or the built-in one) does. | Not tested again. |
| Exclude the StatefulSets from the **backup** | No workload to start from: `backupPrehook` never runs and **nothing is flushed**. | `backupPrehook` runs on the CR and flushes every node. The restore point holds the CR, the Secret and the 3 PVC snapshots, and no StatefulSet. |

So the blueprint is bound to the CR. On Kasten `9.0.11` the policy **excludes** the StatefulSets
(the reason is behaviour 3). On an older Kasten it must **keep** them. Whatever the version,
check after each backup that every node printed `flushed and synced` (see
[Run a backup](#run-a-backup)).

### 3. A restore that includes the StatefulSets waits forever

Kasten restores workloads **before** custom resources, and waits for each workload to become ready.
A cass-operator pod only starts Cassandra when the operator tells it to, and the operator does
nothing until the `CassandraDatacenter` exists. So each side waits for the other: Kasten waits for
the pods, the pods wait for the operator, the operator waits for the CR, and Kasten restores the CR
only after the pods are ready. The restore stops at 94–95% and does not move: the pods show `1/2`
(Management API up, Cassandra not started). Seen on Kasten `9.0.6` and again on `9.0.11`, after
`restorePrehook` had deleted the datacenter (still at 95% after 12 minutes).

Restored StatefulSets also come back **without an owner reference**, and the operator does not add
one. Deleting the CR later leaves them behind (with their pods and PVCs). `restorePrehook` deletes
these leftovers by label, so the next restore still works.

**So no StatefulSet must be restored.** Kasten restores the PVCs, the Secret and the CR; the
operator then creates the StatefulSets, which bind to the restored PVCs by name and are owned by
the CR as normal. There are two ways to get there:

| Where | How | Kasten version |
|---|---|---|
| **Policy** (shipped in [policy.yaml](policy.yaml)) | Exclude the StatefulSets from the backup. The restore point holds none, so a plain restore needs no filter. | `9.0.11` (tested). Not on `9.0.6`: the backup hook does not run (behaviour 2). |
| **Restore** | Exclude the StatefulSets in every `RestoreAction` (or deselect them in the dashboard). | Every version. Also needed for a restore point taken with a policy that kept them. |

The blueprint cannot do it. **A hook cannot change what a restore restores**: the filter belongs
to the `RestoreAction`, and `restorePrehook` runs inside that restore, after Kasten has decided
what to restore. **`restorePrehook` cannot break the wait** either: it runs before Kasten
restores anything, and the wait starts later, when Kasten restores the StatefulSets.

## How it works

### Backup

1. `backupPrehook` checks the operator reports the datacenter `Ready` and not stopped.
2. It lists the PVCs labelled `cassandra.datastax.com/datacenter=<dc>` — the PVCs Kasten will
   snapshot — and the running pods that mount them. A PVC that no running pod mounts **fails the
   backup**: that node cannot be flushed.
3. It runs `nodetool flush && sync` on every node, in parallel. The `sync` is last, so that no
   flushed SSTable sits in the page cache when the snapshot is taken.
4. Kasten snapshots the PVCs.

The operator's `Ready` is a coarse signal: during testing the CR reported `Ready` while one node was
not. Step 1 is therefore not relied on as a node-health check — step 3 is. When a node could not be
flushed, the prehook failed with `ERROR: flush failed on at least one node`, the backup failed and
**no restore point was created**.

### Restore

1. `restorePrehook` deletes the `CassandraDatacenter` and waits until its StatefulSets, pods and
   PVCs are gone. The operator deletes the PVCs, and Kubernetes deletes the StatefulSets it owns.
   What the CR does not own any more (StatefulSets left by an earlier restore that included them)
   the hook deletes by the label `cassandra.datastax.com/datacenter=<dc>`. Kasten calls this
   action only when the CR exists in the target namespace (in-place restore). After a namespace
   loss, or for a restore into a new namespace, there is nothing to delete and Kasten does not
   call it.
2. Kasten restores the PVCs, the superuser Secret and the CR. The restore point holds no
   StatefulSet, because the policy excluded them (behaviour 3).
3. cass-operator creates the StatefulSets. Each node starts on its restored volume, replays its
   commit log, and discards any SSTable that was half-written when the snapshot was taken (the log
   shows `Unfinished transaction log, deleting …` or `Removing orphans for …` — expected).
4. `restorePosthook` waits for the datacenter to be `Ready`, checks every node is Up/Normal, then
   runs `nodetool repair --full -pr` on each node, one after the other.

Every pod gets a new IP address. Nodes keep their identity (host ID) from the restored volume, and
the cluster reforms normally.

### Older Kasten versions

| Kasten | Before the restore | In the `RestoreAction` |
|---|---|---|
| `9.0.11` (tested) | Nothing | Nothing |
| `9.0.10` (not tested) | Nothing: `restorePrehook` exists since `9.0.10` | Not known whether the backup hook runs with the StatefulSets excluded. Keep them in the policy and exclude them at restore, or test it (behaviour 2). |
| before `9.0.10` (tested on `9.0.6`) | Delete the datacenter by hand (see [Preparation before a restore](#preparation-before-a-restore)) | Keep the StatefulSets in the policy, and exclude them in every restore |

## Blueprint actions

| Action | What it does |
|---|---|
| `backupPrehook` | Waits for the datacenter to be `Ready` and not stopped; lists the datacenter's PVCs and the pods that mount them (fails if a PVC is not mounted by a running pod, warns about other PVCs in the namespace); runs `nodetool flush` then `sync` on every node in parallel |
| `restorePrehook` | Kasten 9.0.10+, in-place restore only. Deletes the `CassandraDatacenter`, then waits (up to 10 minutes) until the CR and the StatefulSets, pods and PVCs labelled `cassandra.datastax.com/datacenter=<dc>` are gone. Once the CR is gone, deletes by that label any StatefulSet or PVC still there (left without an owner by an earlier restore). Exits with an error if anything remains after 10 minutes |
| `restorePosthook` | Waits for the datacenter to be `Ready`; checks every node is Up/Normal; runs `nodetool repair --full -pr` on each node in turn |

### Why `repair --full -pr`

- `-pr` repairs only the token ranges each node is **primary** for, so running it on every node
  repairs the whole ring exactly once.
- `--full` because incremental repair skips SSTables already marked as repaired, and restored
  SSTables can carry that mark from before the backup.
- One node at a time, which is the load Cassandra's own tooling assumes.

### Restore takes longer than 20 minutes

Kasten stops a hook action after **`timeout.blueprintResourceHooks`** minutes (Helm value, default
`20`; shown in the `k10-config` ConfigMap as `K10TimeoutBlueprintResourceHooks`). The older names
`timeout.blueprintHooks` and `kanister.hookTimeout` still work but are deprecated. On an OLM install
the value goes in the `K10` CR spec.

That budget covers **both** phases of `restorePosthook`: the wait for `Ready` (bounded at 15
minutes in the blueprint) **and** the repair. Measured on this cluster:

| Data per node | Time to `Ready` | Repair (3 nodes) |
|---|---|---|
| about 2 GB | about 4 min | about 3 min |

The repair grows with the amount of data, and on a large cluster it will not fit in 20 minutes.
Two choices:

- raise `timeout.blueprintResourceHooks` to cover your repair time, or
- remove the `repair` phase from the blueprint and run the repair outside Kasten after the restore
  (for example with Reaper). The data is still restored; replicas just disagree until the repair.

If the hook times out, the **restore action reports Failed even though the volumes and the CR were
restored**. Check the data before you restore again.

## Prerequisites

### 1. Install cass-operator in its own namespace

The operator lives in `cass-operator`; the datacenter in its own namespace. Kasten backs up the
datacenter namespace, never the operator.

On plain Kubernetes (as tested on EKS), install cert-manager, then cass-operator with its Helm
chart, watching every namespace:

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo add k8ssandra https://helm.k8ssandra.io/stable
helm install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --version v1.21.3 --set crds.enabled=true --wait
helm install cass-operator k8ssandra/cass-operator -n cass-operator --create-namespace \
  --version 0.56.0 --set global.clusterScoped=true --wait     # operator 1.23.2
```

On OpenShift (the first validation), install it from OLM:

```bash
kubectl create namespace cass-operator
kubectl apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cass-operator
  namespace: cass-operator
spec: {}          # AllNamespaces: the operator watches every namespace
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cass-operator
  namespace: cass-operator
spec:
  channel: stable
  name: cass-operator
  source: certified-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF
kubectl get csv -n cass-operator | grep cass-operator     # wait for Succeeded
```

### 2. The `cassandra` ServiceAccount

The CR names the ServiceAccount `cassandra` in `spec.serviceAccount`. Create it before the CR.
On plain Kubernetes a plain ServiceAccount is enough:

```bash
kubectl create serviceaccount cassandra -n cassandra-test
```

**On OpenShift, let Cassandra run as UID 999.**

cass-operator runs Cassandra as UID `999` with fsGroup `999`. The default `restricted-v2` SCC
rejects that (`999 is not an allowed group`). [openshift-scc.yaml](openshift-scc.yaml) creates a
`cassandra` ServiceAccount allowed to use `nonroot-v2`, which accepts any non-root UID and is
narrower than `anyuid`. The CR names it in `spec.serviceAccount`.

> The ServiceAccount cannot be changed on an existing datacenter — the operator's webhook rejects
> it (`attempted to change serviceAccount`). Create it before the CR.

### 3. A Location profile

The policy's `backupParameters.profile` must be a **Location** profile (S3, GCS, Azure Blob), not
Infra. Only a Location profile lets `restorePosthook` run.

```bash
kubectl get profile <name> -n kasten-io -o jsonpath='{.spec.type}'   # must print: Location
```

## Deploy the test workload

```bash
kubectl create namespace cassandra-test
kubectl create serviceaccount cassandra -n cassandra-test   # plain Kubernetes
kubectl apply -f openshift-scc.yaml                         # OpenShift only (instead)
kubectl apply -f cassandradatacenter.yaml
kubectl get cassdc dc1 -n cassandra-test -o jsonpath='{.status.cassandraOperatorProgress}'   # wait for Ready
```

[cassandradatacenter.yaml](cassandradatacenter.yaml) creates Cassandra `5.0.5` with 3 nodes: three
racks, one node per rack. cass-operator creates **one StatefulSet per rack** (`demo-dc1-r1-sts`,
`-r2-sts`, `-r3-sts`). The operator starts the nodes one at a time; allow about 5 minutes.

> **Storage class**: `ebs-sc` is the AWS EBS CSI storage class used in our test environment.
> Replace it with a storage class that supports CSI snapshots on your cluster
> (for example, `managed-csi` on AKS, `standard-rwo` on GKE, your custom class on bare-metal, and so on).
> The class must have a matching `VolumeSnapshotClass` registered with Kasten.
> Do **not** use legacy in-tree classes (for example, `gp2` on AWS) — they do not support CSI snapshots.

> **Zones**: in production, put each rack in its own availability zone with `nodeAffinityLabels`
> (an example is in the file's header comment). The EKS test cluster had nodes in only two zones,
> so the racks carry no zone there. The OpenShift validation used one rack per zone.

> **Heap**: 2 GB inside a 4 GiB container. 1 GB was too small under the heavy-write test: one node
> filled its heap, spent 6 seconds in each garbage collection, dropped millions of writes and could
> not finish `nodetool flush`.

## Create test data

```bash
NS=cassandra-test
U=$(kubectl get secret demo-superuser -n $NS -o jsonpath='{.data.username}' | base64 -d)
P=$(kubectl get secret demo-superuser -n $NS -o jsonpath='{.data.password}' | base64 -d)
cql() { kubectl exec -n $NS demo-dc1-r1-sts-0 -c cassandra -- cqlsh -u "$U" -p "$P" -e "$1"; }

cql "CREATE KEYSPACE IF NOT EXISTS shop WITH replication = {'class':'NetworkTopologyStrategy','dc1':3};
     CREATE TABLE IF NOT EXISTS shop.customers (id int PRIMARY KEY, name text, city text);
     CONSISTENCY QUORUM;
     INSERT INTO shop.customers (id,name,city) VALUES (1,'Alice','Paris');
     INSERT INTO shop.customers (id,name,city) VALUES (2,'Bob','Lyon');
     INSERT INTO shop.customers (id,name,city) VALUES (3,'Carol','Nantes');
     INSERT INTO shop.customers (id,name,city) VALUES (4,'David','Lille');
     INSERT INTO shop.customers (id,name,city) VALUES (5,'Eve','Nice');"
cql "SELECT * FROM shop.customers;"     # 5 rows
```

## Deploy the blueprint, the binding and the policy

```bash
kubectl apply -f blueprint.yaml -f blueprintbinding.yaml
sed 's/<your-location-profile>/my-location-profile/' policy.yaml | kubectl apply -f -
```

| File | Content |
|---|---|
| [blueprint.yaml](blueprint.yaml) | Blueprint `cassandra-cass-operator-bp` |
| [blueprintbinding.yaml](blueprintbinding.yaml) | Binds it to every `CassandraDatacenter` (the CR, not the StatefulSets) |
| [policy.yaml](policy.yaml) | On-demand policy for `cassandra-test`. Excludes the StatefulSets (Kasten `9.0.11`; see behaviours 2 and 3) and the OLM `ClusterServiceVersion` copies |

## Run a backup

```bash
kubectl create -f - <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-cassandra-
  namespace: kasten-io
spec:
  subject:
    kind: Policy
    name: cassandra-test-backup
    namespace: kasten-io
EOF
```

Check the prehook output. Every node must report `flushed and synced`; if the lines are missing,
the prehook did not run (see behaviour 2) and the snapshots were not flushed. Do this check in
particular after a Kasten upgrade: the policy excludes the StatefulSets, and on Kasten `9.0.6`
that stopped the prehook from running.

```bash
kubectl logs -n kasten-io deploy/kanister-svc --since=10m \
  | jq -rR 'fromjson? | select((.Pod_Out? // "") | test("flushed|datacenter")) | .Pod_Out'
# datacenter dc1: 3 PVC(s): server-data-demo-dc1-r1-sts-0 server-data-demo-dc1-r2-sts-0 server-data-demo-dc1-r3-sts-0
# demo-dc1-r3-sts-0: flushed and synced
# demo-dc1-r2-sts-0: flushed and synced
# demo-dc1-r1-sts-0: flushed and synced
# datacenter dc1: 3 node(s) flushed and synced; safe to snapshot
```

## Corrupt the data

```bash
cql "CONSISTENCY QUORUM; DELETE FROM shop.customers WHERE id IN (1,2,3);
     UPDATE shop.customers SET city='CORRUPTED' WHERE id=4;"
cql "SELECT * FROM shop.customers;"     # 2 rows, David in CORRUPTED
```

## Restore

### Preparation before a restore

On Kasten 9.0.10 or later, do not delete anything by hand. Create the `RestoreAction` below while
the datacenter still runs (in place), or after the namespace was lost: in both cases there is
nothing to prepare.

Why the datacenter must go before the restore: while it runs, its pods use the old PVCs and the
operator keeps managing them. `restorePrehook` deletes the `CassandraDatacenter`; the operator
then deletes its pods **and its PVCs**, and Kasten restores the volumes into a namespace where no
Cassandra node runs. The superuser Secret is not deleted.

The hook is safe to run again: if the CR is already gone, it deletes only what is left with the
datacenter label, and the wait ends at once. If something is still there after 10 minutes, the
hook fails. Kasten tries a failing hook 3 times, then the restore fails before Kasten restores
anything. The CR is already deleted at that point: find out why the pods or PVCs stay (a
finalizer, a stuck volume detach), then run the restore again.

> **Only on Kasten before 9.0.10** (the `restorePrehook` action is ignored there): delete the
> datacenter by hand and wait until its pods and PVCs are gone before you create the
> `RestoreAction`. If an earlier restore included the StatefulSets, delete them too.
>
> ```bash
> kubectl delete cassdc dc1 -n cassandra-test --wait=true
> kubectl delete statefulset,pvc -n cassandra-test -l cassandra.datastax.com/datacenter=dc1 --ignore-not-found
> kubectl get statefulset,pods,pvc -n cassandra-test -l cassandra.datastax.com/datacenter=dc1   # wait until empty
> ```

### Run the restore

A plain restore, with no filter. The restore point holds no StatefulSet, because the policy
excluded them.

```bash
kubectl get restorepoint -n cassandra-test
kubectl create -f - --validate=false <<'EOF'
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-
  namespace: cassandra-test
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: <RESTORE_POINT_NAME>
    namespace: cassandra-test
  targetNamespace: cassandra-test
EOF
```

**The restore point contains StatefulSets** when it was taken on a Kasten older than `9.0.11`, or
by a policy that keeps them. Then you must exclude them in the restore — in the dashboard,
deselect the StatefulSets in the list of resources to restore — or the restore waits forever
([behaviour 3](#3-a-restore-that-includes-the-statefulsets-waits-forever)):

```yaml
  filters:
    excludeResources:
      - group: apps
        resource: statefulsets
```

If a restore that included the StatefulSets stops at 94–95%: apply
[cassandradatacenter.yaml](cassandradatacenter.yaml) by hand. The operator starts Cassandra in the
waiting pods and Kasten continues (tested on Kasten `9.0.11`: `Complete` 143 s after the CR was
applied, 5 rows back). The restored StatefulSets have no owner reference. The next restore's
`restorePrehook` deletes them, but **until then, check the flush output of every backup**. With
other operators on Kasten `9.0.11`, a restored StatefulSet without an owner made the next backups
run without their hooks, with no error (see
[kasten-kanister.md](../kasten-kanister.md#restoreprehook--preparation-before-a-restore-kasten-9010)).
Backups in this state were not tested here. If the `flushed and synced` lines are missing, delete
the 3 StatefulSets (`kubectl delete statefulset -n cassandra-test -l
cassandra.datastax.com/datacenter=dc1`); the operator recreates them with an owner.

### Verify

```bash
cql "CONSISTENCY ALL; SELECT * FROM shop.customers;"     # 5 rows, David in Lille
kubectl get sts -n cassandra-test -o jsonpath='{range .items[*]}{.metadata.name} owner={.metadata.ownerReferences[0].kind}{"\n"}{end}'
# demo-dc1-r1-sts owner=CassandraDatacenter   (and r2, r3)
kubectl logs -n kasten-io deploy/kanister-svc --since=20m \
  | jq -rR 'fromjson? | select((.Pod_Out? // "") | test("Deleting Cassandra|CR gone|are gone|repair complete")) | .Pod_Out'
# Deleting CassandraDatacenter cassandra-test/dc1 before the restore         (restorePrehook)
# datacenter dc1: CR, StatefulSets, pods and PVCs are gone after 16s         (restorePrehook)
# datacenter dc1: repair complete on 3 node(s)                               (restorePosthook)
```

`kanister-svc` also prints lines that are not JSON, hence `fromjson?`.

### Restore tests on Kasten 9.0.11

EKS `1.33`, 3 nodes, 5 rows. Each restore was in place, after the data was corrupted (3 rows
deleted, 1 row changed), and each was checked at `CONSISTENCY ALL`. Times are from the creation
of the `RestoreAction` to `Complete`. Tests 1–5 used a restore point taken with a policy that
**kept** the StatefulSets (the old policy); tests 6–8 used the shipped policy.

| # | Test | Result |
|---|---|---|
| 1 | Datacenter running. Restore with the StatefulSet filter, no manual step | `restorePrehook` ran once: CR, StatefulSets, pods and PVCs gone after 16 s. `Complete` in 227 s. 5 rows back. StatefulSets owned by the CR. |
| 2 | Same, **without** the StatefulSet filter | Hook ran as in 1. The restore stopped at 95%, pods `1/2`, no CR; still there after 12 minutes. After `kubectl apply -f cassandradatacenter.yaml` the restore went on: `Complete` 143 s later, 5 rows back. The restored StatefulSets had **no owner reference**. |
| 3 | Right after 2 (StatefulSets without owner). Restore with the filter, no manual step | Deleting the CR left the 3 StatefulSets. The hook deleted them by label (`CR gone; deleting what is left of dc1: statefulset.apps/demo-dc1-r1-sts …`); all gone after 28 s. `Complete` in 253 s. 5 rows back. StatefulSets owned by the CR again. |
| 4 | Right after 3, the same restore again | Hook: gone after 16 s. `Complete` in 216 s. 5 rows back. |
| 5 | CR deleted by hand first (the path for Kasten before 9.0.10) | `restorePrehook` not called (no CR), nothing failed. `Complete` in 208 s. 5 rows back. |
| 6 | Backup with the StatefulSets excluded in the policy | `backupPrehook` ran and flushed the 3 nodes. Backup `Complete` in 130 s. The restore point holds the CR, the Secret and the 3 PVC snapshots, and no StatefulSet. |
| 7 | Restore from 6 with **no filter**, no manual step | Hook: gone after 16 s. `Complete` in 221 s. 5 rows back. The operator created the StatefulSets, owned by the CR. |
| 8 | Backup with the committed [policy.yaml](policy.yaml), then restore with no filter | Backup `Complete` in 116 s, 3 nodes flushed. Restore `Complete` in 222 s, 5 rows back. |
| 9 | New datacenter, committed files: backup, restore, backup, restore, backup. Checks that the backup hooks still run after a restore | All 3 backups `Complete` in 112–113 s, each with its own `backupPrehook` and `3 node(s) flushed and synced`. Both restores `Complete` in 209 s, with no filter, 5 rows back. After each restore all 3 StatefulSets had an `ownerReference` to the new `CassandraDatacenter` (same UID as the restored CR): the operator created them, Kasten did not restore them. |

PVCs restored by Kasten have no owner reference either, but this does not matter: cass-operator
never sets one on these PVCs, and it deletes them by label when the CR is deleted. The hook also
deletes them by label once the CR is gone.

Not tested: the hook failure path (something still there after 10 minutes), a restore after
deleting the whole namespace, a restore into a new namespace, and Kasten `9.0.10`. In the first
two restore cases the CR does not exist, so Kasten does not call the hook, as in test 5. The
heavy-load tests ([consistency-perf-test/](consistency-perf-test/)) were not repeated on
`9.0.11`.

## Validation

| Test | Result |
|---|---|
| Step 3 — flush, CSI snapshot, delete the CR, restore PVCs by hand | 5/5 rows back at `CONSISTENCY ALL`; host IDs kept across the IP change |
| Step 5 — Kasten backup and restore, 5 rows (Kasten `9.0.6`, CR deleted by hand) | 5/5 rows back at `CONSISTENCY ALL`; StatefulSets recreated by the operator; repair on 3 nodes |
| Step 5 again on Kasten `9.0.11` with `restorePrehook` | 9 tests, all 5/5 rows back — see [Restore tests on Kasten 9.0.11](#restore-tests-on-kasten-9011) |
| Backup with one node unable to flush | Prehook failed, backup `Failed`, **no restore point created** |
| [Consistency under heavy load](consistency-perf-test/), run 1 (1 GB heap) | 2,184,195 rows acknowledged before the backup; **0 missing, 0 corrupt** after restore |
| [Consistency under heavy load](consistency-perf-test/), run 3 (2 GB heap) | 2,458,025 rows acknowledged before the backup; **0 missing, 0 corrupt** after restore; 0 holes among the 1.39 million rows written during the backup |

Timings under the heavy load (6 load pods, 3 nodes):

| Phase | Run 1, 1 GB heap | Run 3, 2 GB heap |
|---|---|---|
| Load during the backup | fell from 39,000 to 9,000 writes/s | steady at about 37,000 writes/s and 2,300 reads/s |
| Flush + sync, fastest / slowest node | 3 s / 143 s | 2.5 s / 9 s |
| Whole backup | about 3 min | about 1 min |
| Whole restore, including repair | about 9 min | about 6 min |

With the 1 GB heap one node filled its heap, dropped 2.4 million incoming writes and flushed
slowly. Size the heap for your write rate: the flush is only as fast as the slowest node.

## Export deduplication (Step 6)

Measured with a dedicated bucket and an export policy (backup, then export to a Location profile).
The dataset is 200,000 rows of 256 **random** bytes in a keyspace with replication factor 3,
written with [consistency-perf-test/ct.py](consistency-perf-test/ct.py) (`fill 200000`), then 1% of
the rows rewritten with new random payloads (`change 1 200000`) — see
[consistency-perf-test/dedup-job.yaml](consistency-perf-test/dedup-job.yaml).

| Measurement | Value |
|---|---|
| Data on each node's PVC (SSTables) | 55.2 MB |
| Kopia repository after the first export | 60 MiB (+ 146 KiB companion repository) |
| Kopia repository after the 1% rewrite and a second export | 68.2 MiB (+ 271 KiB) |
| **Export growth for the second backup** | **about 8 MiB (13%)** |

Sizes are the object-store repository (`migration/repo/<namespace-uid>/` plus
`migration/<policy-name>/kopia/`). `ExportAction.status.progressDetails` was not reported on this
Kasten version, so there is no `transferredBytes` figure.

What the numbers mean:

- **Three replicas cost about one.** The 3 nodes held byte-identical SSTables (55,195,206 bytes
  each for the original data, 555,699 bytes each for the rewrite), so Kopia stored the data once.
  This holds here because every node received the same writes and nothing had compacted yet. In
  production each node compacts on its own schedule and the files diverge, so expect a smaller
  saving across replicas — but the SSTables of one node still deduplicate from one backup to the
  next.
- **The second backup is incremental.** SSTables are never modified after they are written, so the
  old 55 MB file was not sent again. The rewrite produced one new 0.56 MB SSTable per node (stored
  once). Most of the 8 MiB growth is most likely the commit log (3.4 MB per node, different on each
  node) and Kopia's indexes.
- **Compaction rewrites data.** When Cassandra merges SSTables, the merged file is new content and
  is exported again. The export cost of a backup therefore follows the compaction activity, not
  only the write rate.

## Operational notes

- **`system_auth` has replication factor 1** in this deployment (Cassandra reports it during the
  repair). With RF 1, logins fail when the one node holding a credential is down. Raise it:
  `ALTER KEYSPACE system_auth WITH replication = {'class':'NetworkTopologyStrategy','dc1':3};`
  then `nodetool repair system_auth` on each node.
- **A backup fails when a node is down or unhealthy.** That is deliberate. Cassandra itself
  tolerates a missing node, but a restore point in which one node was silently not flushed is worse
  than a visible failed backup.
- **Keep the datacenter alone in its namespace.** The policy captures the whole namespace. The
  prehook warns about any PVC that does not belong to the datacenter: it is snapshotted without a
  flush.

## Clean up

```bash
kubectl delete cassdc dc1 -n cassandra-test --wait=true
kubectl delete namespace cassandra-test
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=cassandra-test
kubectl delete policy cassandra-test-backup -n kasten-io
kubectl delete -f blueprintbinding.yaml -f blueprint.yaml
# the operator, Helm install
helm uninstall cass-operator -n cass-operator
kubectl delete namespace cass-operator
# cert-manager, if nothing else on the cluster uses it
helm uninstall cert-manager -n cert-manager
kubectl delete namespace cert-manager
# the operator, OLM install (OpenShift)
kubectl delete subscription cass-operator -n cass-operator
kubectl delete csv -n cass-operator -l operators.coreos.com/cass-operator.cass-operator
kubectl delete namespace cass-operator
```

## Initial prompt

> Can you make a blueprint for Cassandra?

Follow-up requests during the work: *"There is a consistency test that we need to do: put the
cluster under heavy write and read operation, then do a backup and check if the cluster restores
properly."*
