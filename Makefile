# Makefile for WORKSPACE-GATEWAY
#
# Quality gates: lint, type-check, test, check, check-push.
# Dev lifecycle: compose ops run directly from Makefile (INCIDENT-2026-07-07:
#   nesting podman-compose build/up inside ansible.builtin.command swallowed
#   all stdout, making builds + health-probe loops look like an indefinite
#   freeze). res/scripts/lifecycle/gateway-apply.sh handles health checks, init SQL and
#   model sync; res/scripts/lifecycle/gateway-systemd.sh handles systemd units.
# Pattern follows WORKSPACE-PORTAL (INCIDENT-2026-05-08).

SHELL := /bin/bash
SCRIPT_BASH := bash
.DEFAULT_GOAL := help

# Repo root from this Makefile's own path, not `git rev-parse`: root/sudo
# hits safe.directory, and a $(shell) probe runs through SHELL, which
# fails closed for root under the guard and yields an empty root.
_CONSUMER_MK := $(abspath $(lastword $(MAKEFILE_LIST)))
REPO_ROOT := $(patsubst %/,%,$(dir $(_CONSUMER_MK)))
CI_DIR := /opt/workspace-ci
CI_BOOT_BIN := $(CI_DIR)/.boot-linux/bin
COMPOSE_FILE := $(REPO_ROOT)/res/docker/docker-compose.yml
VENV_BIN := $(REPO_ROOT)/.venv/bin
COMPOSE_CMD := $(VENV_BIN)/podman-compose -f $(COMPOSE_FILE)
# Fail fast: cap podman-compose's internal HTTP timeout at 10s (default 60s
# causes indefinite hangs when containers fail to start - see podman #10922).
export COMPOSE_HTTP_TIMEOUT := 10
# Containment: uv-managed interpreters live inside CI's boot dir, never in
# $HOME/.local/share/uv/python (no unsanctioned HOME/system resources)
export UV_PYTHON_INSTALL_DIR := $(CI_DIR)/.boot-linux/python
GW_APPLY := $(SCRIPT_BASH) $(REPO_ROOT)/res/scripts/lifecycle/gateway-apply.sh
GW_SYSTEMD := $(SCRIPT_BASH) $(REPO_ROOT)/res/scripts/lifecycle/gateway-systemd.sh
# Recipes that talk to the live stack need the project secrets in scope.
LOAD_ENV := if [ -f .env ]; then set -a; source .env; set +a; fi;

# Node.js / Playwright for browser-based Grafana panel rendering tests.
# Force-set (not ?=) so git hooks / CI get correct paths even when the
# calling environment has different values (e.g. Tabby's NODE_PATH).
WORKSPACE_ROOT := $(abspath $(REPO_ROOT)/../..)
NODE_BIN := $(WORKSPACE_ROOT)/.boot-linux/bin/node
NODE_PATH := $(WORKSPACE_ROOT)/node_modules
PLAYWRIGHT_BROWSERS_PATH := $(WORKSPACE_ROOT)/.boot-linux/playwright-browsers
BUN ?= $(HOME)/.bun/bin/bun
BUN_PLUGIN_DIR := $(REPO_ROOT)/res/opencode-plugin
# CI should override BUN with the workspace-booted Bun path. The local default
# matches the existing OpenCode Bun installation on the development VM.
export NODE_BIN
export NODE_PATH
export PLAYWRIGHT_BROWSERS_PATH

export PATH := $(CI_BOOT_BIN):$(VENV_BIN):$(PATH)
export PODMAN_PATH := $(CI_BOOT_BIN)/podman

-include $(CI_DIR)/lib/makefile_contract.mk

# =============================================================================
# Help
# =============================================================================
.PHONY: help
help: ## Show this help
	$(SCRIPT_BASH) scripts/make-help.sh $(MAKEFILE_LIST)

# =============================================================================
# Setup / Install
# =============================================================================
.PHONY: preflight bootstrap-podman setup install install-ci install-deps plugin-install install-hooks sync init init-check

