#!/usr/bin/env python3
"""Concept deck for maximo-example. Content only — the slide machinery lives
in the shared toolkit at ../../ppt-tools/veeam_deck.py.

    python3 ppt-tools/build.py maximo-example
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ppt-tools'))
from veeam_deck import Deck  # noqa: E402

d = Deck('maximo', 'maximo-example')

d.title("IBM MAXIMO APPLICATION SUITE\nWITH KASTEN",
        "One application, several components — each protected its own way")

d.agenda([
    "What a Maximo installation is made of",
    "How each component is protected",
    "MongoCE: a dump on a temporary PVC",
    "DB2u: an online backup and its encryption key",
    "Restore on the same cluster, and full DR",
])

d.hero(
    "MAXIMO IS NOT ONE WORKLOAD,", "IT IS A PIPELINE OF OPERATORS",
    body="Core, Manage, the license service and the databases are installed in a strict "
         "order,\nand operators derive most objects from a few top objects. One policy "
         "and one restore\nfor everything does not work.",
    pills=["One policy per component", "Restore the top objects", "Reinstall for DR"],
    icon='node_tree')

d.table_slide(
    "Components covered by this example",
    "Three of the ten Maximo components; the others are not covered yet",
    ["Component", "Namespaces", "How Kasten protects it"],
    [
        ("MongoDB (MongoCE)", "mongoce",
         "Action-hook blueprint: mongodump of the core and catalog databases to a "
         "temporary PVC that Kasten snapshots"),
        ("MAS Core", "mas-<id>-core, cert-manager, ibm-sls, grafana",
         "One policy, no blueprint. CertificateRequest objects are excluded"),
        ("Manage", "mas-<id>-manage",
         "One policy for the namespace. PVCs by CSI snapshot, or by Veeam Backup & "
         "Replication when the storage has no snapshots"),
        ("Manage database (DB2u)", "db2u",
         "Blueprint bound to the Db2uCluster CR: online db2 backup to the permanent "
         "backup PVC"),
    ],
    col_widths=[2.6, 3.4, 6.3],
    row_heights=[0.5, 0.85, 0.75, 0.85, 0.75])

d.cards(
    "Core and Manage: metadata, not data",
    "Their state lives in Kubernetes objects; Kasten captures them with a plain policy",
    [
        ('settings_gear', "RESTORE THE TOP OBJECTS FIRST", [
            "The Suite, ManageWorkspace, ManageDeployment and ManageBuild objects drive "
            "everything else. Restore them with \"overwrite existing\", then scale the "
            "namespace down and restore the rest.",
            "",
            "Restoring the derived objects brings Maximo back in about 7 minutes, instead "
            "of the 2.5 hours an operator rebuild takes.",
        ]),
        ('close_circle', "EXCLUDE CERTIFICATEREQUEST", [
            "cert-manager creates CertificateRequest objects for a short time to issue a "
            "certificate. Their webhook rejects any update of the spec.",
            "",
            "An \"overwrite existing\" restore updates every object, so a restore point "
            "that contains them fails. Exclude them from the policy.",
        ]),
        ('folder_directory', "PVCS WITHOUT SNAPSHOTS", [
            "When the Manage file shares do not support CSI snapshots (Azure Files, for "
            "example), exclude the PVCs and back up the share with Veeam Backup & "
            "Replication as a NAS.",
            "",
            "The pvc-info-example blueprint records which volume backs which PVC.",
        ]),
    ])

d.flow(
    "MongoCE — a logical dump on a temporary PVC",
    "Pattern 9: an action hook, because the PVC must exist before Kasten discovers PVCs",
    [
        ('upload_cloud', "preBackupHook: CREATE",
         "Creates mongoce-backup-pvc\nand a mongo client pod that\nmounts it and the "
         "MongoCE\nTLS secrets"),
        ('database_storage', "MONGODUMP",
         "Dumps mas_<id>_core and\nmas_<id>_catalog for every\ninstance listed in the\n"
         "mas-instance-id ConfigMap"),
        ('shield_check', "KASTEN SNAPSHOTS + EXPORTS",
         "The policy snapshots the\nnamespace, including the\nnew PVC, and exports "
         "the\nrestore point"),
        ('close_circle', "postBackupHook: DELETE",
         "Runs after the export, on\nsuccess and on failure:\ndeletes the pod and the PVC"),
    ],
    note=("Why an action hook, and what restore does.",
          "Kasten discovers the PVCs before a blueprint-bound backupPrehook runs, so a "
          "PVC created there was not captured on the Kasten versions this was built for. "
          "To restore, restore only the backup PVC; the post-restore hook drops each "
          "database and replays the dump, but keeps the live OauthClient collection, "
          "which holds client secrets."))

d.flow(
    "DB2u — pattern 3, database snapshot on a permanent workload PVC",
    "The engine pod already mounts a backup PVC, so no extra PVC or keeper is needed",
    [
        ('database_storage', "backupPrehook: DB2 BACKUP",
         "Removes the previous image,\nthen runs an online\ndb2 backup ... include logs\n"
         "in the engine pod"),
        ('lock_password', "COPY THE KEYSTORE",
         "keystore.p12 and\nkeystore.sth are copied\nnext to the backup image"),
        ('loop_left', "SYNC",
         "The last step of the prehook,\nso the bytes are on the\ndevice Kasten "
         "captures"),
        ('shield_check', "KASTEN SNAPSHOTS ALL PVCs",
         "The backup PVC now holds\nthe image and the key\nneeded to read it"),
    ],
    note=("A DB2 backup image cannot be read without its key.",
          "DB2 encrypts the database and the backup image with the native keystore. The "
          "restore is manual and documented: restore with LOGTARGET to extract the logs "
          "embedded in the online image, then roll forward to the end of the logs."))

d.two_dark(
    "TWO KINDS OF RESTORE",
    "Same cluster, or a new cluster",
    [
        ("1", "SAME CLUSTER", "Restore with Kasten",
         "Scale the namespace down, restore the top objects and the PVCs together, then "
         "scale back up. Kasten restores volumes before other objects, so the operator "
         "finds the data in place. For Manage, restore the database while Manage is "
         "scaled down, from a restore point taken at the same time."),
        ("2", "FULL DR", "Reinstall Maximo, then restore the data",
         "Reinstall Maximo on the new cluster with the same configuration. Compare the "
         "top objects with the source, do not restore them. Then restore the Manage "
         "encryption secret and PVCs, MongoCE and the Manage database, component by "
         "component."),
    ])

d.table_slide(
    "Full DR — the order matters",
    "Each step depends on the one before it",
    ["Step", "What to do"],
    [
        ("1", "Do not restore ibm-sls, cert-manager-operator or cert-manager; grafana only "
              "if its dashboards were changed"),
        ("2", "Prepare the DR cluster: find the instance and workspace IDs"),
        ("3", "Compare the Suite, JdbcCfg and Manage top objects with the source"),
        ("4", "Set autoGenerateEncryptionKeys to false in the ManageWorkspace"),
        ("5", "Scale down Manage, then Core"),
        ("6", "Restore the Manage encryption secret and the Manage PVCs"),
        ("7", "Restore the MongoCE database"),
        ("8", "Restore the Manage database (DB2u)"),
        ("9", "Scale up Core, then Manage"),
    ],
    col_widths=[1.0, 11.3],
    row_heights=[0.45] + [0.42] * 9)

d.hero(
    "RESTORE THE DATA,", "LET THE OPERATORS OWN THE CERTIFICATES",
    body="cert-manager CAs and the DB2u SSL keystore belong to the cluster that issued "
         "them. Restoring\nthem on a new cluster mixes old and new trust anchors, and "
         "the TLS handshakes fail.",
    pills=["cert-manager not restored", "bludb_ssl.kdb not backed up",
           "JdbcCfg compared, not restored"],
    icon='lock_security', polarity='neg')

d.cards(
    "What this example does not cover",
    "Know the limits before you rely on it",
    [
        ('error_warning', "SEVEN COMPONENTS NOT COVERED", [
            "IoT Tool, Visual Inspection, Monitor, Optimizer, Collaborate, Health and "
            "Predict have no procedure here yet.",
        ]),
        ('history_clock', "BUILT ON OLDER KASTEN VERSIONS", [
            "The DB2u blueprint was tested on Kasten 8.5.5. The MongoCE blueprint uses an "
            "action hook, which late capture (Kasten 9.0.11) now replaces. Re-validate "
            "on your version.",
        ]),
        ('file_list', "RESTORE IS LARGELY MANUAL", [
            "Only MongoCE has a restore hook. Core, Manage and DB2u restores are "
            "step-by-step procedures that an operator runs.",
        ]),
    ],
    style='negative')

d.ending("ONE COMPONENT AT A TIME",
         "Protect each component the way it stores its state, and restore in the "
         "order Maximo was installed.\n"
         "github.com/kastenhq/blueprint-ai — maximo-example")

d.save()
