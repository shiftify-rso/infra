# `infra` — Service Spec

## Purpose
- **Tier:** platform (general SPEC §10)
- **Responsibility:** the clusters Shiftify runs on: operators, shared platform components, per-environment namespaces, the edge gateway, and how a developer runs all of it locally.
- **Status:** Phase 0: local part (kind) done; AKS cluster (OpenTofu) done; Argo CD deploys the platform on both, prod platform on AKS done. Services on AKS and Image Updater are next; RabbitMQ, KEDA, observability and NetworkPolicies come later (build plan).

## Resolved open decisions
| ID | Choice | Why |
|---|---|---|
| O-tenant | **Plan, not built.** Namespace `shiftify-prod-<org>` per tenant (`shiftify-dev-<org>` on kind) for tenant-scoped config, Secrets, ResourceQuota and NetworkPolicy; services stay pooled in `shiftify-<env>`. Onboarding = a templated set of those objects (Helm/kustomize) applied by Argo CD. Demo tenants: two orgs in prod | Matches §1 pooled tenancy; isolation of data stays with RLS, the namespace holds what differs per tenant |
| O-edge | One public hostname (Azure public IP DNS label), path routing as on kind; HTTPS listener with a cert-manager + Let's Encrypt (HTTP-01) certificate; Envoy Gateway global rate limit (counters in a Redis without disk) of 20 requests per second per client IP on `/api` and `/graphql`, applied before JWT validation; the load balancer keeps the client IP (`externalTrafficPolicy: Local`). Plain HTTP serves only ACME challenges and a redirect to HTTPS (routes from namespace `edge`). Not public on AKS: Mailpit UI (its route exists only in `clusters/kind`; port-forward instead) and Keycloak's admin console and master realm (block `/auth/admin` and `/auth/realms/master` at the gateway; port-forward for admin work) | A DNS label gives exactly one hostname, which is why kind also uses one host + paths. Only login, token and JWKS endpoints need to be public |
| O-events (part) | Outbox recovery: the connector uses `snapshot.mode: when_needed` and outbox rows are kept 7 days (cleanup `CronJob`), so after a lost replication slot `scripts/cdc-reset.sh` re-sends them. | Keeps §12's at-least-once promise when a slot is invalidated; the cost is duplicates, which idempotent consumers already handle |
| O-events (topics) | Each service declares its topics as `KafkaTopic` resources in its own chart (namespace `platform`), named `<service>.<entity>.v1`, e.g. `staff.employee.v1`. Only infra's smoke services let Connect create theirs (`<service>.public.outbox`) | Partitions and retention are in Git, and a new service needs no infra PR (same idea as decision 13) |
| O-observe | Open | Out of scope for Phase 0 |

