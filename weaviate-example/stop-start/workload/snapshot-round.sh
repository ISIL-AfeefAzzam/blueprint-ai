#!/usr/bin/env bash
# Step 3 manual validation, one round, no Kasten and no blueprint.
#
#   ./snapshot-round.sh <none|sync|stop> <round-number>
#
#   none   CSI snapshots of the running Weaviate nodes, no preparation
#   sync   run sync in every Weaviate pod first, Weaviate keeps running
#   stop   scale the StatefulSet to 0 and wait until every pod is deleted
#          (what the blueprint's backupPrehook does), then start it again after the snapshots
#
# Then: rebuild the snapshots in the namespace weaviate-verify (same PVC names), install
# the same chart there (same pod names, which Weaviate uses as node names), and check:
#   - every node becomes ready within 15 minutes
#   - BackupTest still holds its 3 seed objects
#   - Stress holds seq 1..N with no gap, N >= the last ACK read before the preparation
#   - the Weaviate logs of the copy have no error line
# The original is stopped while the copy runs, so the copy cannot reach it.
set -euo pipefail
MODE=${1:?none|sync|stop}; ROUND=${2:?round number}
NS=weaviate-test; VNS=weaviate-verify; STS=weaviate; REPLICAS=3
VSC=${VSC:-ebs-vsc}; CHART_VERSION=${CHART_VERSION:-17.9.0}
VALUES=${VALUES:-$(dirname "$0")/../../workload/values.yaml}
EXTRA_VALUES=${EXTRA_VALUES:-}   # optional second values file (for example the "frequent flush" one)
T() { date +%s; }

ACK=$(kubectl logs -n $NS wv-writer --tail=400 | grep '^ACK' | tail -1 | awk '{print $2}')
ACK=${ACK:-0}
echo "last ACK before the preparation: $ACK"

case "$MODE" in
  sync)
    for i in $(seq 0 $((REPLICAS-1))); do kubectl exec -n $NS $STS-$i -c weaviate -- sync & done; wait ;;
  stop)
    T0=$(T)
    kubectl scale sts $STS -n $NS --replicas=0 >/dev/null
    kubectl wait pod -n $NS -l app=weaviate --for=delete --timeout=900s >/dev/null
    echo "STOP took $(( $(T) - T0 )) s" ;;
esac

T0=$(T)
for i in $(seq 0 $((REPLICAS-1))); do
kubectl apply -f - >/dev/null <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: r$ROUND-$i, namespace: $NS}
spec:
  volumeSnapshotClassName: $VSC
  source: {persistentVolumeClaimName: weaviate-data-$STS-$i}
EOF
done
for i in $(seq 0 $((REPLICAS-1))); do
  until [ "$(kubectl get volumesnapshot r$ROUND-$i -n $NS -o jsonpath='{.status.readyToUse}')" = true ]; do sleep 3; done
done
echo "SNAPSHOT took $(( $(T) - T0 )) s"

if [ "$MODE" = stop ]; then
  T0=$(T)
  kubectl scale sts $STS -n $NS --replicas=$REPLICAS >/dev/null
  kubectl rollout status sts/$STS -n $NS --timeout=1800s >/dev/null
  echo "START (pods ready) took $(( $(T) - T0 )) s"
fi

# Stop the original before the copy starts.
kubectl scale sts $STS -n $NS --replicas=0 >/dev/null
kubectl wait pod -n $NS -l app=weaviate --for=delete --timeout=900s >/dev/null

kubectl create ns $VNS >/dev/null
for i in $(seq 0 $((REPLICAS-1))); do
  CONTENT=$(kubectl get volumesnapshot r$ROUND-$i -n $NS -o jsonpath='{.status.boundVolumeSnapshotContentName}')
  HANDLE=$(kubectl get volumesnapshotcontent "$CONTENT" -o jsonpath='{.status.snapshotHandle}')
  SIZE=$(kubectl get pvc weaviate-data-$STS-$i -n $NS -o jsonpath='{.spec.resources.requests.storage}')
  SC=$(kubectl get pvc weaviate-data-$STS-$i -n $NS -o jsonpath='{.spec.storageClassName}')
kubectl apply -f - >/dev/null <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotContent
metadata: {name: verify-r$ROUND-$i}
spec:
  deletionPolicy: Retain
  driver: ebs.csi.aws.com
  source: {snapshotHandle: $HANDLE}
  volumeSnapshotClassName: $VSC
  volumeSnapshotRef: {name: r$ROUND-$i, namespace: $VNS}
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: r$ROUND-$i, namespace: $VNS}
spec:
  volumeSnapshotClassName: $VSC
  source: {volumeSnapshotContentName: verify-r$ROUND-$i}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: weaviate-data-$STS-$i, namespace: $VNS}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $SC
  resources: {requests: {storage: $SIZE}}
  dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name: r$ROUND-$i}
EOF
done

T0=$(T)
helm install $STS weaviate/weaviate --version "$CHART_VERSION" -n $VNS -f "$VALUES" \
  ${EXTRA_VALUES:+-f "$EXTRA_VALUES"} >/dev/null
STARTED=no
kubectl rollout status sts/$STS -n $VNS --timeout=900s >/dev/null && STARTED=yes
echo "copy started: $STARTED after $(( $(T) - T0 )) s"

RESULT=FAIL; SEED=FAIL; STRESS=FAIL
TOOL="kubectl exec -n $NS wv-tools -- python3 /tool/wv.py http://weaviate.$VNS.svc"
if [ $STARTED = yes ]; then
  $TOOL check-seed && SEED=OK || true
  $TOOL check-stress "$ACK" && STRESS=OK || true
  [ $SEED = OK ] && [ $STRESS = OK ] && RESULT=OK
fi
ERRS=0
for i in $(seq 0 $((REPLICAS-1))); do
  E=$(kubectl logs -n $VNS $STS-$i -c weaviate 2>/dev/null | grep -c '"level":"error"\|"level":"fatal"\|panic:' || true)
  ERRS=$((ERRS + E))
  kubectl logs -n $VNS $STS-$i -c weaviate 2>/dev/null | grep '"level":"error"\|"level":"fatal"\|panic:' \
    | jq -r '"  \(.msg // .) \(.error // "")"' 2>/dev/null | sort | uniq -c | head -5 || true
done
echo "error lines in the copy logs: $ERRS"
echo "ROUND $ROUND mode=$MODE started=$STARTED seed=$SEED stress=$STRESS result=$RESULT errors=$ERRS"

if [ "${KEEP:-}" = 1 ] || { [ "${KEEP_IF_BROKEN:-}" = 1 ] && [ $RESULT != OK ]; }; then
  echo "KEEP: copy left in $VNS, original left stopped"; exit 0
fi
helm uninstall $STS -n $VNS >/dev/null
kubectl delete ns $VNS --wait=true >/dev/null
for i in $(seq 0 $((REPLICAS-1))); do
  kubectl delete volumesnapshotcontent verify-r$ROUND-$i --ignore-not-found >/dev/null
  kubectl delete volumesnapshot r$ROUND-$i -n $NS --wait=false >/dev/null
done
kubectl scale sts $STS -n $NS --replicas=$REPLICAS >/dev/null
kubectl rollout status sts/$STS -n $NS --timeout=1800s >/dev/null
echo "original restarted"
