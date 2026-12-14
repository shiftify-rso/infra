#!/usr/bin/env bash
# The prod AKS cluster: OpenTofu in tofu/prod, settings and state backend from .env.azure (make azure-setup).
#   scripts/aks.sh plan    plan only; saves it to .cache/aks.tfplan and prints it
#   scripts/aks.sh apply   apply the saved plan (asks first)
#   scripts/aks.sh up      plan, ask, apply, then fetch the kube context
#   scripts/aks.sh stop    stop the cluster (VMs deallocated; disks, IP and state stay)
#   scripts/aks.sh start   start a stopped cluster
#   scripts/aks.sh down    destroy everything in tofu/prod (asks; ALL DATA IS LOST)
#   scripts/aks.sh status  power state, nodes, hostname
source "$(dirname "$0")/lib.sh"

TOFU_DIR="$INFRA_DIR/tofu/prod"
PLAN_FILE="$INFRA_DIR/.cache/aks.tfplan"
ENV_FILE="$INFRA_DIR/.env.azure"

confirm() { # confirm <question>: continue only on y/yes
  local answer=""
  read -r -p "$1 [y/N] " answer || true
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || die "stopped; nothing was changed"
}

load_env() {
  [ -f "$ENV_FILE" ] || die "$ENV_FILE is missing: run 'make azure-setup' first"
  local key
  for key in ARM_SUBSCRIPTION_ID AZURE_REGION AKS_NODE_SIZE AKS_NODE_COUNT \
             TFSTATE_RESOURCE_GROUP TFSTATE_STORAGE_ACCOUNT TFSTATE_CONTAINER; do
    local value
    value=$(grep -E "^$key=" "$ENV_FILE" | tail -1 | cut -d= -f2-)
    [ -n "$value" ] || die "$key is missing in $ENV_FILE: run 'make azure-setup' again"
    export "$key=$value"
  done
  export TF_VAR_region=$AZURE_REGION TF_VAR_node_size=$AKS_NODE_SIZE TF_VAR_node_count=$AKS_NODE_COUNT
  export TF_IN_AUTOMATION=1
}

check_azure() { # logged in, and to the subscription .env.azure was written for
  require az "$MIN_AZ" az version --query '"azure-cli"' -o tsv
  az account get-access-token --query expiresOn -o tsv >/dev/null 2>&1 \
    || die "not logged in to Azure (or the login expired): run 'az login --use-device-code'"
  [ "$(az account show --query id -o tsv)" = "$ARM_SUBSCRIPTION_ID" ] \
    || die "the active Azure subscription is not the one in .env.azure: run 'az account set --subscription $ARM_SUBSCRIPTION_ID', or 'make azure-setup' for a new account"
}

tf() { tofu -chdir="$TOFU_DIR" "$@"; }

init() {
  require tofu "$MIN_TOFU" tofu version
  mkdir -p "$INFRA_DIR/.cache"
  tf init -input=false -upgrade=false \
    -backend-config="resource_group_name=$TFSTATE_RESOURCE_GROUP" \
    -backend-config="storage_account_name=$TFSTATE_STORAGE_ACCOUNT" \
    -backend-config="container_name=$TFSTATE_CONTAINER" \
    -backend-config="key=prod.tfstate" >/dev/null
}

output() { tf output -raw "$1" 2>/dev/null; }

cluster_state() { # prints Running, Stopped, or nothing when there is no cluster
  az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER" --query powerState.code -o tsv 2>/dev/null || true
}

fetch_context() { # adds kube context $AKS_CONTEXT, keeps the current context, checks it points at this cluster
  require kubectl "$MIN_KUBECTL" kubectl version --client
  # Merged with kubectl, because az fails on a kubeconfig without clusters (as kind leaves it after make down).
  local config=${KUBECONFIG:-$HOME/.kube/config}; config=${config%%:*}
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  az aks get-credentials -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER" --context "$AKS_CONTEXT" --file "$tmp/aks" >/dev/null
  mkdir -p "$(dirname "$config")"; touch "$config"
  local current; current=$(kubectl --kubeconfig "$config" config current-context 2>/dev/null || true)
  # Drop the old entries with the same names (after rotate-certs, aks-down + aks-up or an account switch),
  # and list the new file first: on a name clash kubectl keeps the first file's entry.
  local name old_cluster old_user
  old_cluster=$(kubectl --kubeconfig "$config" config view -o jsonpath="{.contexts[?(@.name=='$AKS_CONTEXT')].context.cluster}" 2>/dev/null || true)
  old_user=$(kubectl --kubeconfig "$config" config view -o jsonpath="{.contexts[?(@.name=='$AKS_CONTEXT')].context.user}" 2>/dev/null || true)
  kubectl --kubeconfig "$config" config delete-context "$AKS_CONTEXT" >/dev/null 2>&1 || true
  for name in $old_cluster $(kubectl --kubeconfig "$tmp/aks" config view -o jsonpath='{.clusters[*].name}'); do
    kubectl --kubeconfig "$config" config delete-cluster "$name" >/dev/null 2>&1 || true
  done
  for name in $old_user $(kubectl --kubeconfig "$tmp/aks" config view -o jsonpath='{.users[*].name}'); do
    kubectl --kubeconfig "$config" config delete-user "$name" >/dev/null 2>&1 || true
  done
  (umask 077; KUBECONFIG="$tmp/aks:$config" kubectl config view --flatten > "$tmp/merged")
  # Never make prod the default: plain kubectl and Tilt keep targeting whatever they did before (or nothing).
  if [ -n "$current" ]; then
    kubectl --kubeconfig "$tmp/merged" config use-context "$current" >/dev/null
  else
    kubectl --kubeconfig "$tmp/merged" config unset current-context >/dev/null
  fi
  mv "$tmp/merged" "$config"; chmod 600 "$config"; rm -rf "$tmp"
  check_aks_context
}

