#!/usr/bin/env python3
"""Concept deck for mariadb-community-operator-standalone-example. Content only —
the slide machinery lives in the shared toolkit at ../../ppt-tools/veeam_deck.py.

    python3 ppt-tools/build.py mariadb-community-operator-standalone-example
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ppt-tools'))
from veeam_deck import Deck  # noqa: E402

d = Deck('mariadb-standalone', 'mariadb-community-operator-standalone-example')

d.title("STANDALONE MARIADB\nWITH KASTEN",
        "Quiesce and unquiesce around a CSI snapshot — nothing is copied")

d.agenda([
    "Scope: standalone instances only",
    "Why quiesce, and what it rules out",
    "The operator ownership chain",
    "Blueprint actions",
    "Restore: the hook stops the operator first",
    "After a restore: the StatefulSet owner",
])

d.hero(
    "MARIADB ALREADY HAS", "A QUIESCE PRIMITIVE",
    body="FLUSH TABLES WITH READ LOCK, then FLUSH LOGS. Writes stop, dirty pages and "
         "binary logs\nreach the disk, and InnoDB recovers the result cleanly on "
         "startup.",
    pills=["Incremental", "No extra PVC", "Simple restore"],
    icon='lock_security')

d.cards(
    "Scope, and the patterns that were ruled out",
    "Standalone means replicas: 1 — Galera and replicated topologies are out of scope",
    [
        ('close_circle', "FENCE A REPLICA — NOT POSSIBLE", [
            "A standalone instance has no replica to fence, so the highest-ranked "
            "pattern cannot apply.",
            "",
            "For a Galera cluster the analysis would be different — and that is a "
            "different blueprint.",
        ]),
        ('checkbox_multiple', "QUIESCE — CHOSEN", [
            "Backup time stays constant as the database grows, because Kasten "
            "snapshots only the PVC delta between runs.",
            "",
            "No dump pod, no temporary storage, and the restore is a plain PVC "
            "replacement.",
        ]),
        ('close_circle', "DUMP TO A PVC — RULED OUT", [
            "Feasible, but it buys nothing here: a fresh logical dump every run is not "
            "incremental, and it needs storage the quiesce pattern does not.",
            "",
            "Choose it only if you need granular restore — see the limitation opposite.",
        ]),
    ],
    note=("The limitation you are accepting.",
          "Granular restore is not possible: the whole PVC is restored, so you cannot "
          "recover a single table or database. If that matters more than incrementality, "
          "switch to pattern 9, a logical dump on a temporary PVC."))

d.flow(
    "Pattern 2 — quiesce and unquiesce",
    "The blueprint holds a lock; Kasten does the work in the middle",
    [
        ('lock_security', "backupPrehook",
         "FLUSH TABLES WITH READ LOCK\nFLUSH LOGS\n\nNew writes block; dirty\npages "
         "and binlogs flush"),
        ('shield_check', "KASTEN SNAPSHOTS THE PVC",
         "A CSI snapshot of\nstorage-<name>-0 while the\nlock is held — so the disk\nis "
         "crash-consistent"),
        ('lock_unlock', "backupPosthook",
         "UNLOCK TABLES\n\nNormal operation resumes as\nsoon as the snapshot is\nready"),
        ('checkbox_multiple', "restorePosthook",
         "Give the StatefulSet its\nowner back, wait for the CR\nto reach Ready, then\n"
         "SELECT 1"),
    ],
    note=("Why no unlock is needed on the restore side.",
          "FLUSH TABLES WITH READ LOCK is session-level, in-memory state — it never "
          "reaches the disk. The restored volume therefore shows InnoDB a clean "
          "checkpoint, and MariaDB starts normally with no unlock step. That is what "
          "makes this pattern's restore path so short."))

d.table_slide(
    "Versions and the ownership chain",
    "Kasten discovers the PVC by following ownership down from the MariaDB custom resource",
    ["Component", "Version"],
    [
        ("Kubernetes", "1.33 (EKS)"),
        ("Kasten", "9.0.11"),
        ("mariadb-operator (Helm)", "25.10.4"),
        ("MariaDB", "11.8.5"),
        ("Tools image", "kasten-tools:9.0.11"),
    ],
    col_widths=[3.4, 2.45],
    row_heights=[0.55] * 6,
    side=('node_tree', "FROM CR TO PVC",
          "MariaDB CR — k8s.mariadb.com/v1alpha1\n"
          "    StatefulSet <name>\n"
          "        Pod <name>-0\n"
          "        PVC storage-<name>-0\n"
          "Kasten walks this chain from the CR, so the data PVC is discovered without "
          "being named anywhere.\n"
          "The blueprint is bound to the MariaDB custom resource through a "
          "BlueprintBinding — not to the StatefulSet — so adding another database type "
          "never means editing this blueprint.\n"
          "The operator creates the root password Secret by default; the blueprint "
          "reads it from there."))

d.table_slide(
    "Blueprint actions",
    "Four actions. Deploy the Blueprint and the BlueprintBinding in kasten-io.",
    ["Action", "What it does"],
    [
        ("backupPrehook",
         "FLUSH TABLES WITH READ LOCK; FLUSH LOGS; — quiesces MariaDB so the disk "
         "Kasten captures is crash-consistent."),
        ("backupPosthook",
         "UNLOCK TABLES; — unquiesces once the Kasten PVC snapshot is ready."),
        ("restorePrehook",
         "Kasten 9.0.10+, in-place restore only. Deletes the MariaDB CR, then the "
         "StatefulSet, and waits until the pod is gone (fails after 300 s)."),
        ("restorePosthook",
         "Sets the restored CR as owner of the StatefulSet if it has none, waits until "
         "the CR is Ready=True, then runs SELECT 1 in the pod."),
    ],
    col_widths=[2.8, 9.5],
    row_heights=[0.5, 0.75, 0.6, 0.75, 0.75],
    cards=[
        ('instance_hexagon', "WHY A CUSTOM TOOLS IMAGE", [
            "The restorePrehook KubeTask needs kubectl, which the stock "
            "gcr.io/kasten-images/kanister-tools image does not include. The blueprint "
            "uses the shared kasten-tools image, built from "
            "images/kasten-tools/Dockerfile at the repository root. Match its tag to "
            "the Kasten version on your cluster."]),
        ('checkbox_multiple', "WHAT YOU NEED IN PLACE", [
            "The mariadb-operator Helm charts (CRDs, then operator) installed, a Secret holding "
            "the MariaDB root password, and a storage class backed by a CSI driver that "
            "supports snapshots with a matching VolumeSnapshotClass registered with "
            "Kasten."]),
    ])

d.hero(
    "BEFORE EVERY RESTORE", "THE CR MUST GO FIRST",
    body="Leave the operator reconciling and it recreates the PVC the moment Kasten "
         "deletes it.\nThe restore then times out. On Kasten 9.0.10+ the "
         "restorePrehook action deletes the CR for you.",
    pills=["restorePrehook deletes the CR", "Waits for the pod to go", "Then Kasten restores"],
    icon='error_warning', polarity='neg')

d.split_dark(
    "What restorePrehook does",
    "Stop the operator.\n", "Then let it rebuild.",
    [
        ("01", "THE HOOK DELETES THE MARIADB CR",
         "Kasten calls restorePrehook before it changes anything. The hook deletes the "
         "CR, so the operator stops, then the StatefulSet (a restored one has no owner "
         "and would stay). It waits until the pod is gone; it fails after 300 s."),
        ("02", "KASTEN RESTORES THE PVC AND THE CR",
         "Kasten restores the PVC, the StatefulSet and the MariaDB CR. The operator "
         "takes the CR back and MariaDB starts on the restored PVC. restorePosthook "
         "then gives the StatefulSet its owner back."),
    ],
    left_body="The operator and Kasten both act on the PVC, so the operator must stop "
              "first. The hook runs only when the CR exists (in-place restore); after a "
              "namespace loss there is nothing to stop. On Kasten before 9.0.10 the "
              "action is ignored: run the same steps by hand (see the README).")

d.hero(
    "AFTER A RESTORE", "PUT THE OWNER BACK",
    body="A StatefulSet restored by Kasten has no owner reference. Then the next backups "
         "skip\nbackupPrehook and backupPosthook: Complete, no error, and no quiesce. "
         "restorePosthook sets the owner again.",
    pills=["Tested on Kasten 9.0.11", "Check: Lock acquired in the log", "Repair by hand once if needed"],
    icon='error_warning', polarity='neg')

d.ending("QUIESCE, SNAPSHOT, UNLOCK",
         "The blueprint holds a lock for a moment. Kasten does everything else.\n"
         "github.com/kastenhq/blueprint-ai — mariadb-community-operator-standalone-example")

d.save()
