# Local dev cluster (kind + Tilt). See README.md.
#   make up                  cluster + platform, Tilt UI at http://localhost:10350
#   make up PROFILE=core     only part of the platform (core | events | all)
#   make up SERVICES="staff auth"   also load those repos' Tiltfiles
PROFILE  ?= all
SERVICES ?=
TILT_ARGS = $(foreach p,$(PROFILE),--profile=$(p)) $(foreach s,$(SERVICES),--services=$(s))

.PHONY: help cluster up ci smoke mem creds down azure-setup azure-check

help:
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

cluster: ## create the kind cluster + local registry (idempotent)
	@scripts/cluster.sh

up: cluster ## cluster + platform, interactive (Tilt UI on :10350)
	tilt up -- $(TILT_ARGS)

ci: cluster ## cluster + platform, headless; exits when everything is ready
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
