#!/usr/bin/env bash
# backupPrehook: start the watchdog, then stop Milvus and wait until its pod is gone.
# Usage: stop.sh <namespace> <statefulset>
set -euo pipefail
echo "milvus-standalone scripts $(cat "$(dirname "$0")"/*.sh | sha256sum | cut -c1-12)"
NS="$1"; STS="$2"
ANN="blueprint-ai/milvus-replicas"
WD=$("$(dirname "$0")/watchdog-name.sh" "$NS" "$STS")

JSON=$(kubectl get sts "$STS" -n "$NS" -o json)
CURRENT=$(jq -r '.spec.replicas' <<<"$JSON")
SAVED=$(jq -r --arg a "$ANN" '.metadata.annotations[$a] // empty' <<<"$JSON")
SELECTOR=$(jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$JSON")
# Optional: blueprint-ai/milvus-watchdog-seconds on the StatefulSet. Raise it if your
# snapshots take longer than 10 minutes.
WATCHDOG_SECONDS=$(jq -r '.metadata.annotations["blueprint-ai/milvus-watchdog-seconds"] // "600"' <<<"$JSON")

if [ "$CURRENT" -gt 1 ]; then
  echo "ERROR: $NS/$STS has $CURRENT replicas. This blueprint is for a single-pod Milvus standalone." >&2
  exit 1
fi
if [ "$CURRENT" -gt 0 ]; then
  kubectl annotate sts "$STS" -n "$NS" --overwrite "$ANN=$CURRENT"
  echo "Saved replicas=$CURRENT in $ANN"
elif [ -n "$SAVED" ]; then
  # A previous run stopped it and did not start it again: keep its value.
  echo "Already at 0, keeping saved replicas=$SAVED"
else
  echo "StatefulSet is at 0 replicas and was stopped outside this blueprint; it will stay stopped"
fi

# Kasten does not run backupPosthook when a backup is cancelled. The watchdog starts
# Milvus again if backupPosthook has not done it within WATCHDOG_SECONDS.
# It runs with the service account of this pod, which can already scale the StatefulSet.
SA=$(kubectl get pod "$HOSTNAME" -n kasten-io -o jsonpath='{.spec.serviceAccountName}')
IMAGE=$(kubectl get pod "$HOSTNAME" -n kasten-io -o jsonpath='{.spec.containers[0].image}')
kubectl delete job "$WD" -n kasten-io --ignore-not-found --wait=true
kubectl create -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $WD
  namespace: kasten-io
  labels: {blueprint-ai/milvus-watchdog: "true"}
spec:
  backoffLimit: 3
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      serviceAccountName: $SA
      restartPolicy: OnFailure
      containers:
        - name: watchdog
          image: $IMAGE
          command: [bash, /scripts/watchdog.sh, "$NS", "$STS", "$WATCHDOG_SECONDS"]
          volumeMounts: [{name: scripts, mountPath: /scripts}]
      volumes:
        - name: scripts
          configMap: {name: milvus-standalone-scripts, defaultMode: 0755}
YAML
echo "Watchdog $WD will start Milvus after ${WATCHDOG_SECONDS}s if backupPosthook does not"

T0=$(date +%s)
kubectl scale sts "$STS" -n "$NS" --replicas=0
# The pod object is removed only after its volumes are unmounted, so once it is gone
# every file Milvus wrote is on the block device, including the segment files that
# Milvus writes without fsync.
kubectl wait pod -n "$NS" -l "$SELECTOR" --for=delete --timeout=300s
LEFT=$(kubectl get pod -n "$NS" -l "$SELECTOR" -o name | wc -l)
if [ "$LEFT" -ne 0 ]; then
  echo "ERROR: $LEFT pod(s) still present for $SELECTOR" >&2
  exit 1
fi
echo "Milvus $NS/$STS stopped in $(( $(date +%s) - T0 )) s, PVC ready for snapshot"
