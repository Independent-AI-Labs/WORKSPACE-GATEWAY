#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
if [ ! -f "$REPO_ROOT/res/scripts/lib-ch.sh" ] && [ -f "$PWD/res/scripts/lib-ch.sh" ]; then
    REPO_ROOT="$PWD"
fi
export REPO_ROOT
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1

# Portable "yesterday" via platform detection (no stderr suppression needed)
case "$(uname -s)" in
    Linux*)
        YESTERDAY=$(date -d "yesterday" +%Y-%m-%d) ;;
    Darwin*)
        YESTERDAY=$(date -v-1d +%Y-%m-%d) ;;
    *)
        YESTERDAY=$(date -u -d "@$(( $(date +%s) - 86400 ))" +%Y-%m-%d \
          || date -u -r $(( $(date +%s) - 86400 )) +%Y-%m-%d) ;;
esac

CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-localhost}"
CLICKHOUSE_PORT="${CLICKHOUSE_PORT:-8123}"

# Explicit flags override env (env does not survive the shell guard's
# staged-script env scrub, so tests must pass config as arguments).
while [ $# -gt 0 ]; do
    case "$1" in
        --host)
            CLICKHOUSE_HOST="$2"
            shift 2
            ;;
        --port)
            CLICKHOUSE_PORT="$2"
            shift 2
            ;;
        *)
            echo "[billing-totals] ERROR: unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

CH_URL="http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}"

# Authenticated ops access (REQ-SECURITY-HARDENING FR-1.3): no
# unauthenticated access.
CH_OPS_USER="${CH_OPS_USER:-ops_admin}"
: "${CH_OPS_PASSWORD:?CH_OPS_PASSWORD not set (source repo .env)}"

query_clickhouse() {
    ch_exec "$1" 10
}

GATEWAY_TOTALS=$(query_clickhouse "
    SELECT provider, model,
           sum(prompt_tokens), sum(completion_tokens), sum(total_tokens)
    FROM llm_gateway.request_log
    WHERE toDate(timestamp) = '$YESTERDAY'
    GROUP BY provider, model
    FORMAT TabSeparated
") || {
    echo "[billing-totals] ERROR: ClickHouse query failed" >&2
    echo "$GATEWAY_TOTALS" >&2
    exit 1
}

if [ -z "$GATEWAY_TOTALS" ]; then
    echo "[billing-totals] No records for $YESTERDAY, nothing to report"
    exit 0
fi

echo "$GATEWAY_TOTALS" | while IFS=$'\t' read -r provider model prompt completion total; do
    echo "[billing-totals] $provider/$model: prompt=$prompt completion=$completion total=$total"

    # v2: Compare gateway totals against upstream provider usage API.
    # Divergences beyond tolerance will be inserted into
    # billing_discrepancies. Until then, gateway totals are logged
    # for audit purposes. Divergences are never discarded
    # (AGENTS.md Rule 13).
done

echo "[billing-totals] completed for $YESTERDAY"
