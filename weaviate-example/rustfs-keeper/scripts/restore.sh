#!/usr/bin/env bash
# restorePosthook: Kasten has restored the keeper volume. Wait until the keeper and every
# Weaviate node are ready, drop the collections that the backup holds, then restore the
# backup with the Weaviate restore API and wait until it succeeds.
# Usage: restore.sh <namespace> <keeper deployment> <backup id>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; KEEPER="$2"; ID="$3"
[ -n "$ID" ] || { echo "ERROR: no backup id in the restore point" >&2; exit 1; }
kubectl rollout status deploy "$KEEPER" -n "$NS" --timeout=600s
load_context
kubectl rollout status sts "$STS" -n "$NS" --timeout=1800s
WANT=$(kubectl get sts "$STS" -n "$NS" -o jsonpath='{.spec.replicas}')
for _ in $(seq 1 360); do
  WV_IP=$(kubectl get pod "$STS-0" -n "$NS" -o jsonpath='{.status.podIP}')
  H=$(wv GET /v1/nodes | jq '[.nodes[]? | select(.status=="HEALTHY")] | length' 2>/dev/null || echo 0)
  [ "$H" -ge "$WANT" ] && break; sleep 5
done
echo "$H of $WANT Weaviate nodes HEALTHY"

META=$(wv GET "/v1/backups/s3/$ID")
echo "$META" | jq -c '{id, status, incremental_base_backup_id}'
[ "$(jq -r '.status' <<<"$META")" = SUCCESS ] || { echo "ERROR: backup $ID not found as SUCCESS on the keeper" >&2; exit 1; }
CLASSES=$(wv GET "/v1/backups/s3?order=desc" | jq -r --arg i "$ID" '.[] | select(.id==$i) | .classes[]?')
EXISTING=$(wv GET /v1/schema | jq -r '.classes[]?.class')
# A restore fails if a collection of the backup already exists: drop them first.
# Collections that are not in the backup are left as they are.
for c in $CLASSES; do
  if grep -qx "$c" <<<"$EXISTING"; then echo "Dropping existing collection $c"; wv DELETE "/v1/schema/$c" >/dev/null; fi
done
T0=$(date +%s)
RES=$(wv POST "/v1/backups/s3/$ID/restore" '{}'); echo "$RES"
[ "$(jq -r '.status // empty' <<<"$RES")" = STARTED ] || { echo "ERROR: restore not started" >&2; exit 1; }
wait_status "/v1/backups/s3/$ID/restore"
echo "Restore of $ID SUCCESS in $(( $(date +%s) - T0 )) s"
for c in $CLASSES; do
  N=$(wv POST /v1/graphql "{\"query\":\"{Aggregate{$c{meta{count}}}}\"}" | jq -r ".data.Aggregate.$c[0].meta.count // \"n/a\"")
  echo "collection $c: $N objects"
done
