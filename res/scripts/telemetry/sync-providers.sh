#!/usr/bin/env bash
set -euo pipefail

# sync-providers.sh: forward-fill correctness for billed pricing.
#   1. Trigger a provider-sync so the published pricing snapshot picks up new
#      model ids / rate changes (models.dev) instead of lapsing between reloads.
#   2. Verify no recent token-carrying traffic on any provider resolved to
#      cost_source=unknown (free/local models excluded); a nonzero count exits 1
#      (journal alert) and points at the repair pass.
#
# Usage: sync-providers.sh [--verify-only]
# Env: CH_OPS_USER/CH_OPS_PASSWORD, CLICKHOUSE_HOST/PORT, GATEWAY_URL.

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
if [ ! -f "$REPO_ROOT/conf/sql/clickhouse-init.sql" ]; then
    REPO_ROOT="$(pwd)"
fi
export REPO_ROOT
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1

CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-localhost}"
CLICKHOUSE_PORT="${CLICKHOUSE_PORT:-8123}"
CH_URL="http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}"
GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
DB="${DATABASE:-llm_gateway}"
: "${CH_OPS_PASSWORD:?CH_OPS_PASSWORD not set (source repo .env)}"
CH_OPS_USER="${CH_OPS_USER:-ops_admin}"

VERIFY_ONLY=false
[ "${1:-}" = "--verify-only" ] && VERIFY_ONLY=true

if [ "$VERIFY_ONLY" = false ]; then
    echo "[sync-providers] triggering provider sync..."
    curl -sS -f --max-time 60 -X POST "$GATEWAY_URL/gateway/providers/sync"
    echo
fi

UNPRICED="$(ch_exec "$(sql_render ops/verify-pricing/unpriced.sql DB="$DB")" 120)"
UNPRICED="${UNPRICED%%$'\n'*}"
echo "[sync-providers] unpriced token-carrying rows (24h, all providers): ${UNPRICED:-0}"
if [ "${UNPRICED:-0}" -gt 0 ]; then
    echo "[sync-providers] DRIFT: ${UNPRICED} row(s) priced unknown; run: make gw-recalc-costs SOURCE=unknown APPLY=1 MODEL=<ids>" >&2
    exit 1
fi
echo "[sync-providers] OK: forward-fill pricing clean"
