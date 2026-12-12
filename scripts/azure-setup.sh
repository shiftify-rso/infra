#!/usr/bin/env bash
# Prepare an Azure for Students account for Shiftify. First prints what you have to do by hand and waits,
# then checks the account and sets it up. Safe to re-run. Does NOT create the cluster.
#   scripts/azure-setup.sh           instructions, then setup (asks before changing anything)
#   scripts/azure-setup.sh --check   only report whether the account is ready; changes nothing
# Env: REGION (force a region), BUDGET (alert amount in your billing currency, default 100)
source "$(dirname "$0")/lib.sh"

case "${1:-}" in
  "") CHECK=0 ;;
  --check) CHECK=1 ;;
  *) die "usage: $0 [--check]" ;;
esac

PROVIDERS="Microsoft.Compute Microsoft.ContainerService Microsoft.Network Microsoft.Storage Microsoft.Web"
# Preference order. Nodes need 16 GB and at least 8 data disks each (SPEC decision 11, plus monitoring).
REGIONS="polandcentral austriaeast spaincentral germanywestcentral italynorth"
NODE_SIZES="Standard_E2as_v7 Standard_E2s_v7 Standard_E2s_v6"
NODE_COUNT=2
NODE_VCPUS=2
STATE_GROUP=shiftify-tfstate
STATE_CONTAINER=tfstate
BUDGET=${BUDGET:-100}
ENV_FILE="$INFRA_DIR/.env.azure"   # gitignored; no secrets in it

[[ "$BUDGET" =~ ^[1-9][0-9]*$ ]] || die "BUDGET must be a whole number, got '$BUDGET'"

confirm() { # confirm <question>: continue only on y/yes
  local answer=""
  read -r -p "$1 [y/N] " answer || true
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || die "stopped; nothing further was changed"
}
arm() { # arm <path under the subscription> <JMESPath>: read-only request, tab-separated output
  az rest --method get --url "https://management.azure.com/subscriptions/$SUB_ID/$1" --query "$2" -o tsv
}
provider_state() { az provider show -n "$1" --query registrationState -o tsv; }

# --- 1. what only a person can do ---------------------------------------------------
if [ "$CHECK" = 0 ]; then
  cat <<TXT

Shiftify: Azure account setup
=============================
Do these first, in another terminal:

 1. Activate Azure for Students with your university account (no credit card needed):
      https://azure.microsoft.com/free/students
    Check your remaining credit in the Azure portal, under "Education".

 2. Install the Azure CLI and OpenTofu:
      Fedora   sudo dnf install azure-cli opentofu
      macOS    brew install azure-cli opentofu
      other    https://learn.microsoft.com/cli/azure/install-azure-cli
               https://opentofu.org/docs/intro/install

 3. Log in, and pick the student subscription if you have several:
      az login --use-device-code
      az account set --subscription "Azure for Students"

 4. Make sure you can open the team's shared vault. It will hold the Sealed Secrets key.

 5. Taking over from a teammate? Their cluster must be destroyed first, so it stops using their credit.

TXT
  read -r -p "Press Enter when all of this is done (Ctrl-C to stop) " || die "no terminal input; use --check for a report"
  echo
fi

# --- 2. check the account -----------------------------------------------------------
require az "$MIN_AZ" az version --query '"azure-cli"' -o tsv
require tofu "$MIN_TOFU" tofu version

az account get-access-token --query expiresOn -o tsv >/dev/null 2>&1 \
  || die "not logged in to Azure (or the login expired): run 'az login --use-device-code'"
SUB_ID=$(az account show --query id -o tsv)
SUB_NAME=$(az account show --query name -o tsv)
SUB_STATE=$(az account show --query state -o tsv)
USER_NAME=$(az account show --query user.name -o tsv)
info "account $USER_NAME, subscription '$SUB_NAME' ($SUB_STATE)"
[ "$SUB_STATE" = Enabled ] || die "the subscription is $SUB_STATE; a student subscription is disabled when its credit runs out"

# The spending limit is the only thing that really stops costs: when the credit is gone, Azure shuts the
# subscription down instead of charging anyone. Budgets only send emails.
SPENDING_LIMIT=$(az rest --method get --url "https://management.azure.com/subscriptions/$SUB_ID?api-version=2022-12-01" \
  --query subscriptionPolicies.spendingLimit -o tsv)
[ "$SPENDING_LIMIT" = On ] || die "the spending limit of this subscription is '$SPENDING_LIMIT', so it could charge real money. Use an Azure for Students subscription"
info "spending limit is on: Azure stops everything when the credit runs out and never charges you"

arm "providers/Microsoft.Authorization/permissions?api-version=2022-04-01" "value[].actions[]" | grep -qxF '*' \
  || die "you need Owner or Contributor rights on this subscription"

