#!/usr/bin/env bash
# Argo CD and the platform (README → Argo CD).
#   scripts/argocd.sh install <kind|aks>   install or upgrade Argo CD, then point the root app at the revision
#   scripts/argocd.sh wait <kind|aks>      wait until every app is synced and healthy
#   scripts/argocd.sh ui <kind|aks>        port-forward the UI to http://localhost:8081
#   scripts/argocd.sh wait-app kind <app>...  wait until those apps are healthy (Tilt's platform resources)
# Argo CD reads this repo from GitHub, so the revision (ARGO_REVISION, default main) must be pushed.
# kind runs the profiles in PROFILE (default all); AKS always runs all of them.
source "$(dirname "$0")/lib.sh"

REPO_URL=https://github.com/shiftify-rso/infra.git
REVISION=${ARGO_REVISION:-main}
PROFILE=${PROFILE:-all}
ARGOCD_NS=argocd

target() { # sets KCTX for the cluster and checks it is the right one
  case $1 in
    kind)
      cluster_exists || die "no kind cluster: run 'make cluster' first"
      KCTX=$CONTEXT ;;
    aks)
      load_env; check_azure; check_aks_context
      KCTX=$AKS_CONTEXT; PROFILE=all ;;
    *) die "usage: $0 install|wait|ui kind|aks" ;;
  esac
}

k() { kubectl --context "$KCTX" "$@"; }

check_public_url() { # clusters/aks/apps.yaml must name the static IP's hostname
  local want have
  want=$(sed -n 's|^publicUrl: *https://||p' "$INFRA_DIR/clusters/aks/apps.yaml")
  have=$(az network public-ip show -g "$AKS_RESOURCE_GROUP" -n shiftify-edge --query dnsSettings.fqdn -o tsv) \
    || die "no public IP shiftify-edge in $AKS_RESOURCE_GROUP: run 'make aks-up'"
  [ "$want" = "$have" ] || die "clusters/aks/apps.yaml has publicUrl https://$want, but the public IP's hostname is $have: change publicUrl and push"
}

check_revision() { # Argo CD can only use what is on GitHub
  git -C "$INFRA_DIR" ls-remote --exit-code "$REPO_URL" "$REVISION" "refs/heads/$REVISION" >/dev/null 2>&1 \
    || [[ $REVISION =~ ^[0-9a-f]{40}$ ]] \
    || die "revision '$REVISION' is not on GitHub: push it, or set ARGO_REVISION to a pushed branch"
  local branch
  branch=$(git -C "$INFRA_DIR" rev-parse --abbrev-ref HEAD)
  if [ "$branch" = "$REVISION" ] && [ -n "$(git -C "$INFRA_DIR" log --oneline "origin/$REVISION..HEAD" 2>/dev/null)" ]; then
    warn "branch $REVISION has commits that are not pushed; Argo CD won't see them"
  fi
  if [ "$branch" != "$REVISION" ]; then
    info "Argo CD follows '$REVISION' on GitHub, not your checkout ($branch); set ARGO_REVISION=$branch to test it"
  fi
}

install() {
  require kubectl "$MIN_KUBECTL" kubectl version --client
  require helm "$MIN_HELM" helm version --short
  [ "$1" = aks ] && check_public_url
  check_revision
  info "Argo CD (chart $ARGOCD_CHART_VERSION) on $KCTX"
  helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
    --version "$ARGOCD_CHART_VERSION" --kube-context "$KCTX" -n "$ARGOCD_NS" --create-namespace \
    -f "$INFRA_DIR/platform/argocd/values.yaml" --wait --timeout 10m >/dev/null
  info "root app: revision $REVISION, profile '$PROFILE'"
  k apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: root
  namespace: $ARGOCD_NS
  labels: {app.kubernetes.io/part-of: shiftify}
spec:
  project: default
  destination: {server: https://kubernetes.default.svc, namespace: $ARGOCD_NS}
  source:
    repoURL: $REPO_URL
    targetRevision: $REVISION
    path: charts/apps
    helm:
      valueFiles: [../../clusters/$1/apps.yaml]
      parameters:
        - {name: repoURL, value: $REPO_URL}
        - {name: revision, value: $REVISION}
        - {name: profile, value: "$PROFILE"}
  syncPolicy:
    automated: {prune: true, selfHeal: true}
    retry:
      limit: 20
      backoff: {duration: 10s, factor: 2, maxDuration: 3m}
EOF
  # Pick up a changed revision or profile now instead of at the next poll.
  k -n "$ARGOCD_NS" annotate application root argocd.argoproj.io/refresh=normal --overwrite >/dev/null
}

wait_apps() { # until every app (root included) is Synced and Healthy
  local deadline=$((SECONDS + ${ARGO_WAIT_TIMEOUT:-2400})) last="" now
  while :; do
    now=$(k -n "$ARGOCD_NS" get applications -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}' 2>/dev/null | sort)
    local pending
    pending=$(grep -v '=Synced/Healthy$' <<<"$now" || true)
    if [ -n "$now" ] && [ -z "$pending" ] && grep -q '^root=' <<<"$now"; then
      info "all $(wc -l <<<"$now") apps synced and healthy"; return
    fi
    if [ $SECONDS -ge $deadline ]; then
      printf '%s\n' "$pending" >&2; die "timed out waiting for Argo CD; see 'make argocd-ui'"
    fi
    if [ "$pending" != "$last" ]; then
      info "waiting for: $(tr '\n' ' ' <<<"$pending")"; last=$pending
    fi
    sleep 10
  done
}

wait_app() { # wait_app <app>...: the app may not exist yet (later sync wave)
  local app deadline=$((SECONDS + 2400))
  for app in "$@"; do
    until [ "$(k -n "$ARGOCD_NS" get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)" = Synced/Healthy ]; do
      [ $SECONDS -lt $deadline ] || die "app $app is not synced and healthy: $(k -n "$ARGOCD_NS" get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>&1)"
      sleep 5
    done
    info "app $app is synced and healthy"
  done
}

ui() {
  echo "Argo CD UI: http://localhost:8081  (user admin; password:"
  echo "  kubectl --context $KCTX -n $ARGOCD_NS get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
  k -n "$ARGOCD_NS" port-forward svc/argocd-server 8081:80
}

cmd=${1:-}; target "${2:-}"
case $cmd in
  install) install "$2" ;;
  wait) wait_apps ;;
  wait-app) shift 2; wait_app "$@" ;;
  ui) ui ;;
  *) die "usage: $0 install|wait|wait-app|ui kind|aks" ;;
esac
