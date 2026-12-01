#!/usr/bin/env python3
"""Concept deck for weaviate-example (both blueprints). Content only — the slide machinery
lives in the shared toolkit at ../../ppt-tools/veeam_deck.py.

    python3 ppt-tools/build.py weaviate-example
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ppt-tools'))
from veeam_deck import Deck  # noqa: E402

DOWNTIME = ("About 2 minutes per backup with little change: 103-145 s from 0.6 to 4.1 GiB.\n"
            "Up to 9 minutes after 2 GiB of new data: the EBS snapshot copies what changed, "
            "and Kasten starts Weaviate only when the snapshot is ready.")

d = Deck('weaviate', 'weaviate-example')

d.title("WEAVIATE WITH KASTEN",
        "Two blueprints: stop and snapshot, or a native backup to a local S3 keeper")

d.agenda([
    "What Weaviate keeps on its volumes",
    "Why a snapshot of a running Weaviate is not enough, even after sync",
    "Blueprint 1: stop, snapshot, start",
    "Blueprint 2: native backup to a RustFS keeper",
    "Which one to choose",
])

d.hero(
    "ONE PVC PER NODE,", "NO PAUSE BUTTON",
    body="Weaviate 1.41, Helm chart, 3 nodes. Each node keeps its objects, its vector index "
         "and the Raft schema state on its own PVC.\n"
         "No public command holds these files still while Weaviate runs.",
    pills=["Plain StatefulSet, no operator", "Node identity = pod name", "Writes acknowledged before fsync"],
    icon='database_storage', polarity='pos')

d.table_slide(
    "No online quiesce primitive",
    "What we checked in the documentation, the API and the issues (Weaviate 1.41)",
    ["Candidate", "Why it is not enough"],
    [
        ("Shard status READONLY", "Blocks writes, but does not flush the memtables; the vector index keeps rewriting its files"),
        ("OPERATIONAL_MODE=ReadOnly", "Blocks writes at the API only: no flush"),
        ("Maintenance mode", "Experimental, per node, no flush"),
        ("Native backup", "Flushes and pauses, but only while it copies: the PVC is not held still"),
        ("sync in the pod", "Tested: not enough (next slide)"),
    ],
    col_widths=[3.6, 8.7])

d.table_slide(
    "Snapshot of a running Weaviate: what we found",
    "Step 3 rounds: CSI snapshots of 3 nodes, copy in another namespace, check every object and its vector",
    ["Variant", "Result of the copy"],
    [
        ("No preparation", "3 of 3 behind: 750 to 3,950 acknowledged objects missing (page cache not on disk)"),
        ("sync, Weaviate keeps running", "2 of 3 broken: newest objects missing from the vector index, torn WAL"),
        ("sync, frequent flushes", "~200 of the 200 newest objects without a vector, and gaps of 483 and 606 objects"),
        ("Stop, snapshot, start", "5 of 5 pass, with default and with frequent flushes"),
    ],
    col_widths=[3.6, 8.7])

d.flow(
    "Blueprint 1 — stop, snapshot, start",
    "Pattern 2. The blueprint moves no data: it only stops and starts the StatefulSet",
    [
        ('server_hardware', "BACKUPPREHOOK",
         "Save replicas in an annotation,\ncreate the watchdog Job,\nscale to 0, wait for every pod"),
        ('database_storage', "STOPPED WEAVIATE",
         "Pods deleted only after their\nvolumes are unmounted:\nall files are on the disk"),
        ('shield_check', "KASTEN SNAPSHOT + EXPORT",
         "CSI snapshots of the 3 PVCs,\nexport of the restore point\nto object storage"),
        ('loop_left', "BACKUPPOSTHOOK",
         "Scale back, wait until every\nnode is HEALTHY,\ndelete the watchdog"),
    ],
    note=("A label opts the StatefulSet in.",
          "This blueprint stops what it is bound to: the binding only matches StatefulSets "
          "labelled blueprint-ai/weaviate-stop-start=true."))

d.hero(
    "THE COST:", "DOWNTIME AT EVERY BACKUP",
    body=DOWNTIME,
    pills=["Measured at 4 data sizes", "Multiply by the backup frequency", "Ask what depends on Weaviate"],
    icon='time_clock', polarity='neg')

d.flow(
    "Blueprint 2 — native backup to a RustFS keeper",
    "Pattern 5. Weaviate makes a consistent copy of its files; Kasten snapshots the keeper only",
    [
        ('server_hardware', "BACKUPPREHOOK",
         "POST /v1/backups/s3:\nfull, or incremental on\nthe previous backup"),
        ('upload_cloud', "RUSTFS KEEPER",
         "S3 server in the namespace,\npermanent PVC, one chain\nof backups at a time"),
        ('shield_check', "KASTEN SNAPSHOT + EXPORT",
         "Keeper PVC only:\nWeaviate data PVCs\nexcluded by the policy"),
        ('loop_left', "RESTOREPOSTHOOK",
         "Drop the collections of the\nbackup, restore it through\nthe Weaviate API"),
    ],
    note=("No downtime.",
          "A backup took 5-6 s; Weaviate kept serving reads and writes."))

d.cards(
    "The backup chain on the keeper",
    "Weaviate 1.37+ incremental backups; a full one every 7 by default",
    [
        ('loop_left', "ONE CHAIN ON THE KEEPER", [
            "Each incremental backup is based on the previous one. At the next full backup, the "
            "blueprint deletes the old chain from the keeper.",
        ]),
        ('shield_check', "EVERY RESTORE POINT HAS ITS CHAIN", [
            "Kasten keeps a snapshot of the keeper volume per restore point, with the chain it "
            "needs. So no delete action is needed.",
        ]),
        ('error_warning', "INCREMENTAL, BUT NOT SMALL", [
            "Compaction rewrites files after each write: 1% of updates cost 54% of a full backup "
            "in our test. Size the keeper for it.",
        ]),
    ])

d.table_slide(
    "Which one?",
    "Same Weaviate, two trade-offs. Pick one blueprint per cluster",
    ["", "stop-start", "rustfs-keeper"],
    [
        ("Downtime per backup", "Yes", "None"),
        ("To deploy", "Blueprint, binding, scripts", "Plus RustFS, its PVC, a bucket, backup-s3"),
        ("Restore", "Kasten restores PVCs, Weaviate starts", "Keeper restored, then drop + restore API"),
        ("Clients during a restore", "Get errors, no step depends on them", "Must be stopped"),
        ("Backup frequency", "Daily, at a quiet time", "Hourly, or no downtime allowed"),
    ],
    col_widths=[3.0, 4.4, 4.9])

d.two_dark(
    "WHAT A RESTORE DOES", "Tested in place and after deleting the namespace",
    [
        ("01", "STOP-START", "Volumes come back", "Kasten restores the 3 PVCs; restorePosthook "
         "starts Weaviate if it was captured at 0, and waits until every shard is loaded."),
        ("02", "RUSTFS-KEEPER", "Data comes back", "Kasten restores the keeper; Weaviate starts "
         "on its PVCs or on empty ones; restorePosthook drops and restores the collections."),
    ])

d.cards(
    "What to know before you rely on it",
    "Limits found during the tests",
    [
        ('search_eye', "CHECK VECTORS, NOT COUNTS", [
            "A broken copy can start and report the right count. Only a vector search found "
            "the missing vectors.",
        ]),
        ('error_warning', "NODE NAMES ARE THE IDENTITY", [
            "Restore needs the same StatefulSet name and node count. CLUSTER_JOIN in the "
            "StatefulSet names the namespace.",
        ]),
        ('loop_left', "GITOPS AND REPLICAS", [
            "A GitOps tool that applies replicas during the stop could start Weaviate before "
            "the snapshot. Not tested.",
        ]),
        ('lock_closed', "API KEYS", [
            "Only anonymous access was tested. With API keys, the keeper blueprint needs the "
            "key in its environment.",
        ]),
    ], style='negative')

d.ending("A CLEAN COPY, WITH OR WITHOUT DOWNTIME",
         "Stop Weaviate, or let it copy itself to a keeper.\n"
         "github.com/kastenhq/blueprint-ai — weaviate-example")

d.save()
