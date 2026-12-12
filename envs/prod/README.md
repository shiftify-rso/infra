# envs/prod

Not implemented yet (Phase 0, AKS part). The prod environment's objects on AKS, mirroring `envs/dev`:
namespace `shiftify-prod`, the shared server `services-db`, realm `shiftify-prod` (keycloak-config-cli Job, no `dev-cli` client, no fixed users),
the `SecurityPolicy` issuer for the AKS hostname, and per-tenant namespaces `shiftify-prod-<org>` (O-tenant).

**Deploys:** Argo CD Image Updater deploys every new `main` image to prod. Services use their charts' `values-prod.yaml`.

**Freeze before grading:** a PR to `infra` that pins the image digests and pauses Image Updater; reverting it unfreezes.
`vX.Y.Z` tags only mark releases; they don't deploy anything.
