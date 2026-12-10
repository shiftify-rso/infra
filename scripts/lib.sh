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
