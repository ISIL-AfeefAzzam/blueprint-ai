#!/usr/bin/env bash
# restorePosthook, after start.sh: wait until every collection of the database
# "default" is loaded again, and print its row count. Fails if a collection is still
# loading after 10 minutes: a restored segment that cannot be read keeps the
# collection in LoadStateLoading forever.
# REST v2 on Milvus 2.4 cannot list databases, so only "default" is checked.
# Usage: check-restore.sh <namespace> <statefulset>
set -euo pipefail
echo "milvus-standalone scripts $(cat "$(dirname "$0")"/*.sh | sha256sum | cut -c1-12)"
NS="$1"; STS="$2"
SELECTOR=$(kubectl get sts "$STS" -n "$NS" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
POD=$(kubectl get pod -n "$NS" -l "$SELECTOR" -o jsonpath='{.items[0].metadata.name}')
post() { kubectl exec -n "$NS" "$POD" -c milvus -- curl -s --max-time 60 -X POST \
           -H 'Content-Type: application/json' "http://127.0.0.1:19530/v2/vectordb/$1" -d "$2"; }

COLLS=$(post collections/list '{}' | jq -r '.data[]?')
[ -z "$COLLS" ] && echo "no collection in database default"
FAILED=0
for c in $COLLS; do
  STATE=unknown
  for _ in $(seq 1 60); do
    STATE=$(post collections/get_load_state "{\"collectionName\":\"$c\"}" | jq -r '.data.loadState // "unknown"')
    [ "$STATE" != LoadStateLoading ] && break
    sleep 10
  done
  COUNT=n/a
  if [ "$STATE" = LoadStateLoaded ]; then
    # Just after the load, count(*) can be higher than the real number of rows
    # (seen on 2.4.15: 357250 for 303550 rows). Report it once two counts 30 s apart
    # agree; clients that already write again keep it changing, so give up after 5 tries.
    PREV=x
    for _ in 1 2 3 4 5; do
      COUNT=$(post entities/query "{\"collectionName\":\"$c\",\"filter\":\"\",\"outputFields\":[\"count(*)\"]}" | jq -r '.data[0]["count(*)"] // "n/a"')
      [ "$COUNT" = "$PREV" ] && break
      PREV=$COUNT; sleep 30
    done
    [ "$COUNT" != "$PREV" ] && COUNT="$COUNT (still changing)"
  fi
  echo "collection $c: $STATE, rows: $COUNT"
  [ "$STATE" = LoadStateLoading ] && FAILED=1
done
if [ $FAILED = 1 ]; then
  echo "ERROR: a collection is still loading after 600 s. Look for 'read binlog failed' in the Milvus log." >&2
  exit 1
fi
echo "restore check done"
