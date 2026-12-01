#!/usr/bin/env bash
# backupPosthook and restorePosthook: start Milvus with the saved replica count,
# wait until it is ready, then delete the watchdog.
# Usage: start.sh <namespace> <statefulset>
set -euo pipefail
echo "milvus-standalone scripts $(cat "$(dirname "$0")"/*.sh | sha256sum | cut -c1-12)"
NS="$1"; STS="$2"
ANN="blueprint-ai/milvus-replicas"
WD=$("$(dirname "$0")/watchdog-name.sh" "$NS" "$STS")

SAVED=$(kubectl get sts "$STS" -n "$NS" -o json | jq -r --arg a "$ANN" '.metadata.annotations[$a] // empty')
if [ -n "$SAVED" ]; then
  kubectl scale sts "$STS" -n "$NS" --replicas="$SAVED"
else
  echo "No $ANN annotation: replicas left as they are"
fi
# Milvus replays its message log at start; the readiness of the pod follows the
# startup probe of the StatefulSet.
kubectl rollout status sts "$STS" -n "$NS" --timeout=600s
# Remove the annotation only once Milvus is ready, so a failed start can be
# retried (by Kasten or by the watchdog) with the same value.
if [ -n "$SAVED" ]; then
  kubectl annotate sts "$STS" -n "$NS" "$ANN-"
fi
kubectl delete job "$WD" -n kasten-io --ignore-not-found
echo "Milvus $NS/$STS running"
