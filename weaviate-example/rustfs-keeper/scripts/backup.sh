#!/usr/bin/env bash
# backupPrehook: ask Weaviate for a native backup to the keeper (module backup-s3), wait
# until it succeeds, prune the keeper, then flush the keeper volume. Prints the backup id
# as a Kanister output (kando).
#
# Chain: a full backup, then incremental backups, each based on the previous one, until
# the chain holds FULL_EVERY backups (annotation blueprint-ai/weaviate-full-every on the
# keeper Deployment, default 7). Then a new full backup starts a new chain, and the
# previous chain is deleted from the keeper: the Kasten restore points that need it
# hold their own copy of the keeper volume.
# Usage: backup.sh <namespace> <keeper deployment>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; KEEPER="$2"
load_context
FULL_EVERY=$(jq -r '.metadata.annotations["blueprint-ai/weaviate-full-every"] // "7"' <<<"$KEEPER_JSON")
echo "Weaviate $NS/$STS, keeper $S3_URL bucket $BUCKET, full backup every $FULL_EVERY"

# Backups made by this blueprint, newest first, successful only.
LIST=$(wv GET "/v1/backups/s3?order=desc" | jq -c '[.[]? | select(.id|startswith("kasten-")) | select(.status=="SUCCESS")]')
LAST=$(jq -r '.[0].id // empty' <<<"$LIST")
# Length of the chain that ends at LAST: follow the base of each backup to the full one.
# The REST API shows incremental_base_backup_id to root users only, so read it from the
# backup itself on the keeper: <id>/<node>/backup.json holds "baseBackupId".
NODE0=$(kubectl get sts "$STS" -n "$NS" -o jsonpath='{.metadata.name}')-0
base_of() { s3 GET "/$BUCKET/$1/$NODE0/backup.json" | grep -o '"baseBackupId":"[^"]*"' | head -1 | cut -d'"' -f4 || true; }
CHAIN=0; ID="$LAST"
while [ -n "$ID" ]; do
  CHAIN=$((CHAIN+1))
  ID=$(base_of "$ID")
  [ "$CHAIN" -gt 1000 ] && { echo "ERROR: chain loop" >&2; exit 1; }
done

NEW="kasten-$(date -u +%Y%m%d%H%M%S)"
if [ -z "$LAST" ] || [ "$CHAIN" -ge "$FULL_EVERY" ]; then
  BASE=""; echo "Full backup $NEW (previous chain: ${CHAIN} backups)"
  BODY=$(jq -cn --arg id "$NEW" '{id:$id}')
else
  BASE="$LAST"; echo "Incremental backup $NEW on $BASE (chain will hold $((CHAIN+1)))"
  BODY=$(jq -cn --arg id "$NEW" --arg b "$BASE" '{id:$id, incremental_base_backup_id:$b}')
fi
T0=$(date +%s)
RES=$(wv POST /v1/backups/s3 "$BODY"); echo "$RES"
[ "$(jq -r '.status // empty' <<<"$RES")" = STARTED ] || { echo "ERROR: backup not started" >&2; exit 1; }
wait_status "/v1/backups/s3/$NEW"
INFO=$(wv GET "/v1/backups/s3/$NEW")
echo "Backup $NEW SUCCESS in $(( $(date +%s) - T0 )) s, size $(jq -r '.size // "n/a"' <<<"$INFO") GiB"

if [ -z "$BASE" ]; then
  # New chain: delete every other backup of this blueprint from the keeper.
  for old in $(jq -r '.[] | select(.id!="'"$NEW"'") | .id' <<<"$LIST") \
             $(wv GET "/v1/backups/s3" | jq -r '.[]? | select(.id|startswith("kasten-")) | select(.status!="SUCCESS") | .id'); do
    [ "$old" = "$NEW" ] && continue
    echo "Pruning $old from the keeper"; s3_delete_prefix "$old"
  done
fi

# Flush last: every PVC the policy selects (label blueprint-ai/weaviate-keeper-data=true)
# must be synced by a pod that mounts it.
mapfile -t PVCS < <(kubectl get pvc -n "$NS" -l blueprint-ai/weaviate-keeper-data=true -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | sed '/^$/d')
[ "${#PVCS[@]}" -gt 0 ] || echo "WARNING: no PVC labelled blueprint-ai/weaviate-keeper-data=true in $NS: the backup will hold no keeper volume"
PODS=$(kubectl get pod -n "$NS" -o json)
for pvc in "${PVCS[@]}"; do
  MOUNTERS=$(jq -r --arg c "$pvc" '.items[] | select(.status.phase=="Running") | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName==$c)) | .metadata.name' <<<"$PODS")
  [ -n "$MOUNTERS" ] || echo "WARNING: PVC $pvc is mounted by no running pod: it cannot be flushed"
  for p in $MOUNTERS; do kubectl exec -n "$NS" "$p" -- sync; echo "synced $pvc in $p"; done
done
kando output backupId "$NEW"
kando output statefulSet "$STS"
