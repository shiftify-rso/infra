#!/usr/bin/env bash
# Generate the dev credentials that no operator generates for us. Existing secrets are kept,
# so values stay stable for the life of the cluster. Nothing is written to disk or Git.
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

ensure_basic_auth() { # ensure_basic_auth <namespace> <name> <username>  (format CNPG managed roles require)
  local ns=$1 name=$2 user=$3
  if kc -n "$ns" get secret "$name" >/dev/null 2>&1; then
    info "secret $ns/$name exists"
    return
  fi
  kc -n "$ns" create secret generic "$name" --type=kubernetes.io/basic-auth \
    "--from-literal=username=$user" "--from-literal=password=$(gen)" >/dev/null
  kc -n "$ns" label secret "$name" app.kubernetes.io/part-of=shiftify shiftify.io/generated=dev cnpg.io/reload=true >/dev/null
  info "secret $ns/$name created"
}

# Passwords for the users of the shiftify-dev realm (envs/dev/realm).
ensure_secret platform realm-shiftify-dev-users admin-password test-password
# Debezium's database user for the smoke DB (envs/dev/smoke-db).
ensure_basic_auth shiftify-dev smoke-db-debezium debezium
