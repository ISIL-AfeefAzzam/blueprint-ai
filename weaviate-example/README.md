# Weaviate with Kasten — two blueprints

[Weaviate](https://weaviate.io) is a vector database. This folder holds **two blueprints** for the same
deployment (Helm chart `weaviate/weaviate`, one or several nodes). They make a different trade-off
between downtime and simplicity. Pick one per Weaviate cluster.

| | [stop-start](stop-start/) | [rustfs-keeper](rustfs-keeper/) |
|---|---|---|
| Pattern | 2 — quiesce, by stopping every node | 5 — Weaviate native backup to a local S3 keeper |
| Downtime at each backup | **Yes**: see [the measurements](stop-start/README.md#stop-and-start-the-downtime-against-the-data-size) | **None** |
| What Kasten snapshots | The Weaviate data PVCs | The keeper PVC only |
| Extra objects to deploy | None | A RustFS Deployment, its PVC, a bucket, the `backup-s3` module in Weaviate |
| Incremental | Block level, on the data volumes | Weaviate incremental backups (1.37+), in chains; a full backup every 7 by default |
| Restore | Kasten restores the PVCs, Weaviate starts on them | Kasten restores the keeper, then `restorePosthook` drops the collections and calls the Weaviate restore API |
| Clients during a restore | Get errors while the volumes are restored; no step of the restore depends on them (not tested with a client writing) | **Must be stopped**: a client that writes during the restore makes it fail, after the collections were dropped |
| Backup frequency it suits | Daily, at a quiet time | Hourly, or any time downtime is not acceptable |

Both were tested on the same cluster: Kubernetes `1.36.5` (EKS), Kasten `9.0.11`, Weaviate `1.41.0`
(chart `17.9.0`), 3 nodes.

## Why not just snapshot a running Weaviate?

Tested in [stop-start Step 3](stop-start/README.md#step-3--manual-validation-no-blueprint). A
CSI snapshot of a running Weaviate loses the last seconds of acknowledged writes, because Weaviate
acknowledges a write before it is on the disk. With `sync` first, the copy holds objects that are
**missing from the vector index**, and with frequent flushes, gaps in the data. The copy starts and
the counts can look right: only a vector search shows it. Weaviate has no public command that
holds its files still while it runs. So one blueprint stops it, and the other lets Weaviate make
its own copy.

## Which one?

- **Ask what depends on Weaviate, and when.** A downtime of a few minutes at night is acceptable for
  an internal search tool, and not for a retrieval step that a customer-facing application calls
  all day.
- **Multiply the downtime by the backup frequency.** Hourly restore points with stop-start mean
  24 stops a day.
- **Look at the restore.** stop-start restores the volumes and Weaviate starts on them, with no
  API call to make. rustfs-keeper drops the collections, then restores them: the clients must be
  stopped first, and a failed restore leaves data missing until you restore again.
- **Restoring into another namespace** needs a transform with both blueprints: see
  [stop-start](stop-start/README.md#restore-into-another-namespace).

Because a BlueprintBinding does not depend on the policy, the same Weaviate cluster cannot use one
blueprint for an hourly policy and the other for a daily policy through two bindings. Use one
blueprint per cluster.

## Shared files

| File | Purpose |
|---|---|
| [workload/values.yaml](workload/values.yaml) | Helm values of the test deployment: 3 nodes, `ClusterIP` services |
| [workload/storageclass.yaml](workload/storageclass.yaml) | gp3 storage class and VolumeSnapshotClass (AWS EBS CSI) |
| [workload/wv.py](workload/wv.py) | Test tool: seed data, writer, checks, bulk load (standard Python) |
| [workload/tools.yaml](workload/tools.yaml), [workload/writer.yaml](workload/writer.yaml) | Pods that run `wv.py` |
| [weaviate.pptx](weaviate.pptx) | Concept deck for both blueprints, built from [ppt-tools/deck.py](ppt-tools/deck.py) |

## Initial prompt

> can you make a blueprint for Weaviate
