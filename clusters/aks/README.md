# clusters/aks

Not implemented yet (Phase 0, AKS part). The AKS cluster runs one environment, prod (`envs/prod`).
This folder will hold the AKS-only overrides of `platform/*`, mirroring `clusters/kind`:
- the Envoy proxy as a `LoadBalancer` with the public IP's DNS label, the HTTPS listener and cert-manager issuer (O-edge);
- gateway rules blocking `/auth/admin` and `/auth/realms/master` (O-edge). There is no Mailpit route here;
- Keycloak's public hostname;
- storage classes;
- the Argo CD applications and Image Updater config.

Kubernetes minor: 1.36, the same as kind. Node size: must allow about 11 attached data disks (SPEC decision 11).
CNPG volumes: at least 4 Gi each (data and WAL share the volume; Azure bills 4 GiB as the smallest tier anyway).
No metrics-server here (AKS ships it).
