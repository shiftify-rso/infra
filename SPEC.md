# `infra` — Service Spec

## Purpose
- **Tier:** platform (general SPEC §10)
- **Responsibility:** the clusters Shiftify runs on: operators, shared platform components, per-environment namespaces, the edge gateway, and how a developer runs all of it locally.
- **Status:** Phase 0, local part (kind). AKS, OpenTofu, Argo CD, RabbitMQ, KEDA, observability, NetworkPolicies and Sealed Secrets come later (build plan).

## Resolved open decisions
| ID | Choice | Why |
|---|---|---|
| O-tenant | **Plan, not built.** Namespace `shiftify-prod-<org>` per tenant (`shiftify-dev-<org>` on kind) for tenant-scoped config, Secrets, ResourceQuota and NetworkPolicy; services stay pooled in `shiftify-<env>`. Onboarding = a templated set of those objects (Helm/kustomize) applied by Argo CD. Demo tenants: two orgs in prod | Matches §1 pooled tenancy; isolation of data stays with RLS, the namespace holds what differs per tenant |
| O-edge | **Plan, not built.** One public hostname (Azure public IP DNS label), path routing as on kind; HTTPS listener with a cert-manager + Let's Encrypt (HTTP-01) certificate; Envoy Gateway `BackendTrafficPolicy` rate limit per client IP on `/api` and `/graphql`. Not public on AKS: Mailpit UI (its route exists only in `clusters/kind`; port-forward instead) and Keycloak's admin console and master realm (block `/auth/admin` and `/auth/realms/master` at the gateway; port-forward for admin work) | A DNS label gives exactly one hostname, which is why kind also uses one host + paths. Only login, token and JWKS endpoints need to be public |
| O-events (part) | Outbox recovery: the connector uses `snapshot.mode: when_needed` and outbox rows are kept 7 days (cleanup `CronJob`), so after a lost replication slot `scripts/cdc-reset.sh` re-sends them. Topic ownership is still open (Notes) | Keeps §12's at-least-once promise when a slot is invalidated; the cost is duplicates, which idempotent consumers already handle |
| O-observe | Open | Out of scope for Phase 0 |

