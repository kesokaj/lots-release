# Lots public release operator Makefile (kesokaj/lots-release).
# Configuration precedence: CLI env vars > config.env > stack.env > versions.env.
# Copy config.env.example to config.env for per-instance settings and secrets.

MAKEFLAGS += --no-print-directory

# GNU make 3.81 (macOS default) ignores .SHELLFLAGS, so recipes would run
# without -euo pipefail. Require GNU make 3.82 or later.
MIN_MAKE_VERSION := 3.82
ifneq ($(filter-out $(MIN_MAKE_VERSION)%,$(filter 1.% 2.% 3.%,$(MAKE_VERSION))),)
$(error Lots needs GNU make $(MIN_MAKE_VERSION) or later. On macOS: brew install make, then run gmake)
endif

SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
.NOTPARALLEL:

# Secrets in scripts/lib.sh belong in config.env, never on the make command line.
SECRET_SETTINGS := COOKIE_SECRET OAUTH_CLIENT_SECRET IMAGE_PULL_PASSWORD CLOUDFLARE_API_TOKEN KUBE_GATEWAY_TOKEN LOTS_UPDATER_TOKEN UPDATE_BUNDLE_SIGNING_KEY_FILE GHCR_TOKEN
$(foreach name,$(SECRET_SETTINGS),$(if $(filter command line,$(origin $(name))),$(error $(name) is a secret: set it in config.env, not on the make command line)))

.PHONY: help \
	k8s-install-cp control-plane-install control-plane-uninstall install-session-image install-session-addons build-golden-image \
	substrate-install substrate-uninstall taskd-install taskd-uninstall \
	broker-gateway-install broker-gateway-uninstall broker-install broker-uninstall \
	stack-install stack-uninstall status backup-drill

# make help prints each target with the text after its ##.
help: ## List the targets
	@pattern='^([a-z0-9-]+):.* ## (.+)$$'; \
	while IFS= read -r line; do \
	  if [[ "$$line" =~ $$pattern ]]; then printf '  %-25s %s\n' "$${BASH_REMATCH[1]}" "$${BASH_REMATCH[2]}"; fi; \
	done <"$(firstword $(MAKEFILE_LIST))"

k8s-install-cp: ## Install the Lots control plane into any Kubernetes v1.37+ cluster and seed CP Zot golden images (CP_CONTEXT, PLATFORM_FLAGS optional)
	scripts/platform.sh install-cp $(PLATFORM_FLAGS)

control-plane-install: ## Alias for k8s-install-cp (installs the full control plane into CP_CONTEXT)
	scripts/platform.sh install-control-plane $(PLATFORM_FLAGS)

control-plane-uninstall: ## Remove the control plane from CP_CONTEXT
	scripts/platform.sh uninstall-control-plane

install-session-image: ## Seed golden session-base and build/push local addons into in-cluster CP Zot (SESSION_IMAGE_FLAGS optional)
	scripts/platform.sh install-session-image $(SESSION_IMAGE_FLAGS)

install-session-addons: ## Build and push local proprietary Chrome and claude/agy addons into in-cluster CP Zot (SESSION_IMAGE_FLAGS optional)
	scripts/platform.sh install-session-image --addons-only $(SESSION_IMAGE_FLAGS)

build-golden-image: ## Build a custom golden Dockerfile and push it into in-cluster CP Zot (GOLDEN_IMAGE_FLAGS="--repo golden/<name> ...")
	scripts/platform.sh build-golden-image $(GOLDEN_IMAGE_FLAGS)

substrate-install: ## Install Agent Substrate on a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh install-substrate "$(or $(BROKER_ID),local)"

substrate-uninstall: ## Remove Agent Substrate from a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh uninstall-substrate "$(or $(BROKER_ID),local)"

taskd-install: ## Install Lots taskd on a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh install-taskd "$(or $(BROKER_ID),local)"

taskd-uninstall: ## Remove Lots taskd from a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh uninstall-taskd "$(or $(BROKER_ID),local)"

broker-gateway-install: ## Install broker-gateway on a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh install-broker-gateway "$(or $(BROKER_ID),local)"

broker-gateway-uninstall: ## Remove broker-gateway from a broker cluster (BROKER_ID defaults to local)
	scripts/platform.sh uninstall-broker-gateway "$(or $(BROKER_ID),local)"

broker-install: ## Install and register a sandbox broker cluster (BROKER_ID=broker-1 BROKER_CONTEXT=...)
	scripts/platform.sh install-broker "$(or $(BROKER_ID),broker-1)"

broker-uninstall: ## Unregister and remove a sandbox broker cluster (BROKER_ID=broker-1)
	scripts/platform.sh uninstall-broker "$(or $(BROKER_ID),broker-1)"

stack-install: ## Install the combined single-cluster stack (control plane + colocated broker)
	scripts/platform.sh install-local $(PLATFORM_FLAGS)

stack-uninstall: ## Remove all registered sandbox brokers, the control plane, and local platform state
	scripts/platform.sh uninstall-all

status: ## Show control-plane pods, URLs, and registered sandbox brokers
	scripts/platform.sh status

backup-drill: ## Run PostgreSQL restore or SeaweedFS backup drills (DRILL=pg-restore-drill|seaweedfs-backup|seaweedfs-verify, BACKUP_FLAGS optional)
	scripts/backup-drill.sh "$(or $(DRILL),pg-restore-drill)" $(BACKUP_FLAGS)
