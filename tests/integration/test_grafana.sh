#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# /proc/fd execution resolves to /proc; use the caller cwd (repo root).
if [ ! -f "$REPO_ROOT/res/scripts/lifecycle/gateway-compose.sh" ] && [ -f "$PWD/res/scripts/lifecycle/gateway-compose.sh" ]; then
    REPO_ROOT="$PWD"
fi

if [ -f "$REPO_ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    if ! source "$REPO_ROOT/.env"; then
        echo "[FAIL] could not source $REPO_ROOT/.env" >&2
        exit 1
    fi
    set +a
fi
# Grafana admin login uses the rotated secret (RUNBOOK-SECRETS / FR-10.1);
# never the public `admin` default.
GRAFANA_URL="http://localhost:3030"
GRAFANA_AUTH="admin:${GRAFANA_ADMIN_PASSWORD:?GRAFANA_ADMIN_PASSWORD not set (source repo .env)}"

pass=0
fail=0

record_pass() {
    echo "[PASS] $1"
    pass=$((pass + 1))
}

record_fail() {
    echo "[FAIL] $1"
    fail=$((fail + 1))
}

wait_for_url() {
    local url="$1"
    local name="$2"
    local max_attempts="${3:-30}"
    local attempt=0
    while [ "$attempt" -lt "$max_attempts" ]; do
        if curl -fsS -o /dev/null "$url"; then
            record_pass "$name is ready ($url)"
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 3
    done
    record_fail "$name not ready after $max_attempts attempts ($url)"
    return 1
}

echo "=== Grafana Integration Tests ==="
echo ""

# ── 1. Prometheus health ──────────────────────────────────────────────
# 9092 is only published on the test fixture; on the live stack Prometheus
# is checked in-container via the reviewed exec wrapper.

prom_ready() {
    if curl -fsS --max-time 3 "http://localhost:9092/-/healthy"; then
        return 0
    fi
    PODMAN_PATH="${PODMAN_PATH:?PODMAN_PATH must be set (the repo Makefile exports it)}" \
        bash "$REPO_ROOT/res/scripts/lifecycle/gateway-compose.sh" exec prometheus -- \
        wget -qO- --timeout=3 http://127.0.0.1:9090/-/healthy
}

prom_attempt=0
prom_ok=0
while [ "$prom_attempt" -lt 30 ]; do
    if prom_ready; then
        prom_ok=1
        break
    fi
    prom_attempt=$((prom_attempt + 1))
    sleep 3
done
if [ "$prom_ok" = "1" ]; then
    record_pass "Gateway Prometheus is healthy"
else
    record_fail "Gateway Prometheus not healthy (host 9092 or in-container)"
fi

# ── 2. Prometheus scraping APISIX ─────────────────────────────────────

PROM_TARGETS_RC=0
PROM_TARGETS=$(curl -sS --max-time 5 http://localhost:9092/api/v1/targets ) || PROM_TARGETS_RC=$?
PROM_TARGETS=${PROM_TARGETS:-}
if [ -z "$PROM_TARGETS" ]; then
    PROM_TARGETS="$(PODMAN_PATH="${PODMAN_PATH:?PODMAN_PATH must be set (the repo Makefile exports it)}" \
        bash "$REPO_ROOT/res/scripts/lifecycle/gateway-compose.sh" exec prometheus -- \
        wget -qO- --timeout=5 http://127.0.0.1:9090/api/v1/targets)" || PROM_TARGETS=""
fi
if [ -z "$PROM_TARGETS" ]; then
    record_fail "Prometheus targets API returned empty"
else
    APISIX_HEALTH_RC=0
    APISIX_HEALTH=$(echo "$PROM_TARGETS" | jq -r '[.data.activeTargets[] | select(.scrapePool == "gateway-apisix")][0].health // "not_found"' ) || { APISIX_HEALTH_RC=$?; APISIX_HEALTH="parse_error"; }

    if [ "$APISIX_HEALTH" = "up" ]; then
        record_pass "Prometheus is scraping APISIX (target up)"
    else
        record_fail "Prometheus APISIX target health: $APISIX_HEALTH"
    fi
fi

# ── 3. Grafana health ─────────────────────────────────────────────────

wait_for_url "http://localhost:3030/api/health" "Grafana on port 3030" 60

GRAFANA_VERSION_RC=0
GRAFANA_VERSION=$(curl -sS http://localhost:3030/api/health | jq -r '.version // "unknown"' ) || { GRAFANA_VERSION_RC=$?; GRAFANA_VERSION="unknown"; }
# Min version 12.4.0 (time-range pan/zoom GA). Use awk semver compare.
if awk -v a="$GRAFANA_VERSION" -v b="12.4.0" 'BEGIN{n=split(a,va,".");m=split(b,vb,".");for(i=1;i<=(n>m?n:m);i++){x=va[i]+0;y=vb[i]+0;if(x>y)exit 0;if(x<y)exit 1}exit 0}'; then
    record_pass "Grafana version >= 12.4.0 (got $GRAFANA_VERSION)"
else
    record_fail "Grafana version too old: expected >= 12.4.0, got $GRAFANA_VERSION"
fi

# ── 4. Grafana datasources provisioned ────────────────────────────────

DATASOURCES_RC=0
DATASOURCES=$(curl -sS -u "$GRAFANA_AUTH" "$GRAFANA_URL/api/datasources" ) || { DATASOURCES_RC=$?; DATASOURCES="[]"; }
DS_COUNT_RC=0
DS_COUNT=$(echo "$DATASOURCES" | jq 'length' ) || { DS_COUNT_RC=$?; DS_COUNT="0"; }

if [ "$DS_COUNT" = "3" ]; then
    record_pass "Grafana has 3 datasources provisioned"
else
    record_fail "Grafana datasource count: expected 3, got $DS_COUNT"
fi

DS_NAMES_RC=0
DS_NAMES=$(echo "$DATASOURCES" | jq -r '[.[].name] | sort | join(",")' ) || { DS_NAMES_RC=$?; DS_NAMES=""; }

if [ "$DS_NAMES" = "ClickHouse,ClickHouse (Prod),Prometheus" ]; then
    record_pass "Grafana has Prometheus, dev and prod ClickHouse datasources"
else
    record_fail "Grafana datasource names: expected ClickHouse,ClickHouse (Prod),Prometheus, got $DS_NAMES"
fi

# ── 5. Dashboards provisioned (3 split dashboards) ───────────────────

DASHBOARDS_RC=0
DASHBOARDS=$(curl -sS -u "$GRAFANA_AUTH" "$GRAFANA_URL/api/search" ) || { DASHBOARDS_RC=$?; DASHBOARDS="[]"; }

for dash_info in "Gateway Cost & Usage|gateway-cost-usage" \
                 "Gateway Operations & Health|gateway-ops-health" \
                 "Gateway Cost Leaderboard|gateway-cost-leaderboard"; do
    dash_title="${dash_info%%|*}"
    dash_uid="${dash_info##*|}"
    has_dash_RC=0
    has_dash=$(echo "$DASHBOARDS" | jq --arg t "$dash_title" '[.[] | select(.title == $t)] | length > 0' ) || { has_dash_RC=$?; has_dash="false"; }
    if [ "$has_dash" = "true" ]; then
        record_pass "$dash_title dashboard is provisioned"
    else
        record_fail "$dash_title dashboard not found in Grafana"
    fi
done

# ── 5b. Dashboard defaults (90d lookback, 5s refresh) ──────────────────

for dash_uid in gateway-cost-usage gateway-ops-health gateway-cost-leaderboard; do
    dash_json_RC=0
    dash_json=$(curl -sS -u "$GRAFANA_AUTH" "$GRAFANA_URL/api/dashboards/uid/$dash_uid" ) || { dash_json_RC=$?; dash_json="{}"; }
    dash_from_RC=0
    dash_from=$(echo "$dash_json" | jq -r '.dashboard.time.from // "missing"' ) || { dash_from_RC=$?; dash_from="parse_error"; }
    dash_refresh_RC=0
    dash_refresh=$(echo "$dash_json" | jq -r '.dashboard.refresh // "missing"' ) || { dash_refresh_RC=$?; dash_refresh="parse_error"; }
    if [ "$dash_from" = "now-90d" ] && [ "$dash_refresh" = "5s" ]; then
        record_pass "$dash_uid defaults: now-90d / 5s"
    else
        record_fail "$dash_uid defaults: expected now-90d / 5s, got $dash_from / $dash_refresh"
    fi
done

# ── 6. Container names do not conflict ────────────────────────────────

if podman ps --format '{{.Names}}' | grep -q -E '(gw-grafana|gw-test.*grafana)'; then
    record_pass "Grafana container running (no conflict)"
else
    record_fail "Grafana container not found"
fi

if podman ps --format '{{.Names}}' | grep -q -E '(gw-prometheus|gw-test.*prometheus)'; then
    record_pass "Prometheus container running (no conflict)"
else
    record_fail "Prometheus container not found"
fi

if podman ps --format '{{.Names}}' | grep -q '^ami-prometheus$'; then
    record_pass "DATAOPS Prometheus (ami-prometheus) still running separately"
else
    record_pass "DATAOPS Prometheus not running (no conflict possible)"
fi

echo ""
echo "Grafana integration tests: $pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
    exit 1
fi
exit 0
