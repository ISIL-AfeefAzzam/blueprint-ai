#!/usr/bin/env bash
# Step 3: measure the downtime of one stop / snapshot / start, without Kasten.
#
#   ./downtime.sh <label>
#
# Prints one line: label, data on the volumes, and the time of each part:
#   stop      scale to 0 until every pod is deleted
#   snapshot  CSI snapshots of every PVC until all are readyToUse
#   ready     scale up until every pod is ready (readiness probe /v1/.well-known/ready)
#   healthy   until /v1/nodes reports every node HEALTHY
#   query     until a nearVector search on the collection Bench returns a result
#   total     from the scale to 0 to the first successful query: the downtime clients see
set -euo pipefail
LABEL=${1:?label}
NS=${NS:-weaviate-test}; STS=weaviate; VSC=${VSC:-ebs-vsc}
REPLICAS=$(kubectl get sts $STS -n $NS -o jsonpath='{.spec.replicas}')
[ "$REPLICAS" -gt 0 ] || { echo "ERROR: $NS/$STS is at 0 replicas" >&2; exit 1; }
TOOL="kubectl exec -n $NS wv-tools -- python3"
now() { date +%s; }

USED=$(for i in $(seq 0 $((REPLICAS-1))); do kubectl exec -n $NS $STS-$i -c weaviate -- du -sm /var/lib/weaviate | cut -f1; done | paste -sd+ - | bc)
OBJ=$($TOOL /tool/wv.py http://weaviate counts | awk '$1=="Bench"{print $2}')

# If anything below fails, start Weaviate again rather than leave it stopped.
trap 'echo "downtime.sh failed at line $LINENO, starting Weaviate again" >&2; kubectl scale sts $STS -n $NS --replicas=$REPLICAS >/dev/null' ERR
T0=$(now)
kubectl scale sts $STS -n $NS --replicas=0 >/dev/null
kubectl wait pod -n $NS -l app=weaviate --for=delete --timeout=900s >/dev/null
T1=$(now)
for i in $(seq 0 $((REPLICAS-1))); do
kubectl apply -f - >/dev/null <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: dt-$LABEL-$i, namespace: $NS}
spec: {volumeSnapshotClassName: $VSC, source: {persistentVolumeClaimName: weaviate-data-$STS-$i}}
EOF
done
for i in $(seq 0 $((REPLICAS-1))); do
  until [ "$(kubectl get volumesnapshot dt-$LABEL-$i -n $NS -o jsonpath='{.status.readyToUse}')" = true ]; do sleep 2; done
done
T2=$(now)
kubectl scale sts $STS -n $NS --replicas=$REPLICAS >/dev/null
kubectl rollout status sts/$STS -n $NS --timeout=3600s >/dev/null
T3=$(now)
until $TOOL -c "
import json,sys,urllib.request
n=json.load(urllib.request.urlopen('http://weaviate/v1/nodes',timeout=10))['nodes']
sys.exit(0 if len(n)==$REPLICAS and all(x['status']=='HEALTHY' for x in n) else 1)" 2>/dev/null; do sleep 2; done
T4=$(now)
until $TOOL -c "
import json,sys,urllib.request
q={'query':'{Get{Bench(nearVector:{vector:[%s]},limit:1){n}}}' % ','.join(['0.5']*128)}
r=urllib.request.Request('http://weaviate/v1/graphql',json.dumps(q).encode(),{'Content-Type':'application/json'})
d=json.load(urllib.request.urlopen(r,timeout=30))
sys.exit(0 if d.get('data',{}).get('Get',{}).get('Bench') else 1)" 2>/dev/null; do sleep 2; done
T5=$(now)
echo "DOWNTIME label=$LABEL objects=$OBJ used_mib=$USED stop=$((T1-T0)) snapshot=$((T2-T1)) ready=$((T3-T2)) healthy=$((T4-T3)) query=$((T5-T4)) total=$((T5-T0))"
for i in $(seq 0 $((REPLICAS-1))); do kubectl delete volumesnapshot dt-$LABEL-$i -n $NS --wait=false >/dev/null; done
