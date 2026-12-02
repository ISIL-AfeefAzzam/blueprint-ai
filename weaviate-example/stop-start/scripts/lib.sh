#!/usr/bin/env bash
# Shared helpers, sourced by the other scripts.
ANN="blueprint-ai/weaviate-replicas"
fingerprint() { echo "weaviate scripts $(cat "$(dirname "$0")"/*.sh | sha256sum | cut -c1-12)"; }
selector() {  # label selector of the StatefulSet's pods
  kubectl get sts "$2" -n "$1" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")'
}
# GET on the REST API of one pod (port 8080), from the KubeTask pod in kasten-io.
# WEAVIATE_API_KEY is optional: set it when anonymous access is disabled.
wv_get() {  # <pod-ip> <path>
  curl -s -f --max-time 30 ${WEAVIATE_API_KEY:+-H "Authorization: Bearer $WEAVIATE_API_KEY"} "http://$1:8080$2"
}