preflight: ## Verify environment
	test -d "$(CI_DIR)" || { echo "ERROR: CI directory not found at $(CI_DIR)" >&2; exit 1; }
	test -f "$(CI_DIR)/scripts/reinstall-hooks" || { echo "ERROR: reinstall-hooks missing" >&2; exit 1; }
	command -v podman 1>&2 || { echo "ERROR: podman not on PATH" >&2; exit 1; }
	test -f "$(VENV_BIN)/podman-compose" || { echo "ERROR: run 'make install' first" >&2; exit 1; }
	echo "Preflight OK"

bootstrap-podman: ## Install podman binaries if not on PATH
	command -v podman 1>&2 || { \
		echo "=== Bootstrapping podman ==="; \
		bash $(CI_DIR)/scripts/bootstrap-podman; \
	}

setup: bootstrap-podman ## Create .venv with podman-compose
	echo "=== Creating .venv ==="
	if [ ! -d .venv ]; then uv venv .venv; else echo "  .venv already exists"; fi
	uv pip install --python .venv podman-compose jinja2
	echo "=== Setup complete ==="
	_podman="$$(command -v podman)" || _podman="NOT FOUND"; echo "  podman: $$_podman"
	echo "  podman-compose: $(VENV_BIN)/podman-compose"

install: setup install-hooks ## Full install: podman + .venv + hooks + images
	$(MAKE) _compose-build
	echo "=== Install complete ==="
	echo "Run 'make gw-start' to start the gateway stack."

install-ci: install-deps ## CI install: deps only, no hooks
install-deps: setup plugin-install ## Install project dependencies

plugin-install: ## Install the gateway-owned Bun plugin dependencies from the frozen lockfile
	test -x "$(BUN)" || { echo "ERROR: Bun not found at $(BUN); install the pinned workspace Bun runtime or set BUN=/path/to/bun" >&2; exit 1; }
	$(BUN) install --cwd "$(BUN_PLUGIN_DIR)" --frozen-lockfile

install-hooks: ## (Re)generate native git hooks (root on locked repos; preserves the +i invariant)
	$(SCRIPT_BASH) $(CI_DIR)/scripts/reinstall-hooks

sync: install-deps install-hooks ## Sync deps + reinstall hooks

init: ## Check system dependencies and print install instructions if missing
	bash $(CI_DIR)/scripts/install-system-deps --print

init-check: ## Check system dependencies (report only, fail if any missing)
	bash $(CI_DIR)/scripts/install-system-deps --check

# =============================================================================
# Gateway Lifecycle
# =============================================================================
# Compose operations (build/up/down) run directly from Makefile targets so
# output streams live to the terminal. The stack is owned by the systemd user
# unit gateway-compose (Boot Persistence below): start/stop/restart go through
# systemctl so an unmanaged compose stack never fights the unit's
# restart ownership. Ansible handles health checks, ClickHouse init SQL, and
# model sync.
# =============================================================================

.PHONY: _compose-build _compose-down

_compose-build:
	echo "=== Building container images ==="
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh build

_compose-down:
	echo "=== Stopping gateway stack ==="
	-$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh down

.PHONY: gw-build gw-start gw-stop gw-restart gw-update gw-verify gw-status gw-logs gw-shell \
        gw-restart-service gw-recreate-service gw-reload-plugins gw-restart-grafana gw-update-dictionaries gw-crunch-usefulness gw-backup gw-backup-status gw-install-timers gw-install-crunch-timer \
        gw-sync-model-registry gw-recalc-costs gw-sync-providers gw-verify-pricing gw-fix-model-attribution gw-check-model-attribution gw-backfill-ttft-reasoning gw-backfill-buffered gw-backfill-moderation-purpose gw-backfill-benchmark-purpose gw-backfill-utility-purpose gw-backfill-provider-refused gw-build-session-facts gw-fit-score-model gw-refit-score gw-recrunch-signals gw-backfill-migrated-ttft \
        gw-healthcheck gw-healthcheck-probe