## Local platform decisions (Phase 0)
| # | Decision | Why |
|---|---|---|
| 1 | `make` targets wrap small scripts: kind + local registry, Argo CD, then Tilt for the services | One command up/down; the smoke test and memory check run without the Tilt UI |
| 2 | Upstream Helm charts with values from `platform/` or `clusters/`; operators without a chart (Keycloak, Apicurio) vendored in `platform/*-operator/upstream` and applied via kustomize | Vendoring makes bring-up reproducible and bumps reviewable |
| 3 | Argo CD deploys the platform on kind and AKS alike: Helm installs Argo CD, and one root app (`charts/apps`, app of apps) renders an Application per component with sync waves, chart versions and per-cluster values (`clusters/<cluster>/apps.yaml`). Argo CD reads GitHub; infra devs test a pushed branch with `ARGO_REVISION`. Tilt runs only services, and its old platform resource names wait for the Argo CD apps. No ingress for Argo CD (port-forward) | One way to deploy on both clusters, so kind is where the Argo setup is debugged. Service Tiltfiles keep working unchanged |
| 4 | One host, `http://localhost`, routed by path; no TLS on kind | Same shape as the single AKS hostname; `localhost` is a browser secure context (Keycloak JS needs Web Crypto) |
| 5 | Realm as code with **keycloak-config-cli** (a Job that makes the realm match a YAML file, creating or updating), rendered by one Helm chart (`charts/realm`) for both environments; `devOnly` adds the `dev-cli` client and the fixed users | Works the same on kind and AKS and updates in place, so realm changes never require re-creating the realm (and losing users). One template, so dev and prod can't drift; keycloak-config-cli can't merge several files into one realm |
| 6 | Namespaces: one per operator, `platform` for shared components, one for the environment (below) | The same layout on kind and AKS; only the environment name differs |
| 7 | Realm secrets (client secret of `auth-provisioner`, dev user passwords) generated in the cluster by the realm chart's Job, like the database passwords; operators generate their own; `make creds` prints the dev ones. Values from outside (holidays API key) will be SealedSecrets | Nothing secret in Git, the same on kind and AKS |
| 8 | Profiles `core`, `events`, `all`; every JVM container has a memory limit and sizes its heap as a percentage of it (`MaxRAMPercentage`, or the operator's own percentage), never `-Xmx` | Devs start only what they need; heaps follow limits |
| 9 | Kafka Connect image = `platform/kafka-connect-image/Dockerfile` (Strimzi Kafka image + Debezium PostgreSQL plugin, checksum-pinned). CI (`.github/workflows/kafka-connect-image.yml`) builds it to GHCR on every change on `main`; kind and AKS pull the same digest | Same image everywhere, through the normal image pipeline (scan, SBOM, sign) |
| 10 | Apicurio Registry via its operator (`ApicurioRegistry3`), storage in PostgreSQL | Declarative like the rest of the platform; SQL is the storage Apicurio recommends for production |
| 11 | Two shared CNPG servers, the same on kind and AKS: `services-db` (namespace `shiftify-<env>`, one database and owner user per service) and `platform-db` (namespace `platform`, Keycloak and Apicurio). Replaces one server per service | The Azure student quota gives 2 nodes with 4 data disks each (→ Disk budget). Services stay separated by database, user and `REVOKE CONNECT` (R3); they share the server's memory, WAL and restarts |
| 12 | Kubernetes **1.36** on kind; AKS uses the same minor | Middle of the AKS-supported range in Dec 2026 |
| 13 | A service declares its own users, database, publication, connector and outbox cleanup in its Helm chart, copied from `charts/service-db` | A new service needs no infra PR. Moving to one shared chart later needs no data migration |
| 14 | Database passwords are generated in the cluster by a Job per service (and one for `platform-db`), and are **never in Git**, not even sealed. The Job may create Secrets and read only its own two; it never changes an existing one or prints a password | Same on kind and AKS; a rebuilt cluster gets new passwords, with no infra PR per service and no sealing key to restore. Sealed Secrets (§12) stay for values that come from outside, e.g. the holidays API key |

## Environments
| Environment | Cluster | Namespace | Hostname | Realm |
|---|---|---|---|---|
| dev | kind (`kind-shiftify`), one per developer | `shiftify-dev` | `http://localhost` | `shiftify-dev` |
| prod | AKS | `shiftify-prod` | AKS DNS label (O-edge) | `shiftify-prod` |

One environment per cluster, with the same platform layout on both (§12): operators, Kafka and Keycloak in their namespaces, one database per service on a shared server, one realm. Service charts have `values-dev.yaml` and `values-prod.yaml` only. Argo CD Image Updater deploys every new `main` image to prod; a freeze before grading is a PR here that pins image digests and pauses Image Updater (`envs/prod`).

## Namespaces
| Namespace | Contents |
|---|---|
| `cnpg-system` | CloudNativePG operator |
| `strimzi-system` | Strimzi cluster operator (watches all namespaces) |
| `apicurio-system` | Apicurio Registry operator (watches `platform`) |
| `envoy-gateway-system` | Envoy Gateway controller, the Envoy proxy pods, the rate limit service and its Redis |
| `argocd` | Argo CD (installed by `scripts/argocd.sh`, not by itself) |
| `sealed-secrets` | Sealed Secrets controller and its sealing key |
| `cert-manager` | cert-manager (AKS only) |
| `edge` | AKS only: the TLS certificate and the plain-HTTP routes (ACME challenges, redirect to HTTPS) |
| `platform` | Gateway `shiftify`; Kafka `kafka` (KRaft, Topic Operator); KafkaConnect `connect`; `platform-db`; Apicurio `apicurio`; Keycloak operator, `keycloak`; Mailpit; realm Jobs |
| `shiftify-<env>` | Services and `services-db`; dev also has `echo` and the template's test services `smoke` and `smoke2` (databases only) |
| `kube-system` | metrics-server (kind only; AKS has it built in) |

Routes attach to the Gateway only from namespaces labelled `shiftify.io/gateway-routes: "true"`.

## Edge
| Path | Backend | Auth |
|---|---|---|
| `/auth` | Keycloak (`keycloak-service.platform:8080`, `http-relative-path=/auth`) | public |
| `/mail` | Mailpit UI | kind only (route in `clusters/kind/gateway`) |
| `/auth/admin`, `/auth/realms/master` | 404 at the gateway | AKS only (`clusters/aks/gateway/blocked.yaml`); admin work through a port-forward |
| `/echo` | sample echo service (dev) | JWT (`SecurityPolicy echo-jwt`) |
| `/`, `/graphql`, `/api/<service>/v1` | web, bff, services (Phase 1+) | JWT on API routes |

JWT validation: issuer `<public URL>/auth/realms/shiftify-<env>` (the public URL in the token: `http://localhost` on kind, `https://shiftify-rso.austriaeast.cloudapp.azure.com` on AKS), keys fetched in-cluster from Keycloak's JWKS endpoint. Audience checks are left to O-auth.

**Public URL:** set only in `clusters/<cluster>/apps.yaml` (`publicUrl`). The root app passes it to Keycloak's hostname, the realm's web client, and on AKS to the HTTPS listener and the certificate. `scripts/argocd.sh` checks the AKS value against the public IP's DNS name.

**Rate limit:** 20 requests per second per client IP on `/api` and on `/graphql` (`platform/gateway/rate-limit.yaml`), then 429.

**Claims:** access tokens for `web` and `dev-cli` carry `org_id` (a uuid string), and for users created by `auth` also `employee_id`, `role` and `department_ids` (general SPEC §10). They come from user attributes that only admins may edit; the user profile declares them, since Keycloak drops undeclared attributes. Both dev users are in the same fixed organization and have only `org_id`. Prod has no fixed users: `make aks-admin` creates an organization (new `org_id`) and its first admin (attributes `org_id`, `role=admin`, realm role `admin`, temporary password); the smoke test's organization and admin come from `scripts/aks-admin.sh smoke`.

**Invites:** the realm sends email through Mailpit (`mailpit.platform.svc:1025`). `auth` uses the confidential client `auth-provisioner` (service account with `realm-management` roles `manage-users` and `view-realm`) to create users and send their password-setup email. Since Keycloak 26.8.2 the admin API also requires the token to carry the scope `kc-admin-api` (and the admin API audience it adds), so the client has that optional scope and `auth` requests it.

## Owned data
- Realm bootstrap (`charts/realm`, values `envs/<env>/realm.yaml`): realm, roles `admin`/`manager`/`employee`, clients `web` (public, PKCE; redirects to the public URL and on kind also web's Vite dev server `http://localhost:5173`), `dev-cli` (dev only, password grant) and `auth-provisioner` (confidential, service account), users `admin` and `test` (dev only; `test` also has an `employee_id`, so it can use employee features, although staff has no such employee), the user profile and the SMTP server (Mailpit in both environments). Real users are created by `auth` at runtime.
- The database servers `services-db` and `platform-db`. Their databases belong to the services, Keycloak and Apicurio.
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

**Shared WAL.** All databases on `services-db` write to one WAL, and each service's replication slot keeps that WAL until its connector confirms it.
- **Idle service:** without events its slot would fall behind while others write. Each connector's heartbeat (`pg_logical_emit_message` every 10 s) moves it forward.
- **Connector not running** (Connect down, or a `core` run after `all`): its slot holds at most 3 GB (`max_slot_wal_keep_size`), counting every service's writes. Past that Postgres invalidates the slot instead of filling the disk for everyone.
- **Lost slot:** Connect still reports the connector as `RUNNING`, but events stop. `make smoke` checks the slots; Phase 4 needs an alert on `pg_replication_slots.wal_status = 'lost'`.
- **Recovery:** `scripts/cdc-reset.sh <service>-outbox` drops the slot and clears the connector's position. With `snapshot.mode: when_needed`, Debezium re-reads the outbox rows retained for 7 days, so delivery stays at-least-once (general SPEC §12) and consumers deduplicate.

## Config & secrets
| Secret | Namespace | Created by | Used by |
|---|---|---|---|
| `keycloak-initial-admin` | platform | Keycloak operator | realm Job (admin API) |
| `keycloak-db-app`, `apicurio-db-app` | platform | Job `platform-db-credentials` | CNPG, Keycloak, Apicurio |
| `realm-shiftify-dev-users` | platform | realm chart's secrets Job (dev only) | realm Job (user passwords), smoke test |
| `realm-shiftify-<env>-clients` | platform | realm chart's secrets Job | realm Job (client secret of `auth-provisioner`) |
| `auth-provisioner` (key `client-secret`) | `shiftify-<env>` | realm chart's secrets Job, copied from `realm-shiftify-<env>-clients` | `auth`, smoke test |
| `realm-shiftify-prod-smoke` | platform | `scripts/aks-admin.sh smoke` | AKS smoke test (login of `smoke-admin`) |
| `argocd-initial-admin-secret` | argocd | Argo CD | Argo CD UI (port-forward) |
| sealing key (`sealed-secrets-key*`) | sealed-secrets | Sealed Secrets controller, or restored by `scripts/sealing-key.sh` | decrypting SealedSecrets; backed up to the team vault |
| `shiftify-tls` | edge | cert-manager (Let's Encrypt) | HTTPS listener (AKS) |
| `<service>-db-app`, `<service>-db-debezium` | `shiftify-<env>` | Job `<service>-db-credentials` in the service's chart | CNPG and the service; CNPG and Kafka Connect (via RBAC) |

Per-cluster differences live in `clusters/<cluster>/` (kind: NodePort gateway, Mailpit route, metrics-server; AKS: load balancer, HTTPS, blocked admin paths, cert-manager); per-environment objects and values in `envs/<env>/`. All versions are pinned (README → Versions).

## Database access
| User | Rights |
|---|---|
| `<service>` | owns its database. No superuser, createrole, createdb, bypassrls or replication |
| `<service>_debezium` | replication, `SELECT` on `outbox` only |
| CNPG's metrics exporter | connects only to the empty default databases `app` and `postgres` |
| everyone else | can't connect: `CONNECT` is revoked from `PUBLIC` on every database. Services do it in their first migration; infra does it for `platform-db` and for the default databases of both servers |

**Tenant isolation (R10):** services connect as the table owner, and Postgres skips row-level security for owners. Every tenant table therefore needs both `ENABLE` and `FORCE ROW LEVEL SECURITY`. The outbox has none: Debezium's re-read and the cleanup job would silently see no rows.

**TODO Phase 4:** an admission policy that rejects service charts whose `DatabaseRole` asks for more than the table above. Until then PR review has to catch it.

## AKS cluster
| # | Decision | Why |
|---|---|---|
| A1 | OpenTofu in `tofu/` with modules (`aks`, `public-ip`) and one root per environment (`tofu/prod`). State in Azure Storage; the backend, subscription, region and node size come from `.env.azure` (`make azure-setup`), never from Git. HCL stays Terraform-compatible | The repo is public; a teammate's account works without code changes |
| A2 | AKS free tier, Kubernetes 1.36, 2 x `Standard_E2as_v4` in zone 1 | Student quota: 6 vCPUs per region, 4 per VM family. One zone, so a disk (zonal) can reattach to the other node. Zone 2 is blocked for this size on student subscriptions |
| A3 | Azure CNI Overlay with Cilium as data plane and NetworkPolicy engine | Microsoft's current default; enforces the Phase 4 NetworkPolicies with no extra pods of ours; kubenet is being retired |
| A4 | Ephemeral OS disks, 48 GiB, in the VM's 50 GiB local cache | Free, faster, and they don't use the 4 data disk slots per node |
| A5 | No automatic upgrades. By hand: scale to 1 node, upgrade (one surge node), scale back to 2 (README → AKS). Node OS updates in place (`Unmanaged`) | The VM family quota (4 vCPUs) has no room for a third node, and AKS allows `max unavailable` only on user pools, not on our one system pool. During an upgrade only one node runs, so pods with disks go down (Disk budget): never before grading |
| A6 | Static Standard public IP with DNS label `shiftify-rso`, in resource group `shiftify-prod`; the cluster identity gets Network Contributor on it | One stable hostname (O-edge) that survives stop/start; the node resource group belongs to AKS |
| A7 | No monitoring add-ons (Container Insights, Managed Prometheus), no Azure Policy | Cost; observability is our own stack (Phase 4) |
| A8 | `make aks-platform` installs Argo CD and the root app on AKS; Argo CD deploys `main` (decision 3). OpenTofu only creates Azure resources | Same path as kind; nothing in the cluster is applied by hand |
| A9 | HTTPS with cert-manager and Let's Encrypt (HTTP-01 through the Gateway). Issuers `letsencrypt-staging` and `letsencrypt`; the Certificate names one (`clusters/aks/gateway/tls.yaml`). Testing uses staging | Production allows 5 certificates per hostname a week |
| A10 | Sealed Secrets controller with one sealing key per cluster (no 30-day key renewal). `scripts/sealing-key.sh` backs it up to a file outside the repo (for the team vault) and restores it into a new cluster before Argo CD starts the controller | A rebuilt cluster can decrypt the SealedSecrets in Git; with a single key one backup stays complete |
| A11 | Pods with a data disk carry `shiftify.io/disk: "true"` and prefer nodes without another such pod (soft anti-affinity over all namespaces). CNPG `Cluster`s are never pruned or deleted by Argo CD (`Delete=false,Prune=false`), nor are the AKS namespaces | 4 disks per node (Disk budget); deleting a Cluster deletes its disk |
| A12 | CPU: small requests and no CPU limits on everything of ours; memory limits as everywhere | CPU is the tight resource on 2 x 2 vCPUs; limits would only throttle |

## Disk budget
At most **8** data disks on AKS (2 nodes x 4). One per stateful pod:

| Disk | Size | Phase |
|---|---|---|
| `services-db` | 8 Gi | 0 |
| `platform-db` | 4 Gi | 0 |
| Kafka | 5 Gi | 0 |
| RabbitMQ | set later | 3 |
| Prometheus | set later | 4 |
| Loki | set later | 4 |

That is **6 of 8**. Anything else that wants a disk (a second replica, Grafana, Alertmanager) comes out of the remaining 2. Each node takes only 4, so the pods with disks must also spread over both nodes: they carry the label `shiftify.io/disk: "true"` and avoid nodes that already run one (A11). Argo CD, the rate limit's Redis and Mailpit have no disk. During a node upgrade only one node runs, so at most 4 of them can be up (A5). OS disks are ephemeral and don't count.

## Dev/prod gaps
Known differences between kind and AKS, accepted for Phase 0: no TLS (and no cert-manager) on kind; NodePort + port mapping instead of a cloud load balancer; local-path disks instead of Azure disks; single replicas; Kafka without TLS/SCRAM users yet; solver function as a container (Phase 3); Keycloak's admin console public on kind; services from Tilt on kind, from Argo CD on AKS.

## Notes
- Strimzi, Keycloak and Apicurio already create NetworkPolicies for their own pods. In particular, Kafka Connect's REST port only admits the Strimzi operator. The deny-all baseline comes in Phase 4.
- Watch items:
  - The Keycloak operator (26.8) adds a reconciling `KeycloakOIDCClient` CRD; realms, roles and users still need keycloak-config-cli.
  - Strimzi 1.x can mount connector plugins from an OCI image volume (`KafkaConnect.spec.plugins`) instead of a custom image. That is worth revisiting once ImageVolume is confirmed on AKS.

## Memory
Measured with `make mem` on 2026-12-12 with the shared Postgres servers, WSL2 with 16 GB / 12 CPUs, idle after bring-up. Each profile started on a fresh cluster. `all` measured again on 2026-12-14 with Argo CD (418 Mi of it; the API server also grows with Argo CD's and Sealed Secrets' CRDs); `core` and `events` are from before Argo CD and now need about 0.5–1 GiB more.

| Profile | Node total (`docker stats`) | Sum of pods (`kubectl top`) | Bring-up (`make ci`) |
|---|---|---|---|
| `core` | 2.8 GiB | 2.0 GiB | 3 min 56 s |
| `events` | 3.8 GiB | 2.9 GiB | 3 min 40 s |
| `all` | **7.2 GiB** | 5.5 GiB | 5 min 59 s |

Largest pods (`all`): Kafka Connect 925 Mi, kube-apiserver 898 Mi (it grows with the number of CRDs), Keycloak 628 Mi, Kafka 478 Mi, Strimzi operator 258 Mi, Apicurio 213 Mi, Keycloak operator 207 Mi, Apicurio operator 187 Mi, Topic Operator 146 Mi, `platform-db` 112 Mi (limit 512 Mi), `services-db` 96 Mi (limit 1 Gi). Kafka Connect is close to its 1 Gi limit: with three connectors (`smoke`, `smoke2`, `staff`) it stayed at 992 Mi through the staff and platform smoke tests, without restarts. Most of that is the heap Strimzi sizes at 75% of the limit, which the JVM keeps once grown. Raise the limit to 1.5 Gi if it is OOM-killed.

The node total is what the machine pays. It includes the kubelet, containerd and page cache, so it is higher than the pod sum. Later phases add about 8 Spring services, the BFF and web (~3.5–4 GiB), plus RabbitMQ and observability (~1.5 GiB), for about 11–12 GiB with everything on. That fits 16 GB, but a dev normally runs a profile plus the services they work on.

## Acceptance tests
`make smoke` (scripts/smoke.sh) checks:
1. A service's owner user connects to its database over the network; `wal_level=logical`.
   - Its users are refused on another service's database.
   - Every database on both servers, the default ones included, admits only its owner and its Debezium user.
   - No service user has superuser, createrole, createdb or bypassrls; only Debezium users replicate.
   - Row-level security applies to the owner user: it sees only the current org's rows, none without an org, and can't write another org's.
2. A KafkaTopic created through the Topic Operator round-trips a message.
3. Kafka Connect has the Debezium `PostgresConnector` plugin loaded.
3b. End to end CDC (profile `all`): a row the owner user inserts into `smoke`'s `outbox` table arrives on topic `smoke.public.outbox`.
3c. Every replication slot is active and keeps its WAL.
4. Apicurio stores and returns a JSON Schema.
5. Keycloak issues a token to the `test` user of `shiftify-dev`, and the token contains `org_id` as a uuid.
5c. `auth-provisioner` gets a token with its client secret and may read the realm's users and roles.
6. Envoy returns 401 on `/echo` without a token or with a tampered one, and 200 with a valid one.
7. Mailpit's UI answers at `/mail`.

Covers the platform side of R2, R3, R10, R18, R23 and R24 (requirements.md).
