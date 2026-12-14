#!/usr/bin/env bash
# The Sealed Secrets sealing key: without it no SealedSecret in Git can be decrypted (README → Sealed Secrets).
#   scripts/sealing-key.sh backup <kind|aks> <file>    save the cluster's keys to <file> (outside the repo)
#   scripts/sealing-key.sh restore <kind|aks> <file>   load them into a new cluster, before `make aks-platform`
# The key is never printed. Keep the file in the team's vault and delete the local copy.
source "$(dirname "$0")/lib.sh"

NS=sealed-secrets
LABEL=sealedsecrets.bitnami.com/sealed-secrets-key
CONTROLLER=sealed-secrets-controller

case ${2:-} in
  kind) cluster_exists || die "no kind cluster"; KCTX=$CONTEXT ;;
  aks) load_env; check_azure; check_aks_context; KCTX=$AKS_CONTEXT ;;
  *) die "usage: $0 backup|restore kind|aks <file>" ;;
esac
FILE=${3:-}
[ -n "$FILE" ] || die "usage: $0 ${1:-backup} $2 <file>"
k() { kubectl --context "$KCTX" "$@"; }

outside_repos() { # the file must not be inside this repo or the shiftify root repo (they are public)
  local dir abs top
  dir=$(cd "$(dirname "$FILE")" 2>/dev/null && pwd -P) || die "folder of $FILE does not exist"
  abs="$dir/$(basename "$FILE")"
  for top in "$INFRA_DIR" "$(cd "$INFRA_DIR/.." && pwd -P)"; do
    if git -C "$top" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      top=$(git -C "$top" rev-parse --show-toplevel)
      case $abs in "$top"/*) die "$FILE is inside the git repo $top; save it outside any repo" ;; esac
    fi
  done
  FILE=$abs
}

backup() {
  outside_repos
  [ ! -e "$FILE" ] || die "$FILE exists; choose a new file name"
  local n
  n=$(k -n "$NS" get secrets -l "$LABEL" -o name | wc -l)
  [ "$n" -gt 0 ] || die "no sealing key in namespace $NS on $KCTX (is the platform deployed?)"
  # Only what a restore needs (no uid, resourceVersion or owner), written straight to the file.
  (umask 077; k -n "$NS" get secrets -l "$LABEL" -o go-template='{{range .items}}---
apiVersion: v1
kind: Secret
type: {{.type}}
metadata:
  name: {{.metadata.name}}
  namespace: {{.metadata.namespace}}
  labels:
{{- range $k, $v := .metadata.labels}}
    {{$k}}: "{{$v}}"
{{- end}}
data:
{{- range $k, $v := .data}}
  {{$k}}: {{$v}}
{{- end}}
{{end}}' > "$FILE")
  info "saved $n sealing key(s) of $KCTX to $FILE (mode 600)"
  info "put it in the team vault, then delete this copy"
}

restore() {
  [ -f "$FILE" ] || die "$FILE does not exist"
  grep -q "$LABEL" "$FILE" || die "$FILE does not look like a sealing key backup"
  k get namespace "$NS" >/dev/null 2>&1 || k create namespace "$NS" >/dev/null
  # apply prints only the object names.
  k apply -f "$FILE"
  if k -n "$NS" get deploy "$CONTROLLER" >/dev/null 2>&1; then
    k -n "$NS" rollout restart deploy "$CONTROLLER" >/dev/null
    k -n "$NS" rollout status deploy "$CONTROLLER" --timeout=180s >/dev/null
    info "controller restarted with the restored key(s)"
    local total restored
    total=$(k -n "$NS" get secrets -l "$LABEL" -o name | wc -l)
    restored=$(grep -c '^kind: Secret' "$FILE")
    if [ "$total" -gt "$restored" ]; then
      warn "the cluster also has $((total - restored)) key(s) of its own (it was started before the restore)."
      warn "New seals use the newest key, so back up again: scripts/sealing-key.sh backup $2 <new file>"
    fi
  else
    info "restored; the controller will use the key(s) when it starts (make aks-platform)"
  fi
}

case ${1:-} in
  backup) backup ;;
  restore) restore ;;
  *) die "usage: $0 backup|restore kind|aks <file>" ;;
esac
