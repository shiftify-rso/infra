# Local dev cluster (kind + Argo CD + Tilt) and prod AKS. See README.md.
#   make up                  cluster + platform (Argo CD), Tilt UI at http://localhost:10350
#   make up PROFILE=core     only part of the platform (core | events | all)
#   make up SERVICES="staff auth"   also load those repos' Tiltfiles
#   make up ARGO_REVISION=my-branch  platform from a pushed infra branch (default main)
PROFILE  ?= all
SERVICES ?=
TILT_ARGS = $(foreach p,$(PROFILE),--profile=$(p)) $(foreach s,$(SERVICES),--services=$(s))
export PROFILE ARGO_REVISION

.PHONY: help cluster platform argocd-ui up ci smoke mem creds down azure-setup azure-check aks-plan aks-apply aks-up aks-stop aks-start aks-down aks-status aks-platform aks-argocd-ui aks-admin aks-key-backup aks-key-restore

help:
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

cluster: ## create the kind cluster + local registry (idempotent)
	@scripts/cluster.sh

platform: cluster ## Argo CD + the platform on kind (returns at once; Argo CD keeps syncing)
	@scripts/argocd.sh install kind

argocd-ui: ## Argo CD UI on kind at http://localhost:8081
	@scripts/argocd.sh ui kind

up: platform ## cluster + platform, interactive (Tilt UI on :10350)
	tilt up -- $(TILT_ARGS)

ci: platform ## cluster + platform, headless; exits when everything is ready
	@scripts/argocd.sh wait kind
	tilt ci --timeout 30m -- $(TILT_ARGS)

smoke: ## run the smoke test against the running cluster
	@scripts/smoke.sh

mem: ## measure memory of the running cluster
	@scripts/mem.sh

creds: ## print local URLs and generated credentials
	@scripts/creds.sh

down: ## delete the cluster and the registry (all data is lost)
	@scripts/down.sh

azure-setup: ## prepare your Azure student account (instructions first, then setup)
	@scripts/azure-setup.sh

azure-check: ## report whether your Azure account is ready; changes nothing
	@scripts/azure-setup.sh --check

aks-plan: ## prod AKS: show what aks-up would change (saves the plan; changes nothing)
	@scripts/aks.sh plan

aks-apply: ## prod AKS: apply the plan saved by aks-plan (asks first)
	@scripts/aks.sh apply

aks-up: ## prod AKS: create or update the cluster (shows the plan and asks first)
	@scripts/aks.sh up

aks-stop: ## prod AKS: stop the cluster; run it whenever you are done
	@scripts/aks.sh stop

aks-start: ## prod AKS: start the stopped cluster and fetch its kube context
	@scripts/aks.sh start

aks-down: ## prod AKS: destroy the cluster (asks; ALL DATA IS LOST)
	@scripts/aks.sh down

aks-status: ## prod AKS: power state, nodes and hostname
	@scripts/aks.sh status

aks-platform: ## prod AKS: install Argo CD and sync the platform from main (waits until healthy)
	@scripts/argocd.sh install aks
	@scripts/argocd.sh wait aks

aks-argocd-ui: ## prod AKS: Argo CD UI at http://localhost:8081 (port-forward)
	@scripts/argocd.sh ui aks

aks-admin: ## prod AKS: new organization and its first admin (asks for email, name, temporary password)
	@scripts/aks-admin.sh admin aks

aks-key-backup: ## prod AKS: save the Sealed Secrets key to FILE (outside the repo; for the vault)
	@scripts/sealing-key.sh backup aks "$(FILE)"

aks-key-restore: ## prod AKS: restore the Sealed Secrets key from FILE into a new cluster, before aks-platform
	@scripts/sealing-key.sh restore aks "$(FILE)"
