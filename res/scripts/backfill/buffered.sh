#!/bin/bash
set -euo pipefail

# backfill-buffered.sh - classify historical single-burst SSE deliveries.
#
# Some upstreams accept stream=true but deliver the whole response at once at
# the end, so no incremental timing exists on the wire. New traffic is flagged
# by sse-usage (buffered=1) from the chunk stamps; this marks the stored rows
# from the persisted timing: whole body within 100 ms of the first byte, or
# first content within 100 ms of EOF. Migrated opencode rows (ocm_ event ids)
# carry real per-message timing and are never reclassified. Idempotent: only
# buffered=0 rows are touched.
#
# Usage: res/scripts/backfill/buffered.sh [--apply] [--database NAME]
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
        *) echo "backfill-buffered: unknown argument: $1" >&2; exit 1 ;;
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

echo "[buffered-backfill] ClickHouse: $CH_URL (db=$DATABASE, apply=$APPLY)"
AFFECTED="$(ch "$(sql_render ops/backfill-buffered/affected-count.sql DB="$DATABASE")")"
echo "[buffered-backfill] rows to classify: $AFFECTED"
if [ "$AFFECTED" = "0" ]; then
    echo "[buffered-backfill] nothing to do."
    exit 0
fi

if ! $APPLY; then
    echo "[buffered-backfill] DRY RUN - no data written. Re-run with --apply."
    exit 0
fi

echo "[buffered-backfill] applying mutation (mutations_sync=1, this blocks until done)..."
ch "$(sql_render ops/backfill-buffered/update-buffered.sql DB="$DATABASE")"
echo "[buffered-backfill] applied."

echo "[buffered-backfill] verification (remaining / marked):"
ch "$(sql_render ops/backfill-buffered/verify.sql DB="$DATABASE")"
echo "[buffered-backfill] done."
