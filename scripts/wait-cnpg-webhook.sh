#!/usr/bin/env bash
# Readiness gate: CNPG's admission webhook accepts requests. The operator pod turns Ready a moment before
# its webhook Service is reachable, and every Cluster apply goes through the webhook, so a server-side
# dry-run of a minimal Cluster is retried until it is admitted.
source "$(dirname "$0")/lib.sh"

for _ in $(seq 1 60); do
  if kc create --dry-run=server -o name -f - >/dev/null 2>&1 <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: webhook-probe, namespace: platform}
spec: {instances: 1, storage: {size: 1Gi}}
YAML
  then
    info "CNPG webhook ready"
    exit 0
  fi
  sleep 2
done
die "CNPG webhook not reachable after 120 s"
