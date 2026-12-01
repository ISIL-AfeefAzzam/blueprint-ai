#!/usr/bin/env bash
# Step 3 manual validation, one round, no Kasten and no blueprint.
#
#   ./snapshot-round.sh <none|sync|stop> <round-number>
#
#   none   take the CSI snapshot of the running Milvus with no preparation
#   sync   run sync in the Milvus pod first, Milvus keeps running
#   stop   scale the StatefulSet to 0 and wait until the pod is deleted
#          (what the blueprint's backupPrehook does)
#
# Then: wait for the snapshot, clone it into a new PVC, start a second Milvus
# (milvus-verify) on the clone, and check:
#   - it starts (healthz) within 10 minutes
#   - backup_test still holds its 3 seed vectors
#   - stress holds ids 1..N with no gap and no duplicate, N >= last ACK before the snapshot
#   - the log of milvus-verify has no panic / corrupt / checksum error
set -euo pipefail
MODE=${1:?none|sync|stop}; ROUND=${2:?round number}
NS=milvus-test; SC=managed-csi-premium; VSC=${VSC:-csi-azuredisk-vsc}
SNAP=milvus-round-$ROUND; CLONE=milvus-verify-$ROUND

# Read the last acknowledged id BEFORE the preparation: an insert acknowledged
# after the sync may still be only in the page cache when the snapshot is taken.
ACK=$(kubectl logs -n $NS milvus-writer --tail=200 | grep '^ACK' | tail -1 | awk '{print $2}')
echo "last ACK before the preparation: ${ACK:-none}"

if [ "$MODE" = sync ]; then
  kubectl exec -n $NS milvus-0 -c milvus -- sync
fi
if [ "$MODE" = stop ]; then
  T0=$(date +%s)
  kubectl scale sts milvus -n $NS --replicas=0 >/dev/null
  kubectl wait --for=delete pod/milvus-0 -n $NS --timeout=300s >/dev/null 2>&1 || true
  echo "Milvus stopped in $(( $(date +%s) - T0 )) s"
fi


kubectl apply -f - <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: $SNAP, namespace: $NS}
spec:
  volumeSnapshotClassName: $VSC
  source: {persistentVolumeClaimName: data-milvus-0}
EOF
until [ "$(kubectl get volumesnapshot $SNAP -n $NS -o jsonpath='{.status.readyToUse}')" = true ]; do sleep 3; done
echo "snapshot ready"

# The snapshot holds the session addresses (pod IP and ports) that the original
# registered in its embedded etcd. A copy started while the original runs connects
# to the original's query node and answers with the ORIGINAL's data. Stop the
# original before starting the copy, so the copy can only use its own volume.
kubectl scale sts milvus -n $NS --replicas=0 >/dev/null
kubectl wait --for=delete pod/milvus-0 -n $NS --timeout=180s >/dev/null 2>&1 || true

kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $CLONE, namespace: $NS}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $SC
  resources: {requests: {storage: 10Gi}}
  dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name: $SNAP}
---
apiVersion: v1
kind: Pod
metadata: {name: $CLONE, namespace: $NS, labels: {app: milvus-verify}}
spec:
  securityContext: {runAsNonRoot: true, runAsUser: 1000, fsGroup: 1000}
  containers:
    - name: milvus
      image: milvusdb/milvus:v2.4.15
      command: ["milvus", "run", "standalone"]
      env:
        - {name: ETCD_USE_EMBED, value: "true"}
        - {name: ETCD_DATA_DIR, value: /var/lib/milvus/etcd}
        - {name: ETCD_CONFIG_PATH, value: /milvus/configs/embedEtcd.yaml}
        - {name: COMMON_STORAGETYPE, value: local}
        - {name: MQ_TYPE, value: rocksmq}
      resources: {requests: {cpu: 250m, memory: 1Gi}, limits: {cpu: 2000m, memory: 4Gi}}
      volumeMounts:
        - {name: data, mountPath: /var/lib/milvus}
        - {name: embed-etcd, mountPath: /milvus/configs/embedEtcd.yaml, subPath: embedEtcd.yaml}
  volumes:
    - {name: data, persistentVolumeClaim: {claimName: $CLONE}}
    - {name: embed-etcd, configMap: {name: milvus-embed-etcd}}
EOF

T0=$(date +%s); STARTED=no
while [ $(( $(date +%s) - T0 )) -lt 600 ]; do
  if kubectl exec -n $NS $CLONE -- curl -s -f --max-time 5 http://127.0.0.1:9091/healthz >/dev/null 2>&1; then STARTED=yes; break; fi
  sleep 5
done
echo "verify Milvus started: $STARTED after $(( $(date +%s) - T0 )) s"

q() { kubectl exec -n $NS $CLONE -- curl -s --max-time 120 -X POST -H 'Content-Type: application/json' \
        "http://127.0.0.1:19530/v2/vectordb/$1" -d "$2"; }
cnt() { q entities/query "{\"collectionName\":\"$1\",\"filter\":\"$2\",\"outputFields\":[\"count(*)\"]}" \
        | sed -n 's/.*"count(\*)":\([0-9]*\).*/\1/p'; }

RESULT=FAIL
if [ $STARTED = yes ]; then
  # collections are loaded and the message log replayed asynchronously:
  # wait until two counts 20 s apart are equal
  P=x; for _ in $(seq 1 30); do C=$(cnt stress ""); [ -n "$C" ] && [ "$C" = "$P" ] && break; P=$C; sleep 20; done
  SEED=$(cnt backup_test "")
  LOW=$(cnt stress "id <= ${C:-0}"); HIGH=$(cnt stress "id > ${C:-0}")
  echo "backup_test=$SEED stress count=$C ids<=count: $LOW ids>count: $HIGH (ack before snapshot: $ACK)"
  if [ "$SEED" = 3 ] && [ -n "$C" ] && [ "$LOW" = "$C" ] && [ "$HIGH" = 0 ] && [ "$C" -ge "${ACK:-0}" ]; then RESULT=OK; fi
fi
ERRS=$(kubectl logs -n $NS $CLONE 2>/dev/null | grep -cE '\[(ERROR|FATAL)\]|panic:' || true)
echo "error lines in verify log: $ERRS"
echo "ROUND $ROUND mode=$MODE started=$STARTED result=$RESULT errors=$ERRS"
restart_original() { kubectl scale sts milvus -n $NS --replicas=1 >/dev/null
  kubectl rollout status sts/milvus -n $NS --timeout=600s >/dev/null; }
{ [ "${KEEP:-}" = 1 ] || { [ "${KEEP_IF_BROKEN:-}" = 1 ] && { [ -z "${C:-}" ] || [ "$ERRS" != 0 ]; }; }; } && { echo "KEEP=1: original left stopped, clone kept"; exit 0; }
kubectl delete pod $CLONE -n $NS --wait=true >/dev/null
kubectl delete pvc $CLONE -n $NS --wait=false >/dev/null
kubectl delete volumesnapshot $SNAP -n $NS --wait=false >/dev/null
restart_original
echo "original restarted"
