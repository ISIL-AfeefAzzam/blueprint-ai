#!/usr/bin/env bash
# Shared helpers, sourced by backup.sh and restore.sh. Needs: <namespace> <keeper deployment>.
fingerprint() { echo "weaviate-rustfs-keeper scripts $(cat "$(dirname "$0")"/*.sh | sha256sum | cut -c1-12)"; }

load_context() {  # sets KEEPER_JSON STS BUCKET S3_URL AK SK WV_IP
  KEEPER_JSON=$(kubectl get deploy "$KEEPER" -n "$NS" -o json)
  STS=$(jq -r '.metadata.annotations["blueprint-ai/weaviate-statefulset"] // empty' <<<"$KEEPER_JSON")
  [ -n "$STS" ] || { echo "ERROR: annotation blueprint-ai/weaviate-statefulset missing on $NS/$KEEPER" >&2; exit 1; }
  # Bucket and credentials: read from the Weaviate StatefulSet itself, so the blueprint
  # uses exactly what Weaviate uses.
  local env
  env=$(kubectl get sts "$STS" -n "$NS" -o json | jq '.spec.template.spec.containers[] | select(.name=="weaviate") | .env')
  BUCKET=$(jq -r '.[] | select(.name=="BACKUP_S3_BUCKET") | .value' <<<"$env")
  local secret
  secret=$(jq -r '.[] | select(.name=="AWS_ACCESS_KEY_ID") | .valueFrom.secretKeyRef.name' <<<"$env")
  [ -n "$BUCKET" ] && [ -n "$secret" ] || { echo "ERROR: $NS/$STS has no BACKUP_S3_BUCKET or AWS_ACCESS_KEY_ID secret" >&2; exit 1; }
  AK=$(kubectl get secret "$secret" -n "$NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
  SK=$(kubectl get secret "$secret" -n "$NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
  local port
  port=$(kubectl get svc "$KEEPER" -n "$NS" -o jsonpath='{.spec.ports[0].port}')
  S3_URL="http://$KEEPER.$NS.svc:$port"
  WV_IP=$(kubectl get pod "$STS-0" -n "$NS" -o jsonpath='{.status.podIP}')
}

# Weaviate REST API on pod 0. WEAVIATE_API_KEY is optional (anonymous access disabled).
wv() {  # <method> <path> [json body]
  curl -s --max-time 60 -X "$1" ${WEAVIATE_API_KEY:+-H "Authorization: Bearer $WEAVIATE_API_KEY"} \
    -H 'Content-Type: application/json' "http://$WV_IP:8080$2" ${3:+-d "$3"}
}
# S3 API of the keeper, signed with the same credentials as Weaviate.
s3() {  # <method> <path> [curl args]
  local m="$1" p="$2"; shift 2
  curl -s --max-time 60 -X "$m" --aws-sigv4 "aws:amz:us-east-1:s3" --user "$AK:$SK" "$@" "$S3_URL$p"
}
# Deletes every object under <prefix>/ in the bucket.
s3_delete_prefix() {
  local prefix="$1" token="" keys out n=0
  while :; do
    out=$(s3 GET "/$BUCKET?list-type=2&prefix=$prefix/${token:+&continuation-token=$(jq -rn --arg t "$token" '$t|@uri')}")
    keys=$(grep -o '<Key>[^<]*</Key>' <<<"$out" | sed 's#</\?Key>##g' || true)
    for k in $keys; do s3 DELETE "/$BUCKET/$k" -o /dev/null; n=$((n+1)); done
    token=$(grep -o '<NextContinuationToken>[^<]*' <<<"$out" | sed 's#<NextContinuationToken>##' || true)
    [ -n "$token" ] || break
  done
  echo "  deleted $n objects under $prefix/"
}

wait_status() {  # <path> : polls a backup or restore status until SUCCESS / FAILED / CANCELED
  local st=""
  for _ in $(seq 1 ${WAIT_STEPS:-720}); do
    st=$(wv GET "$1" | jq -r '.status // "UNKNOWN"')
    case "$st" in SUCCESS) return 0 ;; FAILED|CANCELED) wv GET "$1" >&2; return 1 ;; esac
    sleep 5
  done
  echo "ERROR: still $st after $(( ${WAIT_STEPS:-720} * 5 )) s" >&2; return 1
}
