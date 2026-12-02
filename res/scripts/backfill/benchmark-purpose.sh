#!/bin/bash
set -euo pipefail

# backfill-benchmark-purpose.sh - tag historical benchmark/classifier rows
# with purpose=benchmark and drop their request_signals.
#
# Synthetic benchmark traffic (llamafile transcript-classifier replays and
# input_tokens probes) is not agent experience and must not feed the score.
# Historical rows predate purpose tagging, so they are identified by
# deterministic wire markers: the classifier task prompt in the persisted
# body, and the benchmark-only /llamafile/v1/chat/completions/input_tokens
# URI. No model or key heuristics. Idempotent: only purpose='' rows are
# touched; the signals delete is a targeted lightweight delete.
#
# Usage: res/scripts/backfill/benchmark-purpose.sh [--apply] [--database NAME]
#   --apply          perform the mutations (default: dry-run, print the count)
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
        *) echo "backfill-benchmark-purpose: unknown argument: $1" >&2; exit 1 ;;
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

echo "[benchmark-backfill] ClickHouse: $CH_URL (db=$DATABASE, apply=$APPLY)"
AFFECTED="$(ch "$(sql_render ops/backfill-benchmark-purpose/affected-count.sql DB="$DATABASE")")"
echo "[benchmark-backfill] rows to tag: $AFFECTED"
if [ "$AFFECTED" = "0" ]; then
    echo "[benchmark-backfill] nothing to tag; checking signals convergence."
fi

if ! $APPLY; then
    echo "[benchmark-backfill] DRY RUN - no data written. Re-run with --apply."
    exit 0
fi

echo "[benchmark-backfill] tagging request_log (mutations_sync=1, blocks until done)..."
ch "$(sql_render ops/backfill-benchmark-purpose/update-request-log.sql DB="$DATABASE")"
echo "[benchmark-backfill] tagging usage_log by request_id..."
ch "$(sql_render ops/backfill-benchmark-purpose/update-usage-log.sql DB="$DATABASE")"
echo "[benchmark-backfill] deleting benchmark request_signals (targeted lightweight delete)..."
ch "$(sql_render ops/backfill-benchmark-purpose/delete-signals.sql DB="$DATABASE")"
echo "[benchmark-backfill] applied."

echo "[benchmark-backfill] verification (remaining / rl_marked / ul_marked / signals_left):"
ch "$(sql_render ops/backfill-benchmark-purpose/verify.sql DB="$DATABASE")"
echo "[benchmark-backfill] done."