# Student subscriptions may only deploy to the regions in an Azure policy.
allowed=$(az policy assignment list --query "[].parameters.listOfAllowedLocations.value[]" -o tsv)
if [ -n "${REGION:-}" ]; then
  [ -z "$allowed" ] || grep -qxF "$REGION" <<<"$allowed" || die "region $REGION is not allowed here; allowed: $(echo $allowed)"
  regions=$REGION
else
  regions=""
  for r in $REGIONS; do
    if [ -z "$allowed" ] || grep -qxF "$r" <<<"$allowed"; then regions="$regions $r"; fi
  done
  [ -n "$regions" ] || regions=$allowed   # none of our preferred regions: try whatever is allowed
fi
info "regions to try:" $regions

missing=""
for p in $PROVIDERS; do
  [ "$(provider_state "$p")" = Registered ] || missing="$missing $p"
done
if [ -n "$missing" ]; then info "Azure services to register:$missing"; else info "Azure services: all registered"; fi

# State storage names are global across Azure, so derive a stable one from the subscription.
STATE_ACCOUNT="shiftifytf$(printf %s "$SUB_ID" | git hash-object --stdin | cut -c1-12)"

saved() { sed -n "s/^$1=//p" "$ENV_FILE"; }
# Keep an earlier choice for this account: a running cluster uses the quota itself, and must not change region.
KEEP=0
if [ -z "${REGION:-}" ] && grep -qxF "ARM_SUBSCRIPTION_ID=$SUB_ID" "$ENV_FILE" 2>/dev/null; then KEEP=1; fi

pick_nodes() { # sets REGION + NODE_SIZE to the first pair that is offered and within quota
  if [ "$KEEP" = 1 ]; then
    REGION=$(saved AZURE_REGION); NODE_SIZE=$(saved AKS_NODE_SIZE); NODE_COUNT=$(saved AKS_NODE_COUNT)
    info "keeping the choice saved in $ENV_FILE (delete the file to choose again)"
    return 0
  fi
  local r size skus usage family blocked total_free family_free need=$((NODE_COUNT * NODE_VCPUS))
  for r in $regions; do
    usage=$(arm "providers/Microsoft.Compute/locations/$r/usages?api-version=2024-07-01" "value[].[name.value, limit, currentValue]")
    total_free=$(awk -F'\t' '$1 == "cores" {print $2 - $3}' <<<"$usage")
    if [ -z "$total_free" ]; then warn "$r: Azure returned no vCPU quota"; continue; fi
    info "$r: $total_free vCPUs free in total"
    [ "$total_free" -ge "$need" ] || continue
    skus=$(arm "providers/Microsoft.Compute/skus?api-version=2021-07-01&%24filter=location%20eq%20%27$r%27" \
      "value[?resourceType=='virtualMachines' && contains('$NODE_SIZES', name)].[name, family, length(restrictions[?type=='Location'])]")
    for size in $NODE_SIZES; do
      family=$(awk -F'\t' -v s="$size" '$1 == s {print $2}' <<<"$skus")
      blocked=$(awk -F'\t' -v s="$size" '$1 == s {print $3}' <<<"$skus")
      if [ -z "$family" ] || [ "$blocked" != 0 ]; then continue; fi
      family_free=$(awk -F'\t' -v f="$family" 'tolower($1) == tolower(f) {print $2 - $3}' <<<"$usage")
      if [ "${family_free:-0}" -ge "$need" ]; then REGION=$r; NODE_SIZE=$size; return 0; fi
      info "$r: $size is offered, but only ${family_free:-0} of $need vCPUs are free for its family"
    done
  done
  return 1
}

if [ "$CHECK" = 1 ]; then
  if [ -n "$missing" ]; then
    warn "vCPU quota can't be read until Microsoft.Compute is registered"
    die "not ready: run 'make azure-setup'"
  fi
  pick_nodes || die "not ready: no region has quota for $NODE_COUNT nodes"
  info "nodes: $NODE_COUNT x $NODE_SIZE in $REGION"
  [ -n "$(az storage account list --query "[?name=='$STATE_ACCOUNT'].name" -o tsv)" ] || die "not ready: state storage is missing; run 'make azure-setup'"
  grep -qxF "ARM_SUBSCRIPTION_ID=$SUB_ID" "$ENV_FILE" 2>/dev/null || die "not ready: $ENV_FILE is missing or for another account; run 'make azure-setup'"
  info "ready"
  exit 0
fi

# --- 3. set it up --------------------------------------------------------------------
if [ -f "$ENV_FILE" ] && ! grep -qxF "ARM_SUBSCRIPTION_ID=$SUB_ID" "$ENV_FILE"; then
  warn "$ENV_FILE points to a different subscription. A cluster still running there keeps using its credit."
  confirm "Switch this checkout to '$SUB_NAME' ($USER_NAME)?"
