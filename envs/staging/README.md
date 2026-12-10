# envs/staging

Not implemented yet (Phase 0, AKS part). Will hold the staging environment's objects, mirroring `envs/dev`:
namespace `shiftify-staging`, realm `shiftify-staging` (keycloak-config-cli Job, no `dev-cli` client, no fixed users),
the `SecurityPolicy` issuer for the AKS hostname, and the Kafka topic prefix. Services' `values-staging.yaml` live in their own repos.
