#!/usr/bin/env bash
# Refresh the vendored upstream operator manifests (no Helm charts upstream) to the versions in versions.env.
# Vendored so bring-up works offline and every bump shows up as a reviewable diff.
# Usage: bump KEYCLOAK_VERSION / APICURIO_VERSION in versions.env, run this, review `git diff`, commit.
source "$(dirname "$0")/lib.sh"

RAW=https://raw.githubusercontent.com

fetch() { # fetch <url> <dest>
  curl -fsSL "$1" -o "$2.tmp" && mv "$2.tmp" "$2"
  info "$(basename "$2") ← $1"
}

kc_dir="$INFRA_DIR/platform/keycloak-operator/upstream"
mkdir -p "$kc_dir"
for f in keycloaks.k8s.keycloak.org-v1.yml keycloakrealmimports.k8s.keycloak.org-v1.yml \
         keycloakoidcclients.k8s.keycloak.org-v1.yml keycloaksamlclients.k8s.keycloak.org-v1.yml kubernetes.yml; do
  fetch "$RAW/keycloak/keycloak-k8s-resources/$KEYCLOAK_VERSION/kubernetes/$f" "$kc_dir/$f"
done
echo "$KEYCLOAK_VERSION" > "$kc_dir/VERSION"

ap_dir="$INFRA_DIR/platform/apicurio-operator/upstream"
mkdir -p "$ap_dir"
fetch "$RAW/Apicurio/apicurio-registry/$APICURIO_VERSION/operator/install/apicurio-registry-operator-$APICURIO_VERSION.yaml" \
  "$ap_dir/apicurio-registry-operator.yaml"
echo "$APICURIO_VERSION" > "$ap_dir/VERSION"
