#!/usr/bin/env bash
# backupPrehook: start the watchdog, then stop every Weaviate node and wait until all
# the pods are gone.
# Usage: stop.sh <namespace> <statefulset>
set -euo pipefail
source "$(dirname "$0")/lib.sh"; fingerprint
NS="$1"; STS="$2"
WD=$("$(dirname "$0")/watchdog-name.sh" "$NS" "$STS")

JSON=$(kubectl get sts "$STS" -n "$NS" -o json)
CURRENT=$(jq -r '.spec.replicas' <<<"$JSON")
SAVED=$(jq -r --arg a "$ANN" '.metadata.annotations[$a] // empty' <<<"$JSON")
SELECTOR=$(selector "$NS" "$STS")
# Optional annotation blueprint-ai/weaviate-watchdog-seconds on the StatefulSet. Raise it
# if your snapshots take longer than 15 minutes.
WATCHDOG_SECONDS=$(jq -r '.metadata.annotations["blueprint-ai/weaviate-watchdog-seconds"] // "900"' <<<"$JSON")

if [ "$CURRENT" -gt 0 ]; then
  kubectl annotate sts "$STS" -n "$NS" --overwrite "$ANN=$CURRENT"
  echo "Saved replicas=$CURRENT in $ANN"
elif [ -n "$SAVED" ]; then
  echo "Already at 0, keeping saved replicas=$SAVED"   # a previous run stopped it
else
  echo "StatefulSet is at 0 replicas and was stopped outside this blueprint; it will stay stopped"
fi

# Kasten does not run backupPosthook when a backup is cancelled. The watchdog starts
# Weaviate again if backupPosthook has not done it within WATCHDOG_SECONDS.
SA=$(kubectl get pod "$HOSTNAME" -n kasten-io -o jsonpath='{.spec.serviceAccountName}')
IMAGE=$(kubectl get pod "$HOSTNAME" -n kasten-io -o jsonpath='{.spec.containers[0].image}')
kubectl delete job "$WD" -n kasten-io --ignore-not-found --wait=true
kubectl create -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $WD
  namespace: kasten-io
  labels: {blueprint-ai/weaviate-watchdog: "true"}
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
          configMap: {name: weaviate-scripts, defaultMode: 0755}
YAML
echo "Watchdog $WD will start Weaviate after ${WATCHDOG_SECONDS}s if backupPosthook does not"

T0=$(date +%s)
kubectl scale sts "$STS" -n "$NS" --replicas=0
# A pod object is removed only after its volumes are unmounted: once every pod is gone,
# everything Weaviate wrote is on the block devices. Weaviate flushes its memtables at
# shutdown; terminationGracePeriodSeconds of the chart is 600 s.
kubectl wait pod -n "$NS" -l "$SELECTOR" --for=delete --timeout=900s
LEFT=$(kubectl get pod -n "$NS" -l "$SELECTOR" -o name | wc -l)
if [ "$LEFT" -ne 0 ]; then
  echo "ERROR: $LEFT pod(s) still present for $SELECTOR" >&2
  exit 1
fi
echo "Weaviate $NS/$STS stopped in $(( $(date +%s) - T0 )) s, PVCs ready for snapshot"
