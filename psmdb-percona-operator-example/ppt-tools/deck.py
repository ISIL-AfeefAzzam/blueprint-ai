#!/usr/bin/env python3
"""Concept deck for psmdb-percona-operator-example. Content only — the slide
machinery lives in the shared toolkit at ../../ppt-tools/veeam_deck.py.

    python3 ppt-tools/build.py psmdb-percona-operator-example
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ppt-tools'))
from veeam_deck import Deck  # noqa: E402

d = Deck('psmdb-percona-operator', 'psmdb-percona-operator-example')

d.title("PERCONA SERVER FOR MONGODB\nWITH KASTEN",
        "Quiesce a secondary — but only if your storage needs it")

d.agenda([
    "First: do you need this blueprint at all?",
    "When it is genuinely necessary",
    "The pattern: fence and quiesce a secondary",
    "Blueprint actions",
    "Restore without manual steps, and why only one PVC is kept",
])

d.hero(
    "IF YOUR STORAGE IS", "CRASH-CONSISTENT, STOP HERE",
    body="Do not deploy this blueprint. Let Kasten snapshot the three PVCs directly — "
         "WiredTiger\nreplays its journal on restart and recovers by itself. "
         "fsyncLock() adds nothing.",
    pills=["EBS, GCE PD, Azure Disk", "Ceph RBD", "Most enterprise SANs"],
    icon='question_help')

d.cards(
    "Why crash-consistent storage needs no help",
    "This is the standard, documented cloud backup method for MongoDB",
    [
        ('database_storage', "WIREDTIGER RECOVERS ITSELF", [
            "A modern CSI driver captures a point-in-time block image of the volume. "
            "WiredTiger keeps a write-ahead journal on that same volume.",
            "",
            "On restart it replays the journal and reaches a fully consistent state — "
            "exactly as if the server had lost power.",
        ]),
        ('checkbox_multiple', "JOURNALING IS ALWAYS ON", [
            "WiredTiger journaling has been enabled by default since MongoDB 4.0, and "
            "the operator does not turn it off.",
            "",
            "So the recovery mechanism the snapshot relies on is always present.",
        ]),
        ('node_tree', "ONE VOLUME, NOT TWO", [
            "The journal and the data files sit on the same volume: the PSMDB operator "
            "configures a single PVC per member.",
            "",
            "That matters — a journal on a separate volume would be snapshotted at a "
            "different instant, and the replay guarantee would not hold.",
        ]),
    ])

d.hero(
    "FUZZY SNAPSHOTS", "ARE WHY THIS EXISTS",
    body="Some older NFS-backed, CIFS and certain SAN or NAS implementations capture "
         "blocks from different\npoints in time within one volume. WiredTiger cannot "
         "reliably replay such a journal.",
    pills=["MongoDB may fail to start", "fsyncLock() removes the risk"],
    icon='error_warning', polarity='neg')

d.flow(
    "Pattern 1 — fence and quiesce a secondary",
    "Writes continue on the primary: no impact, except a short election after a failover",
    [
        ('scan_target', "ONE BACKUP MEMBER",
         "Its PVC carries the label\nblueprint-ai/psmdb-backup-\nmember. The policy excludes\n"
         "the other mongod PVCs"),
        ('lock_security', "db.fsyncLock()",
         "backupPrehook checks the\nmember is a secondary, then\nflushes all writes and "
         "blocks\nnew ones"),
        ('shield_check', "KASTEN SNAPSHOTS ONE PVC",
         "The restore point holds only\nthe clean copy. The unlocked\nmembers are never "
         "captured"),
        ('lock_unlock', "db.fsyncUnlock()",
         "backupPosthook unlocks, then\nkeeps the label on a\nsecondary for the "
         "next backup"),
    ],
    note=("Why the label is set before the backup, not during it.",
          "Kasten chooses the PVCs to snapshot before backupPrehook runs (tested on 9.0.11: "
          "a label moved inside the hook was ignored, and a retried hook mixed the PVC spec "
          "of one member with the snapshot of another). So the label moves only after a "
          "successful backup or a restore. After a failover, the hook steps the labelled "
          "primary down (a short election) and locks it."))

d.table_slide(
    "Versions and blueprint actions",
    "All four actions are KubeTasks in kasten-io with kasten-tools:9.0.11",
    ["Action", "What it does"],
    [
        ("backupPrehook",
         "Finds the labelled PVC (fails if not exactly one). Primary: rs.stepDown() first. "
         "db.fsyncLock(), emits the PVC name as an artifact. Never moves the label."),
        ("backupPosthook",
         "db.fsyncUnlock(), then keeps or moves the label to a secondary."),
        ("restorePrehook",
         "Deletes the CR, then the StatefulSet and all mongod PVCs by label. Waits up to "
         "600 s. Kasten 9.0.10+, in-place restore only."),
        ("restorePosthook",
         "Puts the StatefulSet owner reference back, waits for a primary and a secondary, "
         "labels a secondary."),
    ],
    col_widths=[2.4, 9.9],
    row_heights=[0.5, 0.8, 0.55, 0.8, 0.8],
    cards=[
        ('file_list', "TESTED VERSIONS", [
            "EKS 1.33, Kasten 9.0.11, PSMDB operator 1.22.0, Percona Server for MongoDB "
            "8.0.19-7. First developed on Kasten 8.5.4. Unsharded replica sets only — for "
            "a sharded cluster see psmdb-percona-operator-pbm-example."]),
        ('error_warning', "THE OWNER REFERENCE", [
            "Kasten restores the StatefulSet without its owner reference, and the operator "
            "does not add it back. Without it, Kasten stopped calling the blueprint bound to "
            "the CR: the next backup succeeded with no fsyncLock. restorePosthook fixes it."]),
    ])

d.split_dark(
    "Restore",
    "Nothing by hand.\n", "One volume comes back.",
    [
        ("01", "restorePrehook CLEARS THE GROUND",
         "Deletes the PSMDB CR (the operator stops the pods), then the StatefulSet and all "
         "mongod PVCs by label. Labels, not garbage collection: restored objects have no "
         "owner."),
        ("02", "KASTEN RESTORES ONE PVC",
         "The restore point holds only the quiesced member. The operator starts the replica "
         "set; the other members get new empty PVCs and copy the data (initial sync)."),
        ("03", "restorePosthook PREPARES THE NEXT BACKUP",
         "Puts the owner reference back on the StatefulSet and labels a secondary as the "
         "next backup member."),
    ],
    left_body="Tested twice in a row in place on Kasten 9.0.11: about 2.5 minutes each, "
              "data back on all three members. Still manual: the old steps on Kasten before "
              "9.0.10, and a name filter for restore points taken by the previous version "
              "(three PVCs) — a hook cannot change the filters of a restore.")

d.ending("CHECK YOUR STORAGE BEFORE YOU DEPLOY THIS",
         "On crash-consistent storage the right answer is no blueprint at all.\n"
         "github.com/kastenhq/blueprint-ai — psmdb-percona-operator-example")

d.save()