# Internal: apply desired runtime state (routes, ClickHouse schema, provider
# catalog) to the running stack. Never restarts containers. Every lifecycle
# target below ends with it, so a config change only needs to run once.
_gw-apply:
	$(LOAD_ENV) \
	$(GW_APPLY) start
	$(MAKE) -s gw-reload-plugins

gw-update-dictionaries: ## Refresh vendored profanity/VADER dictionaries from upstream
	$(SCRIPT_BASH) res/scripts/telemetry/update-dictionaries.sh

gw-sync-model-registry: ## Sync model-registry.yaml + provider local flags into ClickHouse model_registry
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/sync-model-registry.sh

gw-crunch-usefulness: ## Run the rejection-language cruncher now (DAYS=N window, REBUILD=1 for clean recompute, SINCE='ts' to resume)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/crunch-usefulness.sh $(if $(DAYS),--days $(DAYS)) $(if $(REBUILD),--rebuild) $(if $(SINCE),--since '$(SINCE)')

gw-backup: ## Run the ClickHouse nightly backup now (copy, verify, rotate; settings from GW_BACKUP_* in .env)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-ch-backup.sh

gw-backup-status: ## Show the ClickHouse backup destination, filesystem, retention, and archives
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-backup-status.sh

.PHONY: gw-backup-restore-test
gw-backup-restore-test: ## Restore one ws-backup archive into a throwaway ClickHouse and check it (NAME=gw-YYYY-MM-DD, default newest)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-backup-restore-test.sh $(NAME)

gw-fix-model-attribution: ## Repair model identity across request_log/usage_log/billing_ledger (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/cost/fix-model-attribution.sh $(if $(APPLY),--apply)

gw-check-model-attribution: ## Read-only guard: fail if telemetry model attribution has drifted
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/cost/fix-model-attribution.sh --check

gw-backfill-ttft-reasoning: ## Repair Anthropic thinking-stream ttft_content_ms in usage_log (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/backfill-ttft-reasoning.sh $(if $(APPLY),--apply)

gw-backfill-buffered: ## Classify historical single-burst SSE rows in usage_log (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/buffered.sh $(if $(APPLY),--apply)

gw-backfill-moderation-purpose: ## Tag historical moderation/classification rows purpose=moderation (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/moderation-purpose.sh $(if $(APPLY),--apply)

gw-backfill-benchmark-purpose: ## Tag historical benchmark/classifier rows purpose=benchmark + drop their signals (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/benchmark-purpose.sh $(if $(APPLY),--apply)

gw-backfill-utility-purpose: ## Tag historical title-generator rows purpose=utility + drop their signals (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/utility-purpose.sh $(if $(APPLY),--apply)

gw-backfill-provider-refused: ## Mark historical opencode content-filter refusals in usage_log (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/provider-refused.sh $(if $(APPLY),--apply)

gw-build-session-facts: ## Rebuild session_model_facts for the retention-anchored score (shadow + atomic swap, idempotent)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/build-session-facts.sh

gw-fit-score-model: ## RETIRED retention fit (kept for audit trail; headline quality risk is computed in SQL, not from these weights)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/fit-score-model.sh

gw-refit-score: ## Refresh score data: converge purpose tags + rebuild session facts (weekly timer runs the same wrapper)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/refit-score.sh

gw-recrunch-signals: ## Recompute request_signals over the full retained range in place (no DROP), then rebuild facts; idempotent, run after matcher changes
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/crunch-usefulness.sh --days 400 && \
	$(SCRIPT_BASH) res/scripts/telemetry/build-session-facts.sh

gw-backfill-migrated-ttft: ## Repair ttft_content_ms for opencode-migrated rows from opencode.db parts (idempotent; dry-run unless APPLY=1)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/backfill/backfill-migrated-ttft.sh $(if $(APPLY),--apply)

