# Shared helpers for the local-cluster scripts. Source it; do not run it.
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../versions.env
source "$INFRA_DIR/versions.env"

CLUSTER_NAME=shiftify
CONTEXT="kind-$CLUSTER_NAME"
REGISTRY_NAME=kind-registry
REGISTRY_PORT=5001

kc() { kubectl --context "$CONTEXT" "$@"; }

# Prod AKS (scripts/aks.sh). Its scripts run kubectl only through aks_kc, after check_aks_context.
AKS_CONTEXT=aks-shiftify
AKS_RESOURCE_GROUP=${AKS_RESOURCE_GROUP:-shiftify-prod}
AKS_CLUSTER=${AKS_CLUSTER:-shiftify}
aks_kc() { kubectl --context "$AKS_CONTEXT" "$@"; }

check_aks_context() { # the context must exist and point at this subscription's cluster, not an old or a teammate's one
  local cluster server fqdn
  cluster=$(kubectl config view -o jsonpath="{.contexts[?(@.name=='$AKS_CONTEXT')].context.cluster}")
  [ -n "$cluster" ] || die "kube context $AKS_CONTEXT is missing: run 'make aks-start'"
  server=$(kubectl config view -o jsonpath="{.clusters[?(@.name=='$cluster')].cluster.server}")
  fqdn=$(az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER" --query fqdn -o tsv 2>/dev/null) \
    || die "no cluster $AKS_CLUSTER in resource group $AKS_RESOURCE_GROUP of the active subscription"
  [ "$server" = "https://$fqdn:443" ] || die "kube context $AKS_CONTEXT points at $server, not at $fqdn: run 'make aks-start'"
}

# Azure (scripts/aks.sh and the other AKS scripts)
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

info() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# version_ge <have> <want>: true if have >= want (dotted numbers, leading "v" ignored)
version_ge() {
  [ "$(printf '%s\n%s\n' "${2#v}" "${1#v}" | sort -V | head -1)" = "${2#v}" ]
}

require() { # require <cmd> <min-version> <version-command...>
  local cmd=$1 min=$2; shift 2
  command -v "$cmd" >/dev/null || die "$cmd is not installed (see README → Prerequisites)"
  local have
  have=$("$@" 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  version_ge "$have" "$min" || die "$cmd $have is too old, need >= $min"
}

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

secret_value() { # secret_value <namespace> <secret> <key>
  kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d
}
