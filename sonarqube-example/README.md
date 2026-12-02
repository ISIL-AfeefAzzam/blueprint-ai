# SonarQube (Community, PostgreSQL) — Kasten blueprint, quiesce, no downtime

> **Status: draft.** One backup and one in-place restore were run through Kasten and worked
> (see [Test with Kasten](#test-with-kasten)). The restore after a namespace loss, the restore
> from an exported restore point, and a second backup after the restore are not tested yet.

## What it protects

SonarQube keeps its state in two places: the PostgreSQL database (projects, analyses, issues,
users, quality gates) and the search index on the SonarQube data volume (`data/es8`). The
database is the source of truth; the index can be rebuilt from it.

Kasten snapshots the PVCs of both. The blueprint does not move data. It does two things around
the snapshots:

| Action | What it does |
|---|---|
| `backupPrehook` | Runs `CHECKPOINT` on PostgreSQL, then runs `sync` in every running pod of the namespace that mounts a PVC. `sync` is the last step. SonarQube keeps running. |
| `restorePosthook` | Waits for the SonarQube pod to run, deletes `/opt/sonarqube/data/es8`, restarts the pod, and waits until it is Ready. SonarQube rebuilds the index from the database at start. |

There is no `backupPosthook`: nothing is locked or stopped.

## Pattern

Quiesce, no downtime. The snapshot of the database volume is crash-consistent: PostgreSQL
replays its write-ahead log at start. `CHECKPOINT` reduces the work to replay. The search
index is snapshotted while SonarQube writes to it, so it may not match the database. That is why
`restorePosthook` removes it.

A dump of the database is an alternative if you need a consistent copy with no crash recovery.
It was not chosen, because the snapshot keeps backup time constant as the database grows.

## Tested versions

| Component | Version |
|---|---|
| Kubernetes | `1.36` (AKS) |
| Kasten | `9.0.11` |
| SonarQube Community | `25.1.0` (Helm chart `2025.1.0`) |
| PostgreSQL | `15` (alpine image, plain StatefulSet) |
| Tools image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` |

Detect the Kasten version with `helm ls -n kasten-io`. The image tag must equal it.

## Files

| File | Content |
|---|---|
| [blueprint-standalone.yaml](blueprint-standalone.yaml) | The blueprint. All commands are inline: no ConfigMap, no scripts. |
| [blueprintbinding.yaml](blueprintbinding.yaml) | Binds the blueprint to StatefulSets with the label `app=sonarqube`. |

The binding does not match the PostgreSQL StatefulSet. A StatefulSet with the annotation
`kanister.kasten.io/blueprint` is skipped by the binding.

## Assumptions

- The SonarQube StatefulSet has the label `app=sonarqube` (the Helm chart sets it) and the pod is
  named `<statefulset>-0` with a container named `sonarqube`.
- SonarQube reaches PostgreSQL through a Service named in `SONAR_JDBC_URL`, and the Service has a
  selector. For an external database, the `CHECKPOINT` is skipped with a warning and the database
  must be protected separately.
- The PostgreSQL pod has `psql`. The user and database come from `POSTGRES_USER` and
  `POSTGRES_DB` in that pod (defaults `postgres`).
- The policy snapshots **every PVC of the namespace**. The prehook flushes every running pod that
  mounts a PVC, so a PVC that the policy selects is always flushed. If you narrow the policy with a
  filter, the flushed set stays larger than the snapshotted set, which is safe.

## Deploy

```bash
kubectl apply -f blueprint-standalone.yaml -f blueprintbinding.yaml
```

Both objects are in `kasten-io`. Use a Kasten policy on the SonarQube namespace, with a location
profile for Kanister actions.

> **Storage class**: use a CSI storage class that supports snapshots on your cluster, and make
> sure a `VolumeSnapshotClass` is registered with Kasten (for example `managed-csi` on AKS or
> `standard-rwo` on GKE). Legacy in-tree classes do not support CSI snapshots.

## Test with Kasten

Done with the blueprint and the binding in this folder (Kasten `9.0.11`, versions above):

| Step | Result |
|---|---|
| Apply the blueprint and the binding | Binding status `Success` |
| Add test data, run a backup | BackupAction `Complete`; `backupPrehook` ran (`checkpointAndSync` phase in the `kanister-svc` log) |
| Delete the test data, restore in place with a RestoreAction | RestoreAction `Complete`; `restorePosthook` ran (`rebuildSearchIndex` phase) |
| Check the data | The deleted data was back |

Not tested yet, to do before you rely on it:

1. A second backup after the restore: check that `backupPrehook` runs again.
2. Delete the namespace and restore from the **exported** restore point.
3. Measure the reindex time on a larger SonarQube instance.

To repeat the test, create a policy on the namespace and start it with a RunAction. Never create a
Kanister ActionSet by hand. Follow the hooks with `kubectl logs -n kasten-io -l run=kanister-svc`.

## Manual validation

Done on the versions above, without Kasten and without the blueprint (CSI snapshots created by
hand):

| Step | Result |
|---|---|
| Snapshot both PVCs while SonarQube runs | Both snapshots ready in 13 s |
| Delete a project, a user and a quality gate | Data gone as expected |
| Restore both PVCs from the snapshots, start PostgreSQL then SonarQube | SonarQube UP 5 s after start; all data back (2 projects, 3 analyses, 4 issues, 2 users, 2 quality gates) |

Limits of this manual test: the `CHECKPOINT` and `sync` command failed in the test script (a
`kubectl exec` syntax error), so its snapshots were crash-consistent without a checkpoint, and the
removal of `data/es8` failed the same way. The blueprint commands were then run by Kasten in the
[Kasten test](#test-with-kasten) above.

## Clean up

Remove the Kasten restore points created by a test:

```bash
kubectl delete restorepointcontent -l k10.kasten.io/appNamespace=<NAMESPACE USED FOR THE TEST>
kubectl delete -f blueprintbinding.yaml -f blueprint-standalone.yaml
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| Log line `WARNING: CHECKPOINT failed` | The snapshot is crash-consistent only. Check `psql` and the user in the PostgreSQL pod. |
| Log line `WARNING: PostgreSQL is not in <ns>` | External database, or the Service has no selector. Protect the database separately. |
| Log line `WARNING: no running pod mounts a PVC` | Nothing was flushed. The snapshots may hold files with zero bytes. |
| `restorePosthook` times out | SonarQube does not become Ready. Read its log: a damaged index or a database that did not start. |

## Initial prompt

> Create a blueprint for SonarQube. I want no downtime.