gw-recalc-costs: ## Recalculate historical cost (dry-run unless APPLY=1; LIMIT=N default 100, DAYS=N, SOURCE=list, MODEL=a,b)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/cost/recalc-costs.sh \
		$(if $(APPLY),--apply) $(if $(LIMIT),--limit $(LIMIT)) \
		$(if $(DAYS),--days $(DAYS)) $(if $(SOURCE),--source $(SOURCE)) \
		$(if $(MODEL),--model $(MODEL)) \
		$(if $(ALL),--all --confirm-all)

gw-install-timers: ## (Re)render + enable the gateway maintenance timers (cruncher, ClickHouse backup, model-attribution check, stack healthcheck, provider-sync)
	$(GW_SYSTEMD) timers
	echo "=== Maintenance timers registered: gateway-usefulness-crunch.timer, gateway-ch-backup.timer, gateway-model-attribution-check.timer, gateway-compose-healthcheck.timer, gateway-provider-sync.timer ==="

gw-install-crunch-timer: gw-install-timers ## Deprecated alias for gw-install-timers

gw-build: _compose-build ## Build container images

gw-start: ## Start the stack via systemd (installs the boot unit on first run), then apply routes/schema/catalog
	$(GW_SYSTEMD) deploy && $(GW_SYSTEMD) start
	$(MAKE) -s _gw-apply

# ─────────────────────────────────────────────────────────────────────────────
# DANGER  -  AGENTS: NEVER RUN `make gw-stop`.
# gw-stop halts the gateway systemd unit WITHOUT restarting it. The gateway is
# the LLM data plane for EVERY agent on this network  -  stopping it kills the
# underlying LLM service and takes all connected agents down with it.
# Automation/agents must use `make gw-restart` (safe: stop + start + health).
# Human operators must explicitly opt in: `make gw-stop CONFIRM=1`.
# ─────────────────────────────────────────────────────────────────────────────
.PHONY: gw-stop
gw-stop: ## DANGER: stops gateway with NO restart (kills LLM service for ALL agents). Requires `make gw-stop CONFIRM=1`
	if [[ "$(CONFIRM)" == "1" ]]; then \
		$(GW_SYSTEMD) stop; \
	else \
		echo "REFUSED: gw-stop halts the gateway for the ENTIRE network without restarting it."; \
		echo "Pass CONFIRM=1 to actually stop the service without restarting (make gw-stop CONFIRM=1),"; \
		echo "or use the safe make gw-restart pathway!"; \
		exit 1; \
	fi

gw-restart: ## Restart the stack via systemd (recreates all containers), then apply routes/schema/catalog
	$(GW_SYSTEMD) restart
	$(MAKE) -s _gw-apply

gw-update: ## Build images, redeploy changed services, then apply routes/schema/catalog
	$(MAKE) gw-build
	$(GW_SYSTEMD) deploy && $(GW_SYSTEMD) restart
	$(MAKE) -s _gw-apply

gw-restart-service: ## Restart one existing service without recreating it
	test -n "$(SVC)" || { echo "ERROR: SVC required. Usage: make gw-restart-service SVC=grafana" >&2; exit 1; }
	echo "=== Restarting existing service: $(SVC) ==="
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh restart-service "$(SVC)"
	echo "=== $(SVC) restarted ==="

gw-reload-plugins: ## Hot-reload APISIX when plugins/custom/*.lua changed (FORCE=1 to always)
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh reload-plugins $(if $(FORCE),--force)

gw-recreate-service: ## Recreate one service from the current compose (applies network/config changes); SVC=grafana
	test -n "$(SVC)" || { echo "ERROR: SVC required. Usage: make gw-recreate-service SVC=grafana" >&2; exit 1; }
	echo "=== Recreating service from compose: $(SVC) ==="
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh recreate-service "$(SVC)"
	echo "=== $(SVC) recreated ==="

