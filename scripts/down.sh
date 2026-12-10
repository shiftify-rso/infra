#!/usr/bin/env bash
# Delete the kind cluster and the local registry. All cluster data (DBs, topics, realm) is lost.
source "$(dirname "$0")/lib.sh"

if cluster_exists; then
  info "deleting kind cluster $CLUSTER_NAME"
  kind delete cluster --name "$CLUSTER_NAME"
else
  info "cluster $CLUSTER_NAME does not exist"
fi

if [ "${KEEP_REGISTRY:-0}" != "1" ] && docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
  info "removing registry $REGISTRY_NAME"
  docker rm -f "$REGISTRY_NAME" >/dev/null
fi