wait_nodes() {
  info "waiting for $AKS_NODE_COUNT nodes to be Ready"
  local i
  for i in $(seq 60); do
    [ "$(aks_kc get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l)" -ge "$AKS_NODE_COUNT" ] && { aks_kc get nodes -o wide; return; }
    sleep 10
  done
  die "nodes are not Ready after 10 minutes: aks_kc get nodes"
}

plan() {
  info "planning (state: $TFSTATE_STORAGE_ACCOUNT/$TFSTATE_CONTAINER/prod.tfstate)"
  tf plan -input=false -out="$PLAN_FILE" "$@"
}

apply() {
  [ -f "$PLAN_FILE" ] || die "no saved plan: run 'make aks-plan' first"
  tf show -no-color "$PLAN_FILE" | grep -E '^Plan:|No changes|will be (created|destroyed|updated|replaced)' || true
  confirm "Apply this plan to Azure subscription $ARM_SUBSCRIPTION_ID?"
  tf apply -input=false "$PLAN_FILE"
  rm -f "$PLAN_FILE"
}

cmd=${1:-}
load_env
case "$cmd" in
  plan)
    check_azure; init; plan ;;
  apply)
    check_azure; init; apply
    AKS_RESOURCE_GROUP=$(output resource_group) AKS_CLUSTER=$(output cluster_name)
    if [ -n "$AKS_CLUSTER" ] && [ "$(cluster_state)" = Running ]; then fetch_context; wait_nodes; fi ;;
  up)
    check_azure; init; plan; apply
    AKS_RESOURCE_GROUP=$(output resource_group) AKS_CLUSTER=$(output cluster_name)
    fetch_context; wait_nodes
    info "cluster ready: kube context $AKS_CONTEXT, hostname $(output hostname)"
    info "stop it when you are done: make aks-stop" ;;
  stop)
    check_azure; init
    AKS_RESOURCE_GROUP=$(output resource_group) AKS_CLUSTER=$(output cluster_name)
    [ -n "$AKS_CLUSTER" ] || die "no cluster in the state"
    case "$(cluster_state)" in
      Stopped) info "already stopped" ;;
      *) info "stopping $AKS_CLUSTER (takes a few minutes)"
         az aks stop -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER" -o none
         info "stopped: $(cluster_state). The public IPs, load balancer and state remain (under €1 a day)" ;;
    esac ;;
  start)
    check_azure; init
    AKS_RESOURCE_GROUP=$(output resource_group) AKS_CLUSTER=$(output cluster_name)
    [ -n "$AKS_CLUSTER" ] || die "no cluster in the state: make aks-up"
    if [ "$(cluster_state)" != Running ]; then
      info "starting $AKS_CLUSTER (takes a few minutes)"
      az aks start -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER" -o none
    fi
    fetch_context; wait_nodes
    info "running. Stop it when you are done: make aks-stop" ;;
  down)
    check_azure; init
    cat <<TXT

  make aks-down DESTROYS the prod cluster and everything in it. ALL DATA IS LOST:
  databases, Kafka topics, Keycloak users and realms, and the Sealed Secrets key
  (back it up first: README → AKS → Sealed Secrets). The hostname may go to someone else.
  The state storage (resource group $TFSTATE_RESOURCE_GROUP) is kept.

TXT
    tf plan -destroy -input=false -out="$PLAN_FILE"
    read -r -p "Type the cluster name 'shiftify' to destroy it: " answer || true
    [ "${answer:-}" = shiftify ] || die "stopped; nothing was destroyed"
    tf apply -input=false "$PLAN_FILE"
    rm -f "$PLAN_FILE"
    kubectl config delete-context "$AKS_CONTEXT" >/dev/null 2>&1 || true
    info "destroyed" ;;
  status)
    check_azure; init
    AKS_RESOURCE_GROUP=$(output resource_group) AKS_CLUSTER=$(output cluster_name)
    [ -n "$AKS_CLUSTER" ] || { info "no cluster"; exit 0; }
    echo "cluster:  $AKS_CLUSTER ($(cluster_state)), Kubernetes $(output kubernetes_version)"
    echo "hostname: $(output hostname) ($(output public_ip))"
    if [ "$(cluster_state)" = Running ]; then check_aks_context && aks_kc get nodes -o wide; fi ;;
  *)
    die "usage: $0 plan|apply|up|stop|start|down|status" ;;
esac
