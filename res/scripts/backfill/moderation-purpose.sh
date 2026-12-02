#!/bin/bash
set -euo pipefail

# backfill-moderation-purpose.sh - tag historical moderation/classification
# rows with purpose=moderation.
#
# New traffic is tagged at the source: the moderator sends
# x-gateway-purpose: moderation and vector/sse-usage persist it. Historical
# rows predate the header, so they are identified by the moderator's wire
# protocol: every classifier request declares the moderator_verdict tool in
# its persisted body. That marker is deterministic (no model or key
# heuristics). Idempotent: only purpose='' rows are touched.
#
# Usage: res/scripts/backfill/moderation-purpose.sh [--apply] [--database NAME]
#   --apply          perform the mutation (default: dry-run, print the count)
#   --database NAME  schema (default llm_gateway)
# Env: CLICKHOUSE_HOST (default localhost), CLICKHOUSE_PORT (default 8123),
#      CH_OPS_USER (default ops_admin) / CH_OPS_PASSWORD.

CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-localhost}"
CLICKHOUSE_PORT="${CLICKHOUSE_PORT:-8123}"
CH_URL="http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}"
DATABASE="llm_gateway"
APPLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply) APPLY=true; shift ;;
        --database) DATABASE="$2"; shift 2 ;;
        *) echo "backfill-moderation-purpose: unknown argument: $1" >&2; exit 1 ;;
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

ch() { ch_exec "$1" 300; }

echo "[moderation-backfill] ClickHouse: $CH_URL (db=$DATABASE, apply=$APPLY)"
AFFECTED="$(ch "$(sql_render ops/backfill-moderation-purpose/affected-count.sql DB="$DATABASE")")"
echo "[moderation-backfill] rows to tag: $AFFECTED"
if [ "$AFFECTED" = "0" ]; then
    echo "[moderation-backfill] nothing to do."
    exit 0
fi

if ! $APPLY; then
    echo "[moderation-backfill] DRY RUN - no data written. Re-run with --apply."
    exit 0
fi

echo "[moderation-backfill] tagging request_log (mutations_sync=1, blocks until done)..."
ch "$(sql_render ops/backfill-moderation-purpose/update-request-log.sql DB="$DATABASE")"
echo "[moderation-backfill] tagging usage_log by request_id..."
ch "$(sql_render ops/backfill-moderation-purpose/update-usage-log.sql DB="$DATABASE")"
echo "[moderation-backfill] applied."

echo "[moderation-backfill] verification (remaining / rl_marked / ul_marked):"
ch "$(sql_render ops/backfill-moderation-purpose/verify.sql DB="$DATABASE")"
echo "[moderation-backfill] done."