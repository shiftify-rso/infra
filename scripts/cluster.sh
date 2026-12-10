#!/usr/bin/env bash
# Create the kind cluster and the local image registry (idempotent).
source "$(dirname "$0")/lib.sh"

require docker 0.0.0 docker version --format '{{.Server.Version}}'
require kind "$MIN_KIND" kind version
require kubectl "$MIN_KUBECTL" kubectl version --client
require helm "$MIN_HELM" helm version --short
require tilt "$MIN_TILT" tilt version

# 1. local registry: Tilt pushes images here, the node pulls them as localhost:5001/...
if [ "$(docker inspect -f '{{.State.Running}}' "$REGISTRY_NAME" 2>/dev/null || true)" != "true" ]; then
  docker rm -f "$REGISTRY_NAME" >/dev/null 2>&1 || true
  info "starting registry $REGISTRY_NAME on 127.0.0.1:$REGISTRY_PORT"
  docker run -d --restart=always --name "$REGISTRY_NAME" \
    -p "127.0.0.1:$REGISTRY_PORT:5000" "$REGISTRY_IMAGE" >/dev/null
fi

# 2. cluster
if cluster_exists; then
  info "cluster $CLUSTER_NAME already exists"
else
  info "creating kind cluster $CLUSTER_NAME ($KIND_NODE_IMAGE)"
  kind create cluster --config "$INFRA_DIR/clusters/kind/cluster.yaml" --image "$KIND_NODE_IMAGE" --wait 120s
fi

# 3. wire the registry into the node and the kind network
docker exec "$CLUSTER_NAME-control-plane" sh -c "mkdir -p /etc/containerd/certs.d/localhost:$REGISTRY_PORT && \
  printf '[host.\"http://$REGISTRY_NAME:5000\"]\n' > /etc/containerd/certs.d/localhost:$REGISTRY_PORT/hosts.toml"
if [ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$REGISTRY_NAME")" = "null" ]; then
  docker network connect kind "$REGISTRY_NAME"
fi

# 4. advertise the registry (KEP-1755); Tilt reads this to know where to push
kc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:$REGISTRY_PORT"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
EOF

kubectl config use-context "$CONTEXT" >/dev/null
info "cluster ready: context $CONTEXT"
