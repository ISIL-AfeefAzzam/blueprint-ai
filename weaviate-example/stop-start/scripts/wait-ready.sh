#!/usr/bin/env bash
# Waits until every pod of the StatefulSet is ready and every node reports HEALTHY in
# /v1/nodes. Fails after WAIT_SECONDS (default 1800).
# Usage: wait-ready.sh <namespace> <statefulset>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
NS="$1"; STS="$2"; WAIT=${WAIT_SECONDS:-1800}
kubectl rollout status sts "$STS" -n "$NS" --timeout="${WAIT}s"
WANT=$(kubectl get sts "$STS" -n "$NS" -o jsonpath='{.spec.replicas}')
[ "$WANT" = 0 ] && { echo "StatefulSet at 0 replicas, nothing to wait for"; exit 0; }
IP=$(kubectl get pod "$STS-0" -n "$NS" -o jsonpath='{.status.podIP}')
T0=$(date +%s)
while :; do
  NODES=$(wv_get "$IP" /v1/nodes || echo '{}')
  HEALTHY=$(jq '[.nodes[]? | select(.status=="HEALTHY")] | length' <<<"$NODES")
  [ "$HEALTHY" -ge "$WANT" ] && break
  if [ $(( $(date +%s) - T0 )) -gt "$WAIT" ]; then
    echo "ERROR: $HEALTHY of $WANT nodes HEALTHY after ${WAIT}s" >&2
    jq -c '[.nodes[]? | {name, status}]' <<<"$NODES" >&2
    exit 1
  fi
  sleep 5
done
echo "$HEALTHY of $WANT nodes HEALTHY"
