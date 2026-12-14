# clusters/aks

The cluster itself is OpenTofu in `tofu/` (README → AKS). This folder is not implemented yet (Phase 0, AKS part). The AKS cluster runs one environment, prod (`envs/prod`).
This folder will hold the AKS-only overrides of `platform/*`, mirroring `clusters/kind`:
- the Envoy proxy as a `LoadBalancer` with the public IP's DNS label, the HTTPS listener and cert-manager issuer (O-edge);
- gateway rules blocking `/auth/admin` and `/auth/realms/master` (O-edge). There is no Mailpit route here;
- Keycloak's public hostname;
- storage classes;
- the Argo CD applications and Image Updater config.

Kubernetes minor: 1.36, the same as kind. Disks: at most 8 (2 nodes x 4), 6 planned (SPEC → Disk budget). The pods with disks must spread over both nodes.
Postgres: the same two shared servers as kind, with the same sizes (`platform/services-db`, `platform/platform-db`).
No metrics-server here (AKS ships it).
