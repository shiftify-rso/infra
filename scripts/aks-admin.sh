#!/usr/bin/env bash
# First admin of an organization in the prod realm (README → AKS → First admin). Prod has no fixed users:
# auth creates everyone else when an admin adds employees.
#   scripts/aks-admin.sh admin <kind|aks>   new organization (new org_id) and its admin; you type email, name
#                                           and a temporary password (hidden), changed at the first login
#   scripts/aks-admin.sh smoke <kind|aks>   the smoke test's own organization and admin; its password is
#                                           generated into Secret platform/realm-<realm>-smoke, never printed
# Talks to Keycloak's admin API through a port-forward (the admin API is not public).
source "$(dirname "$0")/lib.sh"

case ${2:-} in
  kind) cluster_exists || die "no kind cluster"; KCTX=$CONTEXT; REALM=shiftify-dev ;;
  aks) load_env; check_azure; check_aks_context; KCTX=$AKS_CONTEXT; REALM=shiftify-prod ;;
  *) die "usage: $0 admin|smoke kind|aks" ;;
esac
k() { kubectl --context "$KCTX" "$@"; }

TMP=$(mktemp -d); chmod 700 "$TMP"
PF_PID=
cleanup() { [ -z "$PF_PID" ] || kill "$PF_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

uuid() { cat /proc/sys/kernel/random/uuid; }
json_str() { # a JSON string literal; refuses control characters
  local s=$1
  [[ $s != *[[:cntrl:]]* ]] || die "control characters are not allowed"
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  printf '"%s"' "$s"
}

connect() { # port-forward to Keycloak and get a master-realm admin token into $TMP/auth
  k -n platform get secret keycloak-initial-admin >/dev/null || die "Keycloak is not deployed on $KCTX"
  local port=18080
  k -n platform port-forward svc/keycloak-service "$port:8080" >"$TMP/pf.log" 2>&1 &
  PF_PID=$!
  KC=http://localhost:$port/auth
  local i
  for i in $(seq 30); do curl -fsS -o /dev/null "$KC/realms/master" 2>/dev/null && break; sleep 1; done
  curl -fsS -o /dev/null "$KC/realms/master" || die "port-forward to Keycloak failed: $(cat "$TMP/pf.log")"
  # The bootstrap admin's credentials go from the Secret to curl through files, never through arguments.
  {
    printf 'grant_type=password&client_id=admin-cli&username='
    k -n platform get secret keycloak-initial-admin -o jsonpath='{.data.username}' | base64 -d | jq_urlencode
    printf '&password='
    k -n platform get secret keycloak-initial-admin -o jsonpath='{.data.password}' | base64 -d | jq_urlencode
  } > "$TMP/login"
  local token
  token=$(curl -fsS --data-binary @"$TMP/login" -H 'Content-Type: application/x-www-form-urlencoded' \
    "$KC/realms/master/protocol/openid-connect/token" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
  rm -f "$TMP/login"
  [ -n "$token" ] || die "could not log in to Keycloak's master realm"
  printf 'Authorization: Bearer %s' "$token" > "$TMP/auth"
}
jq_urlencode() { # stdin → application/x-www-form-urlencoded
  local s c i out=""
  s=$(cat)
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in [a-zA-Z0-9.~_-]) out+=$c ;; *) out+=$(printf '%%%02X' "'$c") ;; esac
  done
  printf %s "$out"
}

api() { # api <method> <path> [body file] → prints the HTTP status; the response goes to $TMP/out
  local args=(-sS -o "$TMP/out" -w '%{http_code}' -X "$1" -H @"$TMP/auth" "$KC/admin/realms/$REALM$2")
  [ -z "${3:-}" ] || args+=(-H 'Content-Type: application/json' --data-binary @"$3")
  curl "${args[@]}"
}

user_id() { # user_id <username> → id or nothing
  local code
  code=$(api GET "/users?exact=true&username=$1")
  [ "$code" = 200 ] || die "looking up user $1 failed: HTTP $code"
  sed -n 's/^\[{"id":"\([^"]*\)".*/\1/p' "$TMP/out"
}

create_user() { # create_user <username> <email> <first name> <org id> <password> <temporary true|false>
  [ -z "$(user_id "$1")" ] || die "user $1 already exists in $REALM"
  (umask 077; printf '{"username":%s,"email":%s,"firstName":%s,"enabled":true,"emailVerified":true,"attributes":{"org_id":["%s"],"role":["admin"]},"credentials":[{"type":"password","value":%s,"temporary":%s}]}' \
    "$(json_str "$1")" "$(json_str "$2")" "$(json_str "$3")" "$4" "$(json_str "$5")" "$6" > "$TMP/user.json")
  local code id
  code=$(api POST /users "$TMP/user.json"); rm -f "$TMP/user.json"
  [ "$code" = 201 ] || die "creating user $1 failed: HTTP $code $(head -c 300 "$TMP/out")"
  id=$(user_id "$1")
  code=$(api GET /roles/admin)
  [ "$code" = 200 ] || die "realm role admin is missing: HTTP $code"
  { printf '['; cat "$TMP/out"; printf ']'; } > "$TMP/role.json"
  code=$(api POST "/users/$id/role-mappings/realm" "$TMP/role.json")
  [ "$code" = 204 ] || die "giving $1 the admin role failed: HTTP $code"
}

admin() {
  local email name pw pw2 org
  read -r -p "Admin's email (also the username): " email
  [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "not an email address"
  read -r -p "Admin's name: " name
  [ -n "$name" ] || die "name is required"
  read -r -s -p "Temporary password (hidden; at least 12 characters): " pw; echo
  [ ${#pw} -ge 12 ] || die "too short"
  read -r -s -p "Again: " pw2; echo
  [ "$pw" = "$pw2" ] || die "the passwords differ"
  org=$(uuid)
  connect
  create_user "$email" "$email" "$name" "$org" "$pw" true
  info "created admin $email in $REALM, organization $org"
  info "the password is temporary: Keycloak asks for a new one at the first login"
}

smoke() { # idempotent: keeps an existing Secret and user
  local secret=realm-$REALM-smoke
  if ! k -n platform get secret "$secret" >/dev/null 2>&1; then
    # Values go through files, so the password never appears in a command line.
    (umask 077; set +o pipefail; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 > "$TMP/password")
    k -n platform create secret generic "$secret" --from-literal=username=smoke-admin \
      --from-file=password="$TMP/password" --from-literal=org-id="$(uuid)" >/dev/null
    rm -f "$TMP/password"
    k -n platform label secret "$secret" app.kubernetes.io/part-of=shiftify shiftify.io/generated=aks-admin >/dev/null
    info "secret platform/$secret created"
  fi
  connect
  if [ -n "$(user_id smoke-admin)" ]; then info "user smoke-admin exists"; return; fi
  local org pw
  org=$(k -n platform get secret "$secret" -o jsonpath='{.data.org-id}' | base64 -d)
  pw=$(k -n platform get secret "$secret" -o jsonpath='{.data.password}' | base64 -d)
  create_user smoke-admin smoke-admin@shiftify.test "Smoke Admin" "$org" "$pw" false
  info "created smoke-admin in $REALM, organization $org (password only in Secret platform/$secret)"
}

case ${1:-} in
  admin) admin ;;
  smoke) smoke ;;
  *) die "usage: $0 admin|smoke kind|aks" ;;
esac
