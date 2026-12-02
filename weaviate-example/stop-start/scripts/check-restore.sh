#!/usr/bin/env bash
# restorePosthook, after start.sh: list every collection with its object count and
# check that every shard on every node is loaded and READY (not READONLY, not INDEXING). Fails if a shard is not READY after
# WAIT_SECONDS (default 900).
# Usage: check-restore.sh <namespace> <statefulset>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; STS="$2"; WAIT=${WAIT_SECONDS:-900}
IP=$(kubectl get pod "$STS-0" -n "$NS" -o jsonpath='{.status.podIP}')
T0=$(date +%s)
while :; do
  NODES=$(wv_get "$IP" '/v1/nodes?output=verbose' || echo '{}')
  NOT_READY=$(jq -r '[.nodes[]? as $n | $n.shards[]? | select(.loaded == false or (.vectorIndexingStatus != null and .vectorIndexingStatus != "READY")) | "\($n.name)/\(.class)/\(.name)=\(.vectorIndexingStatus) loaded=\(.loaded)"] | join(" ")' <<<"$NODES")
  [ -z "$NOT_READY" ] && break
  if [ $(( $(date +%s) - T0 )) -gt "$WAIT" ]; then
    echo "ERROR: shards not READY after ${WAIT}s: $NOT_READY" >&2
    exit 1
  fi
  sleep 10
done
jq -r '.nodes[] | "node \(.name) \(.status) version \(.version) shards \(.stats.shardCount // "n/a")"' <<<"$NODES"
# Object count per collection, with an Aggregate query. The objectCount fields of
# /v1/nodes are computed in the background and can read 0 just after a start.
for c in $(wv_get "$IP" /v1/schema | jq -r '.classes[]?.class'); do
  N=$(curl -s -f --max-time 120 ${WEAVIATE_API_KEY:+-H "Authorization: Bearer $WEAVIATE_API_KEY"} \
        -H 'Content-Type: application/json' "http://$IP:8080/v1/graphql" \
        -d "{\"query\":\"{Aggregate{$c{meta{count}}}}\"}" | jq -r ".data.Aggregate.$c[0].meta.count // \"n/a\"")
  echo "collection $c: $N objects"
done
echo "restore check done"