gw-restart-grafana: ## Restart Grafana, wait healthy, reload provisioning
	$(MAKE) gw-restart-service SVC=grafana
	echo "=== Waiting for Grafana health ==="
	$(LOAD_ENV) \
	for i in 1 2 3 4 5 6 7 8 9 10 15 20; do \
		if curl -sS -f --max-time 2 http://admin:$${GRAFANA_ADMIN_PASSWORD:?GRAFANA_ADMIN_PASSWORD not set (source .env)}@localhost:3030/api/health; then \
			curl -sS http://admin:$${GRAFANA_ADMIN_PASSWORD}@localhost:3030/api/health | uv run python scripts/grafana-health-version.py; break; \
		fi; \
		echo "  waiting... (attempt $$i/20)"; sleep 2; \
	done
	echo "=== Syncing dashboard defaults from JSON (90d / 5s) ==="
	bash res/scripts/telemetry/sync-grafana-dashboards.sh
	echo "=== Canonical dashboard URLs (use these; stale bookmarks may keep now-24h) ==="
	for uid in gateway-cost-usage gateway-ops-health gateway-cost-leaderboard gateway-model-experience gateway-model-performance; do \
		echo "  http://localhost:3030/d/$$uid?from=now-90d&to=now&refresh=5s"; \
	done
	echo "=== Grafana upgrade complete ==="

gw-verify: ## Health report: container/endpoint status + one request through the gateway
	$(LOAD_ENV) \
	$(GW_APPLY) status && $(GW_APPLY) sanity

gw-healthcheck: ## Probe the dev stack and recover if down (3 attempts / 5 min), then alert
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose-healthcheck.sh

gw-healthcheck-probe: ## Probe the dev stack once, no recovery (exit 1 when down)
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose-healthcheck.sh --probe

gw-status: ## Show gateway systemd + container status
	$(GW_SYSTEMD) status

gw-logs: ## Show the latest 200 gateway log lines (optional SVC=grafana)
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh logs $(SVC)

gw-shell: ## Exec into APISIX container shell
	podman exec -it gw-apisix /bin/bash

# =============================================================================
# ClickHouse Migrations
# =============================================================================

.PHONY: ch-migrate ch-migrate-status ch-migrate-force
ch-migrate: ## Apply pending ClickHouse schema migrations (golang-migrate via compose)
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh migrate-up

ch-migrate-status: ## Show ClickHouse schema migration status (golang-migrate version)
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh migrate-status

ch-migrate-force: ## Clear a dirty migration state and re-run: make ch-migrate-force V=7
	test -n "$(V)" || { echo "ERROR: V required. Usage: make ch-migrate-force V=7" >&2; exit 1; }
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh migrate-force "$(V)"
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh migrate-up

.PHONY: ch-provision
ch-provision: ## (Re)apply ClickHouse users/grants from .env (idempotent; also runs on fresh volumes)
	$(LOAD_ENV) \
	PODMAN_PATH=$${PODMAN_PATH:-/opt/workspace-ci/.boot-linux/bin/podman} \
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-compose.sh exec clickhouse -- bash /docker-entrypoint-initdb.d/00-provision.sh

.PHONY: etcd-auth-init
etcd-auth-init: ## Enable etcd RBAC: root + least-privilege apisix user (idempotent; dev + prod)
	if [ -f .env ]; then set -a; source .env; set +a; fi; \
	bash res/scripts/lifecycle/etcd-auth-init.sh; \
	if $$PODMAN_PATH ps --filter name=gw-prod-etcd --format '{{.Names}}' | grep -q gw-prod-etcd; then \
		( set -a; source .env.prod; set +a; \
		  ETCD_CONTAINER=gw-prod-etcd bash res/scripts/lifecycle/etcd-auth-init.sh ); \
	fi

.PHONY: gw-security-matrix
gw-security-matrix: ## Run the live lockdown verification matrix (tests/e2e/test_security_lockdown.sh)
	$(LOAD_ENV) \
	bash tests/e2e/test_security_lockdown.sh

