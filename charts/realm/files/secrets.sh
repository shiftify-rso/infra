# Generates the realm's secrets in the cluster (never in Git): creates a missing Secret, never changes an
# existing one and never prints a value. Same rules as charts/service-db/files/credentials.sh.
set -eu
umask 077
sa=/var/run/secrets/kubernetes.io/serviceaccount
api=https://kubernetes.default.svc/api/v1/namespaces
printf 'Authorization: Bearer %s' "$(cat $sa/token)" > /tmp/auth
# Prints only the HTTP status. A response body (it may contain a Secret) goes to /tmp/body, in memory.
call() { curl -sS --retry 5 --retry-connrefused --cacert $sa/ca.crt -H @/tmp/auth -o /tmp/body -w '%{http_code}' "$@"; }
gen() {
  v=$(head -c 2048 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32)
  [ ${#v} -eq 32 ] || { echo "could not generate a value"; exit 1; }
  printf %s "$v"
}
exists() { # exists <namespace> <name>; leaves the Secret in /tmp/body
  code=$(call "$api/$1/secrets/$2")
  case $code in
    200) return 0 ;;
    404) return 1 ;;
    *) echo "reading secret $1/$2 failed: HTTP $code"; exit 1 ;;
  esac
}
create() { # create <namespace> <name> <data|stringData> <json object>
  code=$(printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"%s","labels":{"app.kubernetes.io/part-of":"shiftify","shiftify.io/generated":"in-cluster"}},"%s":%s}' \
    "$2" "$3" "$4" | call -X POST -H 'Content-Type: application/json' --data-binary @- "$api/$1/secrets")
  rm -f /tmp/body
  case $code in
    201) echo "secret $1/$2 created" ;;
    409) echo "secret $1/$2 was created meanwhile, unchanged" ;;
    *) echo "creating secret $1/$2 failed: HTTP $code"; exit 1 ;;
  esac
}
ensure() { # ensure <namespace> <name> <key>...: a Secret with a new random value per key
  ns=$1 name=$2; shift 2
  if exists "$ns" "$name"; then rm -f /tmp/body; echo "secret $ns/$name exists, unchanged"; return; fi
  json='{' sep=''
  for k in "$@"; do json="$json$sep\"$k\":\"$(gen)\""; sep=','; done
  create "$ns" "$name" stringData "$json}"
}
copy() { # copy <from namespace> <from name> <from key> <to namespace> <to name> <to key>
  if exists "$4" "$5"; then rm -f /tmp/body; echo "secret $4/$5 exists, unchanged"; return; fi
  exists "$1" "$2" || { echo "secret $1/$2 is missing"; exit 1; }
  # The API pretty-prints for curl, so whitespace goes first (base64 has none). The value stays base64.
  v=$(tr -d ' \n\t' < /tmp/body | sed -n "s/.*\"data\":{[^}]*\"$3\":\"\([A-Za-z0-9+/=]*\)\".*/\1/p")
  rm -f /tmp/body
  [ -n "$v" ] || { echo "secret $1/$2 has no key $3"; exit 1; }
  create "$4" "$5" data "{\"$6\":\"$v\"}"
}
