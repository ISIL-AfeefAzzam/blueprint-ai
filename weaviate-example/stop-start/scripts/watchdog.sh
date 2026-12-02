#!/usr/bin/env bash
# Runs in a Job created by stop.sh. Starts Weaviate again if it is still stopped after
# the delay, which means backupPosthook did not run or did not finish (for example,
# the backup was cancelled).
# Usage: watchdog.sh <namespace> <statefulset> <seconds>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; STS="$2"; DELAY="$3"
sleep "$DELAY"
JSON=$(kubectl get sts "$STS" -n "$NS" -o json)
CURRENT=$(jq -r '.spec.replicas' <<<"$JSON")
SAVED=$(jq -r --arg a "$ANN" '.metadata.annotations[$a] // empty' <<<"$JSON")
if [ "$CURRENT" = 0 ] && [ -n "$SAVED" ]; then
  echo "WATCHDOG: $NS/$STS still stopped after ${DELAY}s, starting it with replicas=$SAVED"
  kubectl scale sts "$STS" -n "$NS" --replicas="$SAVED"
  "$(dirname "$0")/wait-ready.sh" "$NS" "$STS"
  kubectl annotate sts "$STS" -n "$NS" "$ANN-"
elif [ -n "$SAVED" ]; then
  echo "WATCHDOG: $NS/$STS already running (replicas=$CURRENT), removing the stale $ANN"
  kubectl annotate sts "$STS" -n "$NS" "$ANN-"
else
  echo "WATCHDOG: $NS/$STS replicas=$CURRENT, nothing to do"
fi
