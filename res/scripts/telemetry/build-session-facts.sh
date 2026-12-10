#!/bin/bash
set -euo pipefail

# build-session-facts.sh - rebuild session_model_facts (AUDIT-SCORING-2026-11-29
# Phase 1). Derived table: shadow build + atomic EXCHANGE, idempotent.
# Grain: session x model, with per-transition switch attribution,
# right-censoring flag, provenance and the 7-day retention label.
#
# Usage: res/scripts/telemetry/build-session-facts.sh [--database NAME]
# Env: CLICKHOUSE_HOST (default localhost), CLICKHOUSE_PORT (default 8123),
#      CH_OPS_USER (default ops_admin) / CH_OPS_PASSWORD.

CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-localhost}"
CLICKHOUSE_PORT="${CLICKHOUSE_PORT:-8123}"
CH_URL="http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}"
DATABASE="llm_gateway"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --database) DATABASE="$2"; shift 2 ;;
        *) echo "build-session-facts: unknown argument: $1" >&2; exit 1 ;;
    esac
done

CH_OPS_USER="${CH_OPS_USER:-ops_admin}"
: "${CH_OPS_PASSWORD:?CH_OPS_PASSWORD not set (source repo .env)}"

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
if [ ! -f "$REPO_ROOT/res/scripts/lib-sql.sh" ] && [ -f "$PWD/res/scripts/lib-sql.sh" ]; then
    REPO_ROOT="$PWD"
fi
export REPO_ROOT
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1

ch() { ch_exec "$1" 600; }

echo "[session-facts] ClickHouse: $CH_URL (db=$DATABASE)"
ch "$(sql_render ops/build-session-facts/create-shadow.sql DB="$DATABASE")"
echo "[session-facts] building shadow (windows + joins + retention label)..."
ch "$(sql_render ops/build-session-facts/insert-facts.sql DB="$DATABASE")"
ch "$(sql_render ops/build-session-facts/exchange.sql DB="$DATABASE")"
ch "$(sql_render ops/build-session-facts/drop-shadow.sql DB="$DATABASE")"
echo "[session-facts] swapped. verification:"
ch "$(sql_render ops/build-session-facts/verify.sql DB="$DATABASE")"
echo "[session-facts] done."