## Local platform decisions (Phase 0)
| # | Decision | Why |
|---|---|---|
| 1 | `make` targets wrap small scripts: kind + local registry, then Tilt | One command up/down; the smoke test and memory check run without the Tilt UI |
| 2 | Helm charts rendered by Tilt's `helm()` (= `helm template`); operators without a chart (Keycloak, Apicurio) vendored in `platform/*-operator/upstream` and applied via kustomize | Same rendering Argo CD uses; the same chart + values files become Argo CD sources. Vendoring makes bring-up reproducible and bumps reviewable |
| 3 | No Argo CD locally yet. In the Argo/AKS step, Argo CD takes over the platform layer on kind and Tilt keeps only the services being worked on | Free place to build and debug the Argo setup before AKS |
| 4 | One host, `http://localhost`, routed by path; no TLS on kind | Same shape as the single AKS hostname; `localhost` is a browser secure context (Keycloak JS needs Web Crypto) |
| 5 | Realm as code with **keycloak-config-cli** (a Job that makes the realm match a YAML file, creating or updating) | Works the same on kind and AKS and updates in place, so realm changes never require re-creating the realm (and losing users) |
| 6 | Namespaces: one per operator, `platform` for shared components, one for the environment (below) | The same layout on kind and AKS; only the environment name differs |
| 7 | Dev credentials generated at bring-up into Secrets; operators generate their own; `make creds` prints them. A gitignored `.env` is added only when the first external key (holidays API) arrives | Nothing secret in Git; same "generated into a Secret" idea as on AKS |
| 8 | Profiles `core`, `events`, `all`; every JVM container has a memory limit and sizes its heap as a percentage of it (`MaxRAMPercentage`, or the operator's own percentage), never `-Xmx` | Devs start only what they need; heaps follow limits |
| 9 | Kafka Connect image = `platform/kafka-connect-image/Dockerfile` (Strimzi Kafka image + Debezium PostgreSQL plugin, checksum-pinned). Tilt builds it locally; CI builds it to GHCR for AKS | Same image everywhere, through the normal image pipeline (scan, SBOM, sign) |
| 10 | Apicurio Registry via its operator (`ApicurioRegistry3`), storage in PostgreSQL | Declarative like the rest of the platform; SQL is the storage Apicurio recommends for production |
| 11 | One CNPG cluster per database user: `keycloak-db`, `apicurio-db`, and one per service (`<service>-db`, declared in the service's own chart; `smoke-db` is the template). The same on kind and AKS | Strongest isolation (R3); a service owns its database end to end. With staging dropped, AKS has about 10 Postgres clusters. Cost: one Postgres pod each, and on AKS one Azure disk each: the AKS node size must allow about **11 attached data disks** (10 Postgres + Kafka). Check the VM size's max data disks when the AKS step picks one |
| 12 | Kubernetes **1.36** on kind; AKS uses the same minor | Middle of the AKS-supported range in Dec 2026 |

## Environments
| Environment | Cluster | Namespace | Hostname | Realm |
|---|---|---|---|---|
| dev | kind (`kind-shiftify`), one per developer | `shiftify-dev` | `http://localhost` | `shiftify-dev` |
| prod | AKS (later) | `shiftify-prod` | AKS DNS label (O-edge) | `shiftify-prod` |

One environment per cluster, with the same platform layout on both (§12): operators, Kafka and Keycloak in their namespaces, one database per service, one realm. Service charts have `values-dev.yaml` and `values-prod.yaml` only. Argo CD Image Updater deploys every new `main` image to prod; a freeze before grading is a PR here that pins image digests and pauses Image Updater (`envs/prod`).

## Namespaces
| Namespace | Contents |
|---|---|
| `cnpg-system` | CloudNativePG operator |
| `strimzi-system` | Strimzi cluster operator (watches all namespaces) |
| `apicurio-system` | Apicurio Registry operator (watches `platform`) |
| `envoy-gateway-system` | Envoy Gateway controller and the Envoy proxy pods |
| `platform` | Gateway `shiftify`; Kafka `kafka` (KRaft, Topic Operator); KafkaConnect `connect`; Apicurio `apicurio` + `apicurio-db`; Keycloak operator, `keycloak` + `keycloak-db`; Mailpit; realm Jobs |
| `shiftify-<env>` | Services and their `<service>-db` clusters; dev also has `echo` and `smoke-db` |
| `kube-system` | metrics-server (kind only; AKS has it built in) |

Routes attach to the Gateway only from namespaces labelled `shiftify.io/gateway-routes: "true"`.

## Edge
| Path | Backend | Auth |
|---|---|---|
| `/auth` | Keycloak (`keycloak-service.platform:8080`, `http-relative-path=/auth`) | public |
| `/mail` | Mailpit UI | kind only (route in `clusters/kind/gateway`) |
| `/echo` | sample echo service (dev) | JWT (`SecurityPolicy echo-jwt`) |
| `/`, `/graphql`, `/api/<service>/v1` | web, bff, services (Phase 1+) | JWT on API routes |

JWT validation: issuer `http://localhost/auth/realms/shiftify-dev` (the public URL in the token), keys fetched in-cluster from Keycloak's JWKS endpoint. Audience checks are left to O-auth.

## Owned data
- Realm bootstrap (`envs/<env>/realm/*.yaml`): realm, roles `admin`/`manager`/`employee`, clients `web` (public, PKCE; redirects to `http://localhost` and, for web's Vite dev server, `http://localhost:5173`) and `dev-cli` (dev only, password grant), users `admin` and `test` (dev only). Real users are created by `auth` at runtime.
- The PostgreSQL image catalog (`ClusterImageCatalog postgresql`, PG 18).

## Dependencies
| Needs | From | Mechanism |
|---|---|---|
| Container images | Docker Hub, Quay, GHCR | pulled by the kind node |
| Helm charts | chart repos (pinned versions) | pulled once by Tilt, cached in `.cache/` |
| Keycloak/Apicurio operator manifests | GitHub raw (pinned tags) | vendored in the repo by `scripts/vendor.sh` |
| Debezium plugin | Maven Central (pinned, checksummed) | Docker build |

## Failure behaviour
Local only: a crashed platform pod is restarted by its operator or Deployment; data survives pod restarts (PVCs) but not `make down`. `make up` is idempotent and re-applies everything.
If Debezium stops reading (Connect down, or a `core` run after `all`), a service DB's replication slot holds at most 512 MB of WAL (`max_slot_wal_keep_size`). Past that, Postgres invalidates the slot rather than filling the disk. `scripts/cdc-reset.sh <connector>` drops the slot and clears the connector's position. With `snapshot.mode: when_needed`, Debezium then re-reads the outbox rows retained for 7 days, so delivery stays at-least-once (general SPEC §12) and consumers deduplicate. Data and WAL share each database's volume. `max_wal_size: 256MB` bounds the checkpoint WAL, and volumes are 2 Gi on kind and at least 4 Gi on AKS.

## Config & secrets
| Secret | Namespace | Created by | Used by |
|---|---|---|---|
| `keycloak-initial-admin` | platform | Keycloak operator | realm Job (admin API) |
| `keycloak-db-app`, `apicurio-db-app`, `<service>-db-app` | platform / `shiftify-<env>` | CNPG | Keycloak, Apicurio, services |
| `realm-shiftify-dev-users` | platform | `scripts/dev-secrets.sh` | realm Job (user passwords), smoke test |
| `<service>-db-debezium` (basic-auth) | `shiftify-<env>` | dev: `scripts/dev-secrets.sh` (`smoke-db-debezium`); prod: Sealed Secret | CNPG managed role `debezium`, Kafka Connect (via RBAC) |

Per-cluster differences live in `clusters/<cluster>/` (kind: NodePort gateway, Keycloak hostname, metrics-server); per-environment objects in `envs/<env>/`. All versions are pinned (README → Versions).

## Dev/prod gaps
Known differences between kind and AKS, accepted for Phase 0: no TLS on kind; NodePort + port mapping instead of a cloud load balancer; local-path disks instead of Azure disks; single replicas; Kafka without TLS/SCRAM users yet; solver function as a container (Phase 3); applied by Tilt instead of Argo CD (until the Argo step).

## Notes
- Strimzi, Keycloak and Apicurio already create NetworkPolicies for their own pods. In particular, Kafka Connect's REST port only admits the Strimzi operator. The deny-all baseline comes in Phase 4.
- Watch items:
  - The Keycloak operator (26.8) adds a reconciling `KeycloakOIDCClient` CRD; realms, roles and users still need keycloak-config-cli.
  - Topic ownership is open. `platform/kafka` turns off broker auto-creation and says topics are declared as `KafkaTopic` resources, but the smoke connector creates `smoke.public.outbox` itself (`topic.creation.*`). Decide under O-events with the first producing service: either `KafkaTopic` resources (partitions and retention in Git) or creation by Connect.
  - Strimzi 1.x can mount connector plugins from an OCI image volume (`KafkaConnect.spec.plugins`) instead of a custom image. That is worth revisiting once ImageVolume is confirmed on AKS.

## Memory
Measured with `make mem` on 2026-12-10, WSL2 with 16 GB / 12 CPUs, idle after bring-up. Each profile started on a fresh cluster.

| Profile | Node total (`docker stats`) | Sum of pods (`kubectl top`) | Bring-up (`make ci`) |
|---|---|---|---|
| `core` | 2.8 GiB | 2.1 GiB | 2 min 53 s |
| `events` | 3.5 GiB | 2.8 GiB | 2 min 57 s |
| `all` | **5.7 GiB** | 4.5 GiB | 5 min 3 s |

Largest pods (`all`, re-measured 2026-12-11 with the Debezium connector running): kube-apiserver 900 Mi (it grows with the number of CRDs), Kafka Connect 831 Mi (limit 1 Gi; it was OOM-killed at 768 Mi), Keycloak 646 Mi, Kafka 608 Mi, Strimzi operator 245 Mi, Apicurio 228 Mi, Keycloak operator 210 Mi, Apicurio operator 186 Mi, Topic Operator 149 Mi; each Postgres 45–85 Mi. Idle CPU is about 1.2 cores.

The node total is what the machine pays. It includes the kubelet, containerd and page cache, so it is higher than the pod sum. Later phases add about 8 Spring services, the BFF and web (~3.5–4 GiB), plus RabbitMQ and observability (~1.5 GiB), for about 11–12 GiB with everything on. That fits 16 GB, but a dev normally runs a profile plus the services they work on.

## Acceptance tests
`make smoke` (scripts/smoke.sh) checks:
1. `smoke-db` accepts a network connection as its app user and runs with `wal_level=logical` (Debezium-ready).
2. A KafkaTopic created through the Topic Operator round-trips a message.
3. Kafka Connect has the Debezium `PostgresConnector` plugin loaded.
3b. End to end CDC (profile `all`): a row the app user inserts into `smoke-db`'s `outbox` table arrives on topic `smoke.public.outbox`. The path runs through the `debezium` role, the publication, the Secret read via RBAC and the connector.
4. Apicurio stores and returns a JSON Schema.
5. Keycloak issues a token to the `test` user of `shiftify-dev`.
6. Envoy returns 401 on `/echo` without a token or with a tampered one, and 200 with a valid one.
7. Mailpit's UI answers at `/mail`.

Covers the platform side of R2, R3, R18, R23 and R24 (requirements.md).