# =============================================================================
# Model Sync
# =============================================================================

sync-models: gw-reload-plugins ## Trigger provider model sync on the gateway
	curl -sS -f --max-time 30 -X POST http://localhost:9080/gateway/providers/sync

gw-sync-providers: ## Refresh provider pricing + guard unpriced traffic (forward-fill; exits 1 on drift)
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/sync-providers.sh

gw-verify-pricing: ## Guard only: fail if recent priced-provider traffic resolved unknown
	$(LOAD_ENV) \
	$(SCRIPT_BASH) res/scripts/telemetry/sync-providers.sh --verify-only

.PHONY: setup-providers
setup-providers: gw-reload-plugins ## Install ALL gateway providers into opencode config (auth skipped by default; REQUIRE_AUTH=1 to prompt)
	bash $(REPO_ROOT)/res/scripts/access/opencode-provider-login.sh --all $(if $(REQUIRE_AUTH),--require-auth)

.PHONY: setup-anthropic-max
setup-anthropic-max: ## Wire client-side Claude Pro/Max into opencode (community auth plugin + ANTHROPIC_BASE_URL; gateway stays a dumb proxy)
	bash $(REPO_ROOT)/res/scripts/access/opencode-anthropic-max.sh $(if $(GATEWAY),--gateway $(GATEWAY))

# OpenBao-backed virtual key management
# =============================================================================
# Key Management
# =============================================================================
.PHONY: key issue-key list-keys revoke-key pool-key

key: ## Unified key CLI (ARGS='issue ...', 'list', 'show vgw-xxx', 'map vgw-xxx --pool kimi', 'revoke vgw-xxx', 'pool list')
	if [ -z "$(ARGS)" ]; then bash $(REPO_ROOT)/res/scripts/access/gateway-key.sh help; exit 0; fi
	bash $(REPO_ROOT)/res/scripts/access/gateway-key.sh $(ARGS)


issue-key: ## Issue a new virtual gateway key (use KEY_ID=, TENANT_ID=, USER_ID=, POOL=)
	bash $(REPO_ROOT)/res/scripts/access/issue-key.sh $(if $(KEY_ID),--key-id $(KEY_ID)) $(if $(TENANT_ID),--tenant $(TENANT_ID)) $(if $(USER_ID),--user $(USER_ID)) $(if $(UPSTREAM_KEY),--upstream-key $(UPSTREAM_KEY)) $(if $(POOL),--pool $(POOL))

pool-key: ## Manage upstream key pools (ARGS='create kimi', 'add kimi k1 sk-...', 'list', 'reset kimi')
	if [ -z "$(ARGS)" ]; then echo "ERROR: ARGS required. Usage: make pool-key ARGS='list'" >&2; exit 1; fi
	bash $(REPO_ROOT)/res/scripts/access/pool-key.sh $(ARGS)

list-keys: ## List all virtual gateway keys
	bash $(REPO_ROOT)/res/scripts/access/list-keys.sh

revoke-key: ## Revoke a virtual gateway key (KEY_ID=vgw-xxx required)
	if [ -z "$(KEY_ID)" ]; then echo "ERROR: KEY_ID required. Usage: make revoke-key KEY_ID=vgw-xxx" >&2; exit 1; fi
	bash $(REPO_ROOT)/res/scripts/access/revoke-key.sh $(KEY_ID)

# =============================================================================
# Quality Gates
# =============================================================================
.PHONY: check lint type-check plugin-type-check plugin-test test test-live check-push

lint: ## Lint shell scripts and validate YAML
	echo "=== Linting shell scripts ==="
	for f in $$(find . -name '*.sh' -not -path './.git/*' -not -path '*/node_modules/*'); do \
		echo "  checking $$f"; \
		bash -n "$$f" || { echo "FAIL: $$f"; exit 1; }; \
	done
	echo "=== Validating YAML ==="
	bash $(REPO_ROOT)/res/scripts/ci/validate-yaml.sh

