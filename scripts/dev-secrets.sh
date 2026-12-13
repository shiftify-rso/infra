#!/usr/bin/env bash
# Generate the dev credentials that nothing in the cluster generates for us (database passwords come from
# the Jobs in charts/service-db and platform/platform-db). Existing secrets are kept, so values stay stable for the life of the cluster. Nothing is written to disk or Git.
source "$(dirname "$0")/lib.sh"

# 24 random alphanumerics. pipefail off here: head closing the pipe early is expected (SIGPIPE in tr).
gen() { (set +o pipefail; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24); }

ensure_secret() { # ensure_secret <namespace> <name> <key>...
  local ns=$1 name=$2; shift 2
  if kc -n "$ns" get secret "$name" >/dev/null 2>&1; then
    info "secret $ns/$name exists"
    return
  fi
  local args=()
  for key in "$@"; do args+=("--from-literal=$key=$(gen)"); done
  kc -n "$ns" create secret generic "$name" "${args[@]}" >/dev/null
  kc -n "$ns" label secret "$name" app.kubernetes.io/part-of=shiftify shiftify.io/generated=dev >/dev/null
  info "secret $ns/$name created"
}

copy_secret() { # copy_secret <from ns> <from name> <from key> <to ns> <to name> <to key>
  if kc -n "$4" get secret "$5" >/dev/null 2>&1; then
    info "secret $4/$5 exists"
    return
  fi
  local value
  value=$(kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d)
  kc -n "$4" create secret generic "$5" --from-literal="$6=$value" >/dev/null
  kc -n "$4" label secret "$5" app.kubernetes.io/part-of=shiftify shiftify.io/generated=dev >/dev/null
  info "secret $4/$5 created"
}

# Passwords for the users of the shiftify-dev realm (envs/dev/realm).
ensure_secret platform realm-shiftify-dev-users admin-password test-password
# Client secrets of the realm; auth reads its copy in shiftify-dev.
ensure_secret platform realm-shiftify-dev-clients auth-provisioner-secret
copy_secret platform realm-shiftify-dev-clients auth-provisioner-secret shiftify-dev auth-provisioner client-secret
