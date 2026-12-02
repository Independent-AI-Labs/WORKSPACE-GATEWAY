#!/bin/bash
set -euo pipefail

# backfill-provider-refused.sh - mark historical opencode content-filter
# refusals in usage_log.provider_refused (AUDIT-SCORING 2026-11-30).
# Source: opencode sqlite message.data.error.name = 'ContentFilterError'.
# Two match paths, unioned:
#   1. migrated rows: usage_log.request_id = opencode message id (ocm_ era)
#   2. live gateway rows: map opencode (session_id, time_created, model) to the
#      nearest request_log request in the same session/model, then match
#      usage_log.request_id (the gateway request id, not the opencode msg id).
# Idempotent: setting provider_refused=1 again is a no-op.
#
# Usage: res/scripts/backfill/provider-refused.sh [--apply] [--database NAME]
# Env: CLICKHOUSE_HOST/PORT, CH_OPS_USER/CH_OPS_PASSWORD, OPENCODE_DBS or
#      OPENCODE_DATA_DIR (default ~/.local/share/opencode).

APPLY=false
DATABASE="llm_gateway"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply) APPLY=true; shift ;;
        --database) DATABASE="$2"; shift 2 ;;
        *) echo "backfill-provider-refused: unknown argument: $1" >&2; exit 1 ;;
    esac
done

CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-localhost}"
CLICKHOUSE_PORT="${CLICKHOUSE_PORT:-8123}"
CH_URL="http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}"
CH_OPS_USER="${CH_OPS_USER:-ops_admin}"
: "${CH_OPS_PASSWORD:?CH_OPS_PASSWORD not set (source repo .env)}"

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
export REPO_ROOT
# shellcheck source=lib-sql.sh
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=lib-ch.sh
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1

OPENCODE_DATA_DIR="${OPENCODE_DATA_DIR:-$HOME/.local/share/opencode}"
if [ -z "${OPENCODE_DBS:-}" ]; then
    _dbs=""
    for _f in "$OPENCODE_DATA_DIR"/shard-*.db; do
        [ -f "$_f" ] || continue
        _dbs="${_dbs:+$_dbs:}$_f"
    done
    for _f in "$OPENCODE_DATA_DIR/opencode.db" "$OPENCODE_DATA_DIR/opencode-dev.db"; do
        [ -f "$_f" ] && _dbs="${_dbs:+$_dbs:}$_f"
    done
    OPENCODE_DBS="$_dbs"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

IFS=':' read -ra DBS <<< "$OPENCODE_DBS"
: > "$TMP_DIR/refusals.tsv"
for src in "${DBS[@]}"; do
    [ -n "$src" ] && [ -f "$src" ] || continue
    sqlite3 -cmd ".timeout 10000" -batch -separator $'\t' "file:${src}?mode=ro" \
        "$(sql_render sqlite/backfill-provider-refused/refusal-messages.sql)" \
        >> "$TMP_DIR/refusals.tsv"
done
sort -u "$TMP_DIR/refusals.tsv" > "$TMP_DIR/refusals.uniq"
N=$(wc -l < "$TMP_DIR/refusals.uniq")
echo "[provider-refused] ClickHouse: $CH_URL (db=$DATABASE, apply=$APPLY)"
echo "[provider-refused] ContentFilterError messages: $N"
if [ "$N" -eq 0 ]; then
    echo "[provider-refused] nothing to do."
    exit 0
fi

# Path 1: opencode message ids (migrated ocm_ rows).
cut -f1 "$TMP_DIR/refusals.uniq" > "$TMP_DIR/ids.txt"

# Path 2: nearest live gateway request per refusal (session + model + time).
while IFS=$'\t' read -r _mid sess tc model; do
    [ -n "$sess" ] || continue
    sec=$((tc / 1000))
    rid=$(ch_exec "$(sql_render ops/backfill-provider-refused/nearest-request.sql DB="$DATABASE" NAME="$sess" SEED_MODEL="$model" RT="$sec")" 60)
    if [ -n "$rid" ]; then
        printf '%s\n' "$rid" >> "$TMP_DIR/ids.txt"
    fi
done < "$TMP_DIR/refusals.uniq"

sort -u "$TMP_DIR/ids.txt" > "$TMP_DIR/ids.uniq"
M=$(wc -l < "$TMP_DIR/ids.uniq")
echo "[provider-refused] matched usage_log request ids: $M"
if [ "$M" -eq 0 ]; then
    echo "[provider-refused] no matching usage_log rows."
    exit 0
fi

IDS=$(awk 'BEGIN{ORS=""} {printf "%s'\''%s'\''", (NR>1?",":""), $0}' "$TMP_DIR/ids.uniq")

if ! $APPLY; then
    echo "[provider-refused] DRY RUN - no data written. Re-run with --apply."
    exit 0
fi

ch_exec "$(sql_render ops/backfill-provider-refused/update-usage-log.sql DB="$DATABASE" IDS="$IDS")" 300
echo "[provider-refused] verification:"
ch_exec "$(sql_render ops/backfill-provider-refused/verify.sql DB="$DATABASE")" 120
echo "[provider-refused] done."