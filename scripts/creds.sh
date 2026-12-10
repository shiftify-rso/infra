#!/usr/bin/env bash
# Print local URLs and the generated dev credentials. They live only in the cluster.
source "$(dirname "$0")/lib.sh"

show() { # show <label> <namespace> <secret> <user-key|literal:user> <password-key>
  local user pass
  if [[ $4 == literal:* ]]; then user=${4#literal:}; else user=$(secret_value "$2" "$3" "$4" 2>/dev/null || true); fi
  pass=$(secret_value "$2" "$3" "$5" 2>/dev/null) || { printf '  %-34s (not deployed)\n' "$1"; return; }
  printf '  %-34s %s / %s\n' "$1" "$user" "$pass"
}

cat <<EOF
URLs
  Keycloak admin console   http://localhost/auth/admin/   (realm: master)
  Realm shiftify-dev       http://localhost/auth/realms/shiftify-dev/account/
  Mailpit                  http://localhost/mail/
  Echo (JWT required)      http://localhost/echo
  Tilt UI                  http://localhost:10350

Credentials
EOF
show "Keycloak bootstrap admin (master)" platform keycloak-initial-admin username password
show "shiftify-dev admin (role admin)" platform realm-shiftify-dev-users literal:admin admin-password
show "shiftify-dev test (role employee)" platform realm-shiftify-dev-users literal:test test-password
show "Postgres smoke-db (app user)" shiftify-dev smoke-db-app username password

cat <<EOF

Token for the test user:
  curl -s localhost/auth/realms/shiftify-dev/protocol/openid-connect/token \\
    -d grant_type=password -d client_id=dev-cli -d username=test --data-urlencode password=<test password>
EOF
