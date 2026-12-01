#!/usr/bin/env python3
"""Concept deck for milvus-standalone-example. Content only — the slide machinery lives in
the shared toolkit at ../../ppt-tools/veeam_deck.py.

    python3 ppt-tools/build.py milvus-standalone-example
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ppt-tools'))
from veeam_deck import Deck  # noqa: E402

d = Deck('milvus-standalone', 'milvus-standalone-example')

d.title("MILVUS STANDALONE WITH KASTEN",
        "Stop, snapshot, start: a clean copy of the one volume that holds all of Milvus")

d.agenda([
    "What this Milvus deployment keeps on its volume",
    "Why a snapshot of a running Milvus is not safe, even after sync",
    "The pattern, the architecture and the blueprint actions",
    "Restore, the watchdog, and the export cost",
])

d.hero(
    "ONE POD, ONE PVC,", "ALL OF MILVUS",
    body="Milvus 2.4 standalone with embedded etcd, local storage and rocksmq.\n"
         "Metadata, message log and segment files all live under /var/lib/milvus: "
         "one CSI snapshot captures them at the same instant.",
    pills=["Single pod", "Plain StatefulSet, no operator", "No MinIO, no external etcd"],
    icon='database_storage', polarity='pos')

d.cards(
    "Three facts decide the pattern",
    "Each one was checked on the test cluster (AKS, Azure Disk)",
    [
        ('close_circle', "NO PAUSE, NO SIMPLE DUMP", [
            "No command freezes writes. milvus-backup is built for object storage; with local "
            "storage it must run beside the volume. Not tested.",
        ]),
        ('error_warning', "FILES WITHOUT FSYNC", [
            "Segment files and the rocksmq log were not on the disk at snapshot time; "
            "etcd, which does fsync, already listed the segments.",
        ]),
        ('time_clock', "A STOP COSTS ABOUT 80 S", [
            "31-32 s to stop (the 30 s grace period), seconds for the snapshot, 45-50 s to "
            "start. Clients that retry lose nothing.",
        ]),
    ])

d.table_slide(
    "Snapshot of a running Milvus: what we found",
    "Step 3 rounds: CSI snapshot, clone, second Milvus on the clone, count every id",
    ["Variant", "Result of the restored copy"],
    [
        ("No preparation",
         "Rows acknowledged before the snapshot missing (2,900 in one round). Two of four "
         "copies never loaded their collection: 0-byte segment files."),
        ("sync, Milvus keeps running",
         "Passed at default settings, but with frequent segment seals the first round broke: "
         "collection reported loaded, 250 rows missing."),
        ("Stop, snapshot, start",
         "4 of 4 under the same frequent seals: starts, ids contiguous, every acknowledged "
         "row present, no error."),
    ],
    col_widths=[3.4, 8.9])

d.table_slide(
    "Pattern 2 — and the patterns ruled out",
    "Ranked order from AGENTS.md; the first one that is technically possible wins",
    ["Pattern", "Why not"],
    [
        ("1. Fence a replica", "Standalone Milvus has no replica."),
        ("2. Quiesce (stop the process)", "Chosen. Clean copy, no restore script."),
        ("2b. sync, no stop", "Tested: a silently incomplete copy. Rejected."),
        ("3-6. milvus-backup to a PVC or a RustFS keeper",
         "No downtime, but far more to build and a far harder restore. Rejected on purpose."),
        ("12. Vendor data mover", "No operator."),
    ],
    col_widths=[4.2, 8.1])

d.table_slide(
    "Downtime or complexity",
    "Backup runs every day, restore is rare: daily downtime must buy a large gain in simplicity",
    ["", "Stop, snapshot, start", "milvus-backup to RustFS"],
    [
        ("Downtime per backup", "About 80 s, start grows with the data", "None"),
        ("To deploy", "Blueprint, binding, scripts", "Plus RustFS, its PVC, a custom image, a Job on the Milvus node"),
        ("Restore", "Kasten restores the PVC, Milvus starts", "Restore RustFS, then a script: bulk import, index rebuild"),
        ("Tested", "End to end", "Not at all with local storage"),
    ],
    col_widths=[2.6, 4.6, 5.1])

d.flow(
    "Architecture",
    "The blueprint moves no data: it only stops and starts the StatefulSet",
    [
        ('server_hardware', "BACKUPPREHOOK",
         "Save replicas in an annotation,\ncreate the watchdog Job,\nscale to 0, wait for the pod"),
        ('database_storage', "STOPPED MILVUS",
         "Pod deleted only after its\nvolume is unmounted:\nall files are on the disk"),
        ('shield_check', "KASTEN SNAPSHOT + EXPORT",
         "CSI snapshot of the PVC,\nexport of the restore point\nto object storage"),
        ('loop_left', "BACKUPPOSTHOOK",
         "Scale back to the saved\ncount, wait until ready,\ndelete the watchdog"),
    ],
    note=("Why a label opts the StatefulSet in.",
          "This blueprint stops what it is bound to. The BlueprintBinding only matches "
          "StatefulSets labelled blueprint-ai/milvus-standalone=true."))

d.table_slide(
    "Blueprint actions",
    "Scripts live in the ConfigMap milvus-standalone-scripts; the image is kasten-tools",
    ["Action", "What it does"],
    [
        ("backupPrehook",
         "Refuse more than 1 replica. Save the count in blueprint-ai/milvus-replicas, start "
         "the watchdog Job, scale to 0, wait until the pod is deleted."),
        ("backupPosthook",
         "Scale back to the saved count, wait until ready, remove the annotation, delete "
         "the watchdog."),
        ("restorePosthook",
         "Same start script, then wait until every collection of database default is loaded. "
         "Fail if one is still loading after 600 s."),
    ],
    col_widths=[2.6, 9.7])

d.two_dark(
    "WHAT A RESTORE DOES", "Nothing to run by hand before or after",
    [
        ("01", "KASTEN", "Volume and objects", "Scales the StatefulSet down, restores the PVC "
         "from the snapshot or the export, and brings the objects of the namespace back, "
         "client pods included."),
        ("02", "RESTOREPOSTHOOK", "Make sure it serves", "Starts Milvus if it was captured at "
         "0, waits for every collection to load, prints its row count. Tested in place and "
         "after deleting the namespace."),
    ])

d.hero(
    "A CANCELLED BACKUP", "MUST NOT LEAVE MILVUS DOWN",
    body="Kasten does not run backupPosthook when a backup is cancelled.\n"
         "A watchdog Job created before the stop starts Milvus again after 10 minutes "
         "if the posthook has not. Tested on Kasten 9.0.11.",
    pills=["Created before the stop", "Deleted by the posthook", "Delay per StatefulSet"],
    icon='shield_check', polarity='neg')

d.cards(
    "What to know before you rely on it",
    "Limits of a stop-and-snapshot backup",
    [
        ('error_warning', "WRITES DURING THE STOP", [
            "Clients get errors for about 80 s per backup. A client that does not retry "
            "loses what it sends during the stop.",
        ]),
        ('loop_left', "GITOPS AND REPLICAS", [
            "Flux or Argo CD applying replicas: 1 during the stop could start Milvus before "
            "the snapshot. Not tested: remove replicas from Git.",
        ]),
        ('upload_cloud', "EXPORT COST", [
            "Up to ~50 MiB per backup even with no change: the etcd WAL. Segment data "
            "deduplicates well: a 1% upsert exported 5.5 MiB.",
        ]),
        ('search_eye', "A COPY NEXT TO THE ORIGINAL", [
            "A copy reads the original's pod addresses from etcd and queried the live "
            "original. Stop the original or isolate the copy.",
        ]),
    ], style='negative')

d.ending("A CLEAN COPY WITH NO RESTORE SCRIPT",
         "Stop Milvus, let Kasten snapshot the volume, start it again.\n"
         "github.com/kastenhq/blueprint-ai — milvus-standalone-example")

d.save()
