# infra

Clusters, operators and platform configuration for Shiftify: PostgreSQL (CloudNativePG), Kafka (Strimzi, KRaft) + Kafka Connect with Debezium, Apicurio Registry, Keycloak, Envoy Gateway and Mailpit. Argo CD deploys them from this repo, both on the **local dev cluster** (kind, with Tilt for the services you work on) and on **prod AKS** (OpenTofu). See [SPEC.md](SPEC.md).

Part of [Shiftify](https://github.com/shiftify-rso/shiftify). See the [general spec](https://github.com/shiftify-rso/shiftify/blob/main/docs/SPEC.md).

| | |
|---|---|
| Tier | platform |
| Owns | clusters, namespaces, operators, gateway, realm bootstrap |
| Spec | [SPEC.md](SPEC.md) |

## Status
Build plan Phase 0. The local part is done; the AKS part is in progress.

| Area | State |
|---|---|
| Local cluster (kind 1.36 + local registry), one-command up/down | done |
| Profiles `core` / `events` / `all`, hook for service Tiltfiles | done |
| PostgreSQL (CloudNativePG): shared servers `services-db` and `platform-db`, one database and user per service | done |
| Kafka KRaft (Strimzi) + Kafka Connect with Debezium PostgreSQL | done |
| Apicurio Registry (operator, Postgres storage) | done |
| Keycloak (operator) + realm `shiftify-dev` as code (keycloak-config-cli) | done |
| Envoy Gateway: one host, path routes, JWT policy against Keycloak | done |
| Mailpit, metrics-server | done |
| Smoke test, memory measurement | done (all profiles pass; `all` uses 5.8 GiB) |
| Service database template (`charts/service-db`): generated passwords, access rules, RLS, outbox → Debezium → Kafka | done |
| AKS cluster (OpenTofu): `make aks-up`, `aks-stop`, `aks-start`, `aks-down` | done |
| Argo CD deploys the platform on kind and AKS (app of apps, `charts/apps`) | done |
| Prod platform on AKS: realm `shiftify-prod`, HTTPS (Let's Encrypt), rate limit, Sealed Secrets | done |
| Services on AKS through Argo CD, Image Updater | next (Phase 0, AKS part) |
| RabbitMQ, KEDA | Phase 3 |
| Observability, deny-all NetworkPolicies, Kafka TLS/users | Phase 4 |

## Prerequisites
Linux or WSL2 with Docker. Give Docker/WSL2 at least **10 GB** for the full platform (`all` profile; see [Memory](#memory)) — on WSL2 set `memory=` in `%UserProfile%\.wslconfig`.

| Tool | Version | Install (Linux x86_64 / WSL2) |
|---|---|---|
| Docker | 24+ | https://docs.docker.com/engine/install/ |
| kind | ≥ 0.33.0 | `curl -Lo kind https://kind.sigs.k8s.io/dl/v0.33.0/kind-linux-amd64 && sudo install kind /usr/local/bin/` |
| kubectl | ≥ 1.35 | `curl -LO https://dl.k8s.io/release/v1.36.8/bin/linux/amd64/kubectl && sudo install kubectl /usr/local/bin/` |
| Helm | ≥ 3.18 (tested 4.3.3) | `curl -fsSL https://get.helm.sh/helm-v4.3.3-linux-amd64.tar.gz \| tar xz && sudo install linux-amd64/helm /usr/local/bin/` |
| Tilt | ≥ 0.37 (tested 0.38.0) | `curl -fsSL https://github.com/tilt-dev/tilt/releases/download/v0.38.0/tilt.0.38.0.linux.x86_64.tar.gz \| tar xz tilt && sudo install tilt /usr/local/bin/` |
| make, curl | any | `sudo apt install make curl` |

On macOS: `brew install kind kubectl helm tilt-dev/tap/tilt`.

`make cluster` checks these versions before doing anything.

## Bring-up
```sh
make up                      # kind cluster + local registry + Argo CD + whole platform; Tilt UI at http://localhost:10350
make up PROFILE=core         # only what you need (profiles below)
make ci                      # same, headless: returns when everything is ready
make creds                   # URLs and generated passwords
make argocd-ui               # Argo CD UI at http://localhost:8081
```
`make up` only ever talks to the kube context `kind-shiftify`. Re-running it is safe.

### Argo CD
Argo CD deploys the platform from this repo on **GitHub**, on kind exactly as on AKS (SPEC decision 3): `make up` installs Argo CD with Helm and one root app ([`charts/apps`](charts/apps)), which creates one Argo CD app per component and syncs them in waves. Tilt then only runs the services you load, and waits for the platform under the old resource names.

By default Argo CD follows `main`. **To test an infra change on kind, push your branch** and point Argo CD at it:
```sh
git push -u origin my-branch
make up ARGO_REVISION=my-branch       # Argo CD picks up new pushes within a minute
```
Local edits that aren't pushed have no effect. Argo CD also undoes `kubectl edit` on what it manages (self-heal); change the files instead.

### Profiles
| Profile | Groups | Contents |
|---|---|---|
| `core` | cluster, postgres, identity, edge, mail, dev | Sealed Secrets, metrics-server, CNPG, shared Postgres servers, Keycloak + realm, Envoy Gateway + rate limit + echo, Mailpit, template test databases |
| `events` | cluster, postgres, events | Sealed Secrets, metrics-server, CNPG, shared Postgres servers, Strimzi, Kafka, Kafka Connect (Debezium), Apicurio |
| `all` (default) | everything | |

Combine with `make up PROFILE="core events"` (same as `all`). The groups are the `group` of each app in [`charts/apps/values.yaml`](charts/apps/values.yaml). Switching to a smaller profile deletes the apps that drop out, with their data.

### Plugging in a service
Each service repo can ship its own `Tiltfile`; the platform loads it on request:
```sh
make up SERVICES="staff auth"          # or: tilt up -- --services=staff --services=auth
```
The service Tiltfile is found at `../services/<name>/Tiltfile` (`../bff`, `../web` for those), relative to this repo inside the `shiftify` workspace; override the root with `SHIFTIFY_ROOT`. Contract for a service Tiltfile:
- deploy into namespace `shiftify-dev`, label its resources with the service name;
- declare its database in its own chart (→ [Service database](#service-database)) and pass the rendered chart through `service_db()` from [`tilt/service_db.Tiltfile`](tilt/service_db.Tiltfile), which puts the steps in order. The service's own resource depends on `<service>-db-ready`;
- validate JWTs with **both** `spring.security.oauth2.resourceserver.jwt.jwk-set-uri: http://keycloak-service.platform.svc:8080/auth/realms/shiftify-dev/protocol/openid-connect/certs` and `issuer-uri: http://localhost/auth/realms/shiftify-dev`. Never use `issuer-uri` alone: inside a pod `localhost` is the pod itself, so OIDC discovery fails at startup. With both set, Spring fetches keys from the internal URL and uses `issuer-uri` only to check the `iss` claim. The organization is in the access token's `org_id` claim (a uuid; in dev both users have the same one);
- depend on platform resources by name: `services-db`, `keycloak`, `realm-shiftify-dev`, `kafka`, `kafka-connect`, `apicurio`, `gateway`, `gateway-ready`, `mailpit` (Kafka ones need the `events` profile). Each waits until Argo CD reports that part of the platform healthy;
- expose HTTP through an `HTTPRoute` on Gateway `platform/shiftify` with a JWT `SecurityPolicy` like [`envs/dev/echo`](envs/dev/echo). The exception is `web`: a static app on the public route `/`, since it must load before the user has a token. It has no database and no server side; it needs only the `core` profile.

### Service database
All services share the PostgreSQL server `services-db`; each has its own database and users. A new service needs no change in this repo:
1. **Copy** [`charts/service-db`](charts/service-db) into the service's chart: `templates/` (without `smoke-migration.yaml`), `files/credentials.sh` and the values. Set `service`. It contains:
   - the password Job, which creates the Secrets `<service>-db-app` and `<service>-db-debezium` (keys `username`, `password`) if they are missing;
   - the owner user `<service>`, the Debezium user `<service>_debezium` and the database `<service>`;
   - the publication, Debezium connector and 7-day outbox cleanup. A service without events sets `events: false` and leaves the Debezium lines out of its migration.
2. **Start the first Flyway migration** from [`files/V1__init.sql`](charts/service-db/files/V1__init.sql):
   - `REVOKE CONNECT ON DATABASE <service> FROM PUBLIC` and `GRANT CONNECT` to `<service>_debezium`. Without the `REVOKE`, every other service's user can connect; `make smoke` checks every database;
   - the `outbox` table, its index on `created_at`, and `GRANT SELECT` on it to `<service>_debezium`.
3. **Every tenant table needs `org_id`, a policy and both `ENABLE` and `FORCE ROW LEVEL SECURITY`.** The service connects as the table owner, and Postgres skips policies for owners unless they are forced. In each transaction the service sets the org: `SELECT set_config('app.org_id', '<org id>', true)`. Without it, queries return no rows. Don't put RLS on `outbox`: Debezium's re-read and the cleanup would silently see nothing.
4. **Connect** to `jdbc:postgresql://services-db-rw:5432/<service>` with `<service>-db-app`. Set Hikari's `maximum-pool-size` to **5** per pod. The owner user gets at most 20 connections over all pods, and a rolling update of 2 replicas runs 3 pods: 3 x 5 = 15, which leaves 5 for the cleanup job or a fourth pod. With larger pools the new pod can't connect and the rollout hangs. A service that scales past 3 replicas must raise `connections.owner` in its values and check that `max_connections` of `services-db` (200, planned for 8 services) still covers the sum.

**Rules**
- Never ask for `superuser`, `createrole`, `createdb` or `bypassrls`; only the Debezium user gets `replication`.
- Don't delete outbox rows right after publishing. They are what Debezium re-reads after a lost slot.
- When removing a service's connector for good, drop its replication slot, or it holds back WAL for everyone.

**Lost replication slot:** if a connector doesn't read while the services write more than 3 GB of WAL, Postgres drops its slot's data to protect the shared disk. Events then stop, although Connect still shows `RUNNING`; `make smoke` reports it. Run `scripts/cdc-reset.sh <service>-outbox`. Debezium re-sends the outbox rows of the last 7 days, so nothing in that window is lost and consumers see duplicates, which they handle idempotently (SPEC §12).

### In-cluster addresses
| What | Address |
|---|---|
| Kafka bootstrap | `kafka-kafka-bootstrap.platform:9092` (plain) |
| Kafka Connect REST | `connect-connect-api.platform:8083`, open to the Strimzi operator only (its NetworkPolicy). Declare connectors as `KafkaConnector` resources |
| Apicurio Registry | `apicurio-app-service.platform:8080/apis/registry/v3` |
| Keycloak | `keycloak-service.platform:8080/auth` (issuer in tokens: `http://localhost/auth/realms/shiftify-dev`) |
| Mailpit SMTP | `mailpit.platform:1025` |
| Service databases | `services-db-rw.shiftify-dev:5432`, database `<service>` |

## Smoke test
```sh
make smoke
```
Checks (skipped when the profile doesn't include the component): a service user connects to its own database and is refused on another's; every database on both servers admits only its own users; service users have no extra rights; row-level security applies to the owner user; a Kafka topic round-trips a message; the Debezium PostgreSQL plugin is loaded in Connect; an outbox row arrives on Kafka through Debezium and all replication slots are healthy (profile `all`); Apicurio stores a schema; Keycloak issues a token for `test` that contains `org_id`; `auth`'s client `auth-provisioner` gets a token and may read users and roles; Envoy answers `/echo` with 401 without/with a tampered token and 200 with a valid one; Mailpit answers at `/mail`. Exit code 0 means all passed.

By hand:
```sh
TOKEN=$(curl -s localhost/auth/realms/shiftify-dev/protocol/openid-connect/token \
  -d grant_type=password -d client_id=dev-cli -d username=test \
  --data-urlencode password="$(kubectl -n platform get secret realm-shiftify-dev-users -o jsonpath='{.data.test-password}' | base64 -d)" \
  | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
curl -i localhost/echo                                   # 401
curl -i -H "Authorization: Bearer $TOKEN" localhost/echo # 200
```

## Memory
```sh
make mem      # node total (docker stats) + per namespace and top pods (kubectl top)
```
Measured idle on WSL2 (details in [SPEC.md → Memory](SPEC.md#memory)):

| Profile | Node total | Bring-up |
|---|---|---|
| `core` | 2.8 GiB | ~4 min |
| `events` | 3.8 GiB | ~4 min |
| `all` | 7.5 GiB | ~12 min |

Plan for about 1 GiB more per Spring service you add.

## Teardown
```sh
make down                    # deletes the cluster and the registry; all data is gone
make down KEEP_REGISTRY=1    # keep the registry (and its image cache)
```
Stopping Tilt (Ctrl-C) leaves everything running; `tilt down` removes the services Tilt started. The platform belongs to Argo CD and stays until `make down`.

## Azure account
The cluster runs on a student subscription, and we move to the next teammate's when the credit runs out. To prepare yours:
```sh
make azure-setup    # prints what to do by hand, waits, then sets the account up (asks before changing anything)
make azure-check    # only reports whether the account is ready
```
It registers the Azure services we use, picks a region and node size within your vCPU quota, creates the storage for OpenTofu's state, adds a budget that emails you at 50%, 80% and 90% (`BUDGET`, default 100) and writes the settings to `.env.azure` (gitignored, no secrets). It doesn't create the cluster; `make aks-up` does (below).

**Costs:** the budget only warns. What stops costs is the student subscription's spending limit: when the credit runs out, Azure shuts everything down and never charges you. The script refuses to run if that limit is off.

## AKS (prod)
The prod cluster: 2 x `Standard_E2as_v4` (2 vCPUs, 16 GB) in one zone, Kubernetes 1.36, AKS free tier, with a static public IP and the hostname `shiftify-rso.<region>.cloudapp.azure.com`. OpenTofu code is in `tofu/` (modules in `tofu/modules`, the environment in `tofu/prod`). Its settings and state backend come from `.env.azure`, so nothing account-specific is in Git.
```sh
make aks-plan       # show what would change; changes nothing (saves the plan)
make aks-apply      # apply the saved plan (asks first)
make aks-up         # plan, ask, apply, then fetch kube context aks-shiftify (about 10 min)
make aks-stop       # stop the VMs; disks, IP and state stay. Run it whenever you're done
make aks-start      # start again and refresh the kube context (about 5 min)
make aks-status     # power state, nodes, hostname
make aks-down       # destroy the cluster: asks you to type its name. ALL DATA IS LOST
```
Scripts that use the cluster check that the kube context `aks-shiftify` points at this subscription's cluster, not at an old or a teammate's one. They add that context without making it the current one, so plain `kubectl` and Tilt keep targeting kind. **The kubeconfig then holds an admin key to prod: never share or commit it.** If it leaks, rotate it with `az aks rotate-certs -g shiftify-prod -n shiftify` (the cluster restarts for about 30 minutes and every old kubeconfig stops working), then run `make aks-start` to fetch the new one.

**Costs** (Dec 2026 prices): about **€6.70 a day running** (nodes €6.00, load balancer about €0.50, two public IPs €0.22) and about €0.25–0.75 a day stopped. Ephemeral OS disks cost nothing, and stop with the VMs. The platform's three Standard SSD data disks (Disk budget) cost about €0.05 a day together, also while stopped. The student credit lasts for roughly 13 running days, so **never leave the cluster running**.

**Upgrades: by hand only, never before a demo or grading.** An upgrade replaces each node with a new one, but the vCPU quota (4 per VM family) has no room for a third node, and AKS doesn't allow "one node down at a time" on our only (system) node pool. So shrink to one node first:
```sh
az aks nodepool scale   -g shiftify-prod --cluster-name shiftify -n system --node-count 1
az aks upgrade          -g shiftify-prod -n shiftify --kubernetes-version <new>   # adds 1 new node, then removes the old one
az aks nodepool scale   -g shiftify-prod --cluster-name shiftify -n system --node-count 2
```
Then set `kubernetes_version` in `tofu/prod/main.tf` to the new minor; `make aks-plan` must show no changes. Don't upgrade with `make aks-up`: it keeps two nodes and asks for a third. While only one node runs, at most 4 of the 6 pods with disks can run (SPEC → Disk budget); the others stay down until the second node is back. Node OS security updates install in place (`Unmanaged` channel), without an upgrade.

**Stop and start** re-create the node VMs (the OS disks are ephemeral): data disks reattach, images are pulled again, and node names change.

### Platform on AKS
```sh
make aks-start                 # if stopped
make aks-platform              # Argo CD + the platform from main; waits until every app is healthy (~15 min the first time)
make aks-key-backup FILE=~/shiftify-sealing-key.yaml   # once per new cluster: the Sealed Secrets key, for the team vault
make aks-admin                 # once per organization: its first admin (temporary password, changed at first login)
make aks-argocd-ui             # Argo CD UI at http://localhost:8081
make aks-stop                  # when you're done
```
Argo CD on AKS follows `main` (never a branch): what is merged is deployed within a minute. Debug on kind first (`make up ARGO_REVISION=<branch>`).

The public URL is `https://shiftify-rso.austriaeast.cloudapp.azure.com`, set only in [`clusters/aks/apps.yaml`](clusters/aks/apps.yaml). Behind it:
- `/auth`: Keycloak, realm `shiftify-prod` (no `dev-cli` client, no fixed users). Its admin console, admin API and the master realm answer 404 at the gateway. For admin work: `kubectl --context aks-shiftify -n platform port-forward svc/keycloak-service 8080`, then http://localhost:8080/auth/admin/ with the bootstrap admin from Secret `platform/keycloak-initial-admin`.
- Mailpit (the realm's mail server) has no route: `kubectl --context aks-shiftify -n platform port-forward svc/mailpit 8025`, then http://localhost:8025/mail/.
- Plain HTTP only redirects to HTTPS. `/api` and `/graphql` allow 20 requests per second per client IP, then 429.

**TLS:** cert-manager gets a Let's Encrypt certificate for the hostname. The Certificate in [`clusters/aks/gateway/tls.yaml`](clusters/aks/gateway/tls.yaml) names the issuer: `letsencrypt-staging` (browsers don't trust it; use it while testing) or `letsencrypt` (production, at most 5 certificates for the hostname a week). Change `issuerRef.name` in a PR; cert-manager replaces the certificate. Stop and start keep the certificate; `aks-down` + `aks-up` needs a new one.

**First admin:** prod has no fixed users. `make aks-admin` creates a new organization (a new `org_id`) and its admin: you type the email, the name and a temporary password (hidden). Keep the password in the team vault; Keycloak asks for a new one at the first login. Everyone else is invited by that admin through the app (`auth` sends the email; read it in Mailpit). The smoke test has its own organization and admin (`scripts/aks-admin.sh smoke aks`), whose password is only in Secret `platform/realm-shiftify-prod-smoke`.

### Sealed Secrets
Values that come from outside the cluster (e.g. an API key) go into Git as SealedSecrets, encrypted for one cluster's sealing key; database passwords and client secrets are generated in the cluster instead. Seal with [`kubeseal`](https://github.com/bitnami-labs/sealed-secrets#kubeseal):
```sh
kubectl create secret generic <name> -n <namespace> --from-literal=key=value --dry-run=client -o yaml \
  | kubeseal --context aks-shiftify --controller-namespace sealed-secrets -o yaml > <file>.yaml
```
The cluster has one sealing key and never renews it, so one backup stays complete. **Without it, no SealedSecret in Git can be decrypted on a new cluster.** After every new cluster run `make aks-key-backup FILE=<path outside any repo>`, put the file in the team vault and delete your copy. The script never prints the key and refuses paths inside a git repo. On a new cluster restore it **before** `make aks-platform`: `make aks-key-restore FILE=<file>`. If the controller already made its own key, the script says so; back up again then.

### Switching accounts
Before the credit runs out, back up what can't be regenerated: the sealing key (already in the vault) and data you want to keep. Run `make aks-down` on the old account. The teammate then runs:
```sh
make azure-setup                    # new .env.azure and state storage in their subscription
make aks-up
make aks-key-restore FILE=<sealing key from the vault>
make aks-platform
make aks-admin                      # the admins again: users and data don't move with the cluster
```
Each account has its own state, so nothing is copied between them. The hostname is free again once the old IP is deleted; in another region it changes, and so must `publicUrl` in `clusters/aks/apps.yaml` (`make aks-platform` refuses to run until it matches).

## Layout
```
Makefile, Tiltfile, versions.env      entry points and pinned versions
clusters/<cluster>/apps.yaml          root app values: environment, public URL (the only place it is set)
clusters/kind/                        kind config + kind-only overrides (NodePort gateway, Mailpit route, metrics-server)
clusters/aks/                         AKS overrides (load balancer, HTTPS, blocked admin paths, cert-manager)
tofu/modules/, tofu/prod/             OpenTofu: AKS cluster and public IP for prod
platform/<component>/                 cluster-agnostic base: chart values or kustomize manifests
charts/apps/                          root Argo CD app: one Application per component, with versions and sync waves
charts/realm/                         the environment's realm (keycloak-config-cli) and its generated secrets
charts/service-db/                    template for a service's database, copied into each service's chart
tilt/service_db.Tiltfile              orders those database objects under Tilt
envs/dev/                             the dev environment: namespace, services-db, realm values, echo + JWT policy
envs/prod/                            the prod environment on AKS: namespace, services-db, realm values
scripts/                              cluster, argocd, down, smoke, mem, creds, cdc-reset, azure-setup, aks, aks-admin, sealing-key
```

## Configuration
| Variable | Purpose | Default |
|---|---|---|
| `PROFILE` | profiles to start (`core`, `events`, `all`) | `all` |
| `ARGO_REVISION` | infra branch, tag or commit Argo CD deploys (must be pushed) | `main` |
| `SERVICES` | service Tiltfiles to load | — |
| `SHIFTIFY_ROOT` | where service repos live | `..` |
| `KEEP_REGISTRY` | `make down` keeps the registry | `0` |
| `BASE_URL` | smoke test edge URL | `http://localhost` |

Generated credentials (never in Git): `keycloak-initial-admin` (Keycloak operator), `<name>-db-app` and `<service>-db-debezium` (password Jobs in the cluster), `realm-shiftify-dev-users`, `realm-shiftify-dev-clients` and its copy `shiftify-dev/auth-provisioner` for `auth` (the realm chart's secrets Job), `argocd-initial-admin-secret` (Argo CD). They change on every new cluster; `make creds` prints them.

## Versions
| Component | Version | Pinned in |
|---|---|---|
| Kubernetes (kind node) | 1.36.4 (digest) | `versions.env` |
| local registry | registry 3.1.3 | `versions.env` |
| CloudNativePG | chart 0.29.2 / operator 1.30.2 | `versions.env` |
| PostgreSQL | 18.7 (`minimal-trixie`) | `platform/postgres/image-catalog.yaml`, `charts/service-db/values.yaml` (Jobs) |
| curl (password Jobs) | 8.23.0 | `charts/service-db/values.yaml`, `platform/platform-db/credentials.yaml` |
| Strimzi | 1.3.1 | `versions.env` |
| Kafka | 4.3.2 (KRaft) | `platform/kafka/*.yaml`, Connect Dockerfile |
| Debezium PostgreSQL connector | 3.7.1.Final (sha256) | `platform/kafka-connect-image/Dockerfile` |
| Apicurio Registry + operator | 3.3.6 | `versions.env` → vendored by `scripts/vendor.sh` into `platform/apicurio-operator/upstream/` |
| Keycloak + operator | 26.8.2 | `versions.env` → vendored by `scripts/vendor.sh` into `platform/keycloak-operator/upstream/` |
| keycloak-config-cli | 6.6.0 (for Keycloak 26.8) | `envs/dev/realm/realm-job.yaml` |
| Envoy Gateway | 1.10.1 | `versions.env` |
| Mailpit | 1.34.1 | `platform/mailpit/mailpit.yaml` |
| metrics-server | chart 3.14.0 / 0.9.0 | `versions.env` |
| echo-server | 0.9.2 | `envs/dev/echo/echo.yaml` |

Bump a version in one PR per component and run `make down ci smoke`. For Keycloak or Apicurio, change `versions.env`, run `scripts/vendor.sh` and review the diff; bump keycloak-config-cli together with Keycloak.

## Troubleshooting
| Symptom | Fix |
|---|---|
| `kube context is ..., expected 'kind-shiftify'` | `make cluster` (or `kubectl config use-context kind-shiftify`) |
| `make cluster`: port 80 already in use | stop whatever listens on 80 (`sudo ss -ltnp 'sport = :80'`), or change `hostPort` in `clusters/kind/cluster.yaml` and use `BASE_URL=http://localhost:<port>` |
| Pods `Pending`, `OOMKilled`, or the node very slow | not enough memory for the profile: raise the WSL2/Docker limit or use `PROFILE=core` / `PROFILE=events` |
| `too many open files` / pods crash on start | raise inotify limits: `sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288` |
| Keycloak login page says "HTTPS required" | use `http://localhost`, not the machine's IP |
| A platform part doesn't come up | `make argocd-ui`: the app's events and logs. Commits must be pushed, and `ARGO_REVISION` must name that branch |
| `realm-shiftify-dev` Job failing | it waits for Keycloak; see the `realm` app in the Argo CD UI. It runs again on every change of `charts/realm` or `envs/dev/realm.yaml` |
| Envoy returns 500/`Jwks remote fetch is failed` | Keycloak not ready yet or the realm Job hasn't run; wait and retry |
| A service's events stop, connector shows `RUNNING` | its replication slot may be lost: `make smoke` reports it, `scripts/cdc-reset.sh <service>-outbox` recovers it |
| Docker Hub `toomanyrequests` | `docker login` (pull rate limits apply to anonymous pulls) |
| Start over | `make down && make up` |

## License
[Apache-2.0](LICENSE)
