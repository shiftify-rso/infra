set -eu
umask 077
sa=/var/run/secrets/kubernetes.io/serviceaccount
api=https://kubernetes.default.svc/api/v1/namespaces/$NAMESPACE/secrets
printf 'Authorization: Bearer %s' "$(cat $sa/token)" > /tmp/auth
# Prints only the HTTP status; response bodies (they contain the Secret) are dropped.
call() { curl -sS --retry 5 --retry-connrefused --cacert $sa/ca.crt -H @/tmp/auth -o /dev/null -w '%{http_code}' "$@"; }
ensure() { # ensure <secret name> <database user>
  code=$(call "$api/$1")
  case $code in
    200) echo "secret $1 exists, unchanged"; return ;;
    404) ;;
    *) echo "reading secret $1 failed: HTTP $code"; exit 1 ;;
  esac
  pw=$(head -c 2048 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32)
  [ ${#pw} -eq 32 ] || { echo "could not generate a password"; exit 1; }
  code=$(printf '{"apiVersion":"v1","kind":"Secret","type":"kubernetes.io/basic-auth","metadata":{"name":"%s","labels":{"app.kubernetes.io/part-of":"shiftify","shiftify.io/generated":"in-cluster","cnpg.io/reload":"true"}},"stringData":{"username":"%s","password":"%s"}}' \
    "$1" "$2" "$pw" | call -X POST -H 'Content-Type: application/json' --data-binary @- "$api")
  case $code in
    201) echo "secret $1 created" ;;
    409) echo "secret $1 was created meanwhile, unchanged" ;;
    *) echo "creating secret $1 failed: HTTP $code"; exit 1 ;;
  esac
}
