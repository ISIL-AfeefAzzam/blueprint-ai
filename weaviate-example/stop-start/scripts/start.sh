#!/usr/bin/env bash
# backupPosthook and restorePosthook: start Weaviate with the saved replica count, wait
# until every node is ready and reports HEALTHY, then delete the watchdog.
# Usage: start.sh <namespace> <statefulset>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; STS="$2"
WD=$("$(dirname "$0")/watchdog-name.sh" "$NS" "$STS")

SAVED=$(kubectl get sts "$STS" -n "$NS" -o json | jq -r --arg a "$ANN" '.metadata.annotations[$a] // empty')
if [ -n "$SAVED" ]; then
  kubectl scale sts "$STS" -n "$NS" --replicas="$SAVED"
else
  echo "No $ANN annotation: replicas left as they are"
fi
T0=$(date +%s)
"$(dirname "$0")/wait-ready.sh" "$NS" "$STS"
# Remove the annotation only once Weaviate is ready, so that a failed start can be
# retried (by Kasten or by the watchdog) with the same value.
[ -n "$SAVED" ] && kubectl annotate sts "$STS" -n "$NS" "$ANN-"
kubectl delete job "$WD" -n kasten-io --ignore-not-found
echo "Weaviate $NS/$STS running, ready after $(( $(date +%s) - T0 )) s"