fi

cat <<TXT

This will change the subscription '$SUB_NAME' of $USER_NAME:
  - register the Azure services listed above (free)
  - create resource group $STATE_GROUP with storage account $STATE_ACCOUNT, for OpenTofu's state (cents per month)
  - create a budget of $BUDGET (your billing currency) that emails $USER_NAME at 50%, 80% and 90%.
    It only warns; the spending limit is what stops costs when the credit runs out
It does not create the cluster.

TXT
confirm "Continue?"

for p in $missing; do
  info "registering $p (can take a few minutes)"
  az provider register -n "$p" --wait >/dev/null
done

# Quota can take a moment to appear after Microsoft.Compute is registered.
for attempt in 1 2 3 4; do
  if pick_nodes; then break; fi
  [ "$attempt" -lt 4 ] || die "no allowed region has room for $NODE_COUNT x $NODE_VCPUS-vCPU nodes. Nothing was created. See Quotas in the Azure portal"
  [ -n "$missing" ] || die "no allowed region has room for $NODE_COUNT x $NODE_VCPUS-vCPU nodes. Nothing was created. See Quotas in the Azure portal"
  info "quota may not be visible yet, retrying in 30 s"
  sleep 30
done
info "nodes: $NODE_COUNT x $NODE_SIZE in $REGION"

if [ "$(az group exists -n "$STATE_GROUP")" = true ]; then
  info "resource group $STATE_GROUP exists"
else
  info "creating resource group $STATE_GROUP"
  az group create -n "$STATE_GROUP" -l "$REGION" --tags project=shiftify >/dev/null
fi
if [ -n "$(az storage account list -g "$STATE_GROUP" --query "[?name=='$STATE_ACCOUNT'].name" -o tsv)" ]; then
  info "storage account $STATE_ACCOUNT exists"
else
  info "creating storage account $STATE_ACCOUNT"
  az storage account create -n "$STATE_ACCOUNT" -g "$STATE_GROUP" -l "$REGION" --sku Standard_LRS --kind StorageV2 \
    --https-only true --min-tls-version TLS1_2 --allow-blob-public-access false --tags project=shiftify >/dev/null
fi
# Old versions of the state stay recoverable for two weeks.
az storage account blob-service-properties update -n "$STATE_ACCOUNT" -g "$STATE_GROUP" \
  --enable-versioning true --enable-delete-retention true --delete-retention-days 14 >/dev/null
if [ "$(az storage container-rm exists --storage-account "$STATE_ACCOUNT" -g "$STATE_GROUP" -n "$STATE_CONTAINER" --query exists -o tsv)" != true ]; then
  az storage container-rm create --storage-account "$STATE_ACCOUNT" -g "$STATE_GROUP" -n "$STATE_CONTAINER" >/dev/null
fi
info "state storage ready"

budget_ok=1
if [ -n "$(arm "providers/Microsoft.Consumption/budgets?api-version=2023-05-01" "value[?name=='shiftify'].name")" ]; then
  info "budget alert exists (change it in the portal: Cost Management)"
else
  body=$(mktemp)
  trap 'rm -f "$body"' EXIT
  alert() { printf '{"enabled":true,"operator":"GreaterThan","threshold":%s,"thresholdType":"Actual","contactEmails":["%s"]}' "$1" "$USER_NAME"; }
  cat >"$body" <<JSON
{"properties": {"category": "Cost", "amount": $BUDGET, "timeGrain": "Annually",
  "timePeriod": {"startDate": "$(date -u +%Y-%m-01)T00:00:00Z"},
  "notifications": {"half": $(alert 50), "most": $(alert 80), "nearly": $(alert 90)}}}
JSON
  if az rest --method put --body "@$body" -o none \
      --url "https://management.azure.com/subscriptions/$SUB_ID/providers/Microsoft.Consumption/budgets/shiftify?api-version=2023-05-01"; then
    info "budget alert created"
  else
    budget_ok=0
  fi
fi

cat >"$ENV_FILE" <<ENV
# Written by scripts/azure-setup.sh for the account you are logged in to. Gitignored; contains no secrets.
ARM_SUBSCRIPTION_ID=$SUB_ID
AZURE_REGION=$REGION
AKS_NODE_SIZE=$NODE_SIZE
AKS_NODE_COUNT=$NODE_COUNT
TFSTATE_RESOURCE_GROUP=$STATE_GROUP
TFSTATE_STORAGE_ACCOUNT=$STATE_ACCOUNT
TFSTATE_CONTAINER=$STATE_CONTAINER
ENV

echo
[ "$budget_ok" = 1 ] || warn "the budget alert could not be created; add one by hand: Azure portal → Cost Management → Budgets"
info "Azure is ready; settings are in $ENV_FILE. No cluster is running yet."
