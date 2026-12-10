# clusters/aks

Not implemented yet (Phase 0, AKS part). Will hold the AKS-only overrides of `platform/*`, mirroring `clusters/kind`:
Envoy proxy as a `LoadBalancer` with the public IP's DNS label, the HTTPS listener and cert-manager issuer (O-edge),
Keycloak's public hostname, storage classes, and the Argo CD applications. Kubernetes minor: 1.36, the same as kind.
No metrics-server here (AKS ships it).
