#!/usr/bin/env bash
# Memory of the running local cluster: the kind node as a whole (what your machine pays) and per pod.
source "$(dirname "$0")/lib.sh"
set +o pipefail   # `| head` closes pipes early by design

kc cluster-info >/dev/null 2>&1 || die "cluster $CONTEXT is not reachable"

echo "## Node container (docker stats)"
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' \
  "$CLUSTER_NAME-control-plane" "$REGISTRY_NAME" 2>/dev/null

echo
echo "## Per namespace (kubectl top, working set)"
kc top pod -A --no-headers >/dev/null 2>&1 || warn "metrics not available yet (metrics-server needs ~1 min after start)"
kc top pod -A --no-headers 2>/dev/null | awk '
  { v=$4; if (v ~ /Mi$/) m=v+0; else if (v ~ /Gi$/) m=(v+0)*1024; else if (v ~ /Ki$/) m=(v+0)/1024; else m=v/1048576;
    ns[$1]+=m; total+=m }
  END { for (n in ns) printf "%-22s %6.0f Mi\n", n, ns[n]; printf "%-22s %6.0f Mi\n", "TOTAL (pods)", total }' | sort -k2 -n -r

echo
echo "## Top pods"
kc top pod -A --sort-by=memory 2>/dev/null | head -25