type-check: ## Lua syntax check and TypeScript plugin contract check
	echo "=== Lua syntax check ==="
	$(SCRIPT_BASH) tests/lua/check_syntax.sh
	$(MAKE) plugin-type-check

plugin-type-check: ## Type-check the gateway-owned OpenCode plugin (Bun, or node tsc when Bun is absent)
	$(SCRIPT_BASH) res/scripts/ci/plugin-type-check.sh

plugin-test: ## Run gateway-owned OpenCode plugin Bun tests
	test -x "$(BUN)" || { echo "ERROR: Bun not found at $(BUN); install the pinned workspace Bun runtime or set BUN=/path/to/bun" >&2; exit 1; }
	$(BUN) test "$(BUN_PLUGIN_DIR)"

test: ## Run all test stages (excludes live upstream API tests)
	$(LOAD_ENV) \
	$(MAKE) plugin-test; \
	bash tests/run_all.sh

test-live: ## Run all tests including live upstream API tests (RUN_LIVE_API_TESTS=1)
	$(LOAD_ENV) \
	RUN_LIVE_API_TESTS=1 bash tests/run_all.sh

check: lint type-check test ## Run all quality gates
	echo "=== All checks passed ==="

check-push: check ## Pre-push gate: check + E2E if API key available
	if [ -n "$$OPENCODE_API_KEY" ]; then \
		echo "=== Running E2E tests ==="; \
		bash tests/e2e/run.sh; \
	else \
		echo "=== OPENCODE_API_KEY not set, skipping E2E ==="; \
	fi

# Boot persistence via systemd user unit + Ansible
# =============================================================================
# Boot Persistence
# =============================================================================
.PHONY: gw-undeploy gw-systemd-logs

gw-undeploy: ## Disable + remove gateway compose systemd unit
	$(GW_SYSTEMD) undeploy

gw-systemd-logs: ## Tail gateway systemd unit logs
	journalctl --user -u gateway-compose -f

# =============================================================================
# Production / staging stack (REQ-GATEWAY-CORE FR-5). Isolated project on
# offset ports; build + verify HERE before restarting dev onto new code.
# =============================================================================
.PHONY: gw-prod-build gw-prod-start gw-prod-stop gw-prod-redeploy gw-prod-verify gw-prod-status gw-prod-logs

gw-prod-build: ## Build production image localhost/workspace-gateway:0.1.0
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh build

gw-prod-start: ## Start prod stack on :9081 (etcd, openbao, clickhouse, vector, apisix) + seed routes
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh start

# DANGER  -  AGENTS: NEVER RUN `make gw-prod-stop` (see gw-stop above): halts the
# prod LLM data plane with NO restart and kills dependent agents network-wide.
# Use `make gw-prod-redeploy` (safe: stop + start + verify).
.PHONY: gw-prod-stop
gw-prod-stop: ## DANGER: stops prod gateway with NO restart (kills LLM service for dependents). Requires `make gw-prod-stop CONFIRM=1`
	if [[ "$(CONFIRM)" == "1" ]]; then \
		$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh stop; \
	else \
		echo "REFUSED: gw-prod-stop halts the prod gateway WITHOUT restarting it."; \
		echo "Pass CONFIRM=1 to actually stop the service without restarting (make gw-prod-stop CONFIRM=1),"; \
		echo "or use the safe make gw-prod-redeploy pathway!"; \
		exit 1; \
	fi

gw-prod-redeploy: ## Stop + start + verify prod stack
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh redeploy

gw-prod-verify: ## Health report: containers, root, provider sync, device flow, 401, routes
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh verify

gw-prod-status: ## Show prod stack status
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh status

gw-prod-logs: ## Tail prod apisix logs
	$(SCRIPT_BASH) res/scripts/lifecycle/gateway-prod.sh logs-api

# =============================================================================
# Cleanup
# =============================================================================
.PHONY: clean
clean: ## Remove build artifacts
	echo "No build artifacts to remove"
