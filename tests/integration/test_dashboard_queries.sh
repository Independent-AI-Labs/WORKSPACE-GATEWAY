#!/bin/bash
set -euo pipefail

# Dashboard Query Integration Tests (Q1-Q16)
# ALL queries extracted from the dashboard JSON (single source of truth) via jq.
# No .sql or .yaml files -- no duplicated queries.
# Macros substituted: $__timeFilter, ${api_key:singlequote}, ${model:singlequote}, $api_key

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
export REPO_ROOT
# shellcheck source=../../res/scripts/lib-sql.sh
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=../../res/scripts/lib-ch.sh
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1
DASH_DIR="$REPO_ROOT/conf/grafana/rendered/dashboards"
COST_USAGE_FILE="$DASH_DIR/gateway-cost-usage.json"
OPS_HEALTH_FILE="$DASH_DIR/gateway-ops-health.json"
LEADERBOARD_FILE="$DASH_DIR/gateway-cost-leaderboard.json"
ALL_DASHBOARDS=("$COST_USAGE_FILE" "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE")

CH_URL="http://localhost:8123"
PROM_URL="http://localhost:9092"
GATEWAY_URL="http://localhost:9080"

# ClickHouse ops auth via a private curl config file: keeps the credential
# out of the source literal and process args (gitleaks curl-auth-user).
CH_CURL_CONFIG="$(mktemp)"
printf 'user = "%s:%s"\n' "${CH_OPS_USER:-ops_admin}" "${CH_OPS_PASSWORD:-}" > "$CH_CURL_CONFIG"
trap 'rm -f "$CH_CURL_CONFIG"' EXIT

pass=0; fail=0; skip=0
rp() { echo "[PASS] $1"; pass=$((pass+1)); }
rf() { echo "[FAIL] $1"; fail=$((fail+1)); }
rs() { echo "[SKIP] $1"; skip=$((skip+1)); }

# ── Skip if stack not running ──────────────────────────────────────────
curl_code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 5 "$GATEWAY_URL/" )
[ "$curl_code" = "000" ] && { echo "[SKIP] APISIX not reachable"; exit 0; }
ch_code_RC=0
ch_code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 5 "$CH_URL/ping" ) || { ch_code_RC=$?; ch_code="000"; }
[ "$ch_code" != "200" ] && { echo "[SKIP] ClickHouse not reachable"; exit 0; }
prom_code_RC=0
prom_code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 5 "$PROM_URL/-/healthy" ) || { prom_code_RC=$?; prom_code="000"; }
# 9092 is only published on the test fixture; on the live stack use
# to the in-container health endpoint via the reviewed exec wrapper.
if [ "$prom_code" != "200" ]; then
    _SELF="${BASH_SOURCE[0]}"
    case "$_SELF" in /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;; esac
    DQ_ROOT="$(cd "$(dirname "$_SELF")/../.." && pwd)"
    if [ ! -f "$DQ_ROOT/res/scripts/lifecycle/gateway-compose.sh" ] && [ -f "$PWD/res/scripts/lifecycle/gateway-compose.sh" ]; then
        DQ_ROOT="$PWD"
    fi
    if PODMAN_PATH="${PODMAN_PATH:?PODMAN_PATH must be set (the repo Makefile exports it)}" \
        bash "$DQ_ROOT/res/scripts/lifecycle/gateway-compose.sh" exec prometheus -- \
        wget -qO- --timeout=3 http://127.0.0.1:9090/-/healthy; then
        prom_code=200
    fi
fi
[ "$prom_code" != "200" ] && { echo "[SKIP] Prometheus not reachable"; exit 0; }
if [ -z "${CH_OPS_PASSWORD:-}" ]; then
    echo "[SKIP] CH_OPS_PASSWORD not set (source repo .env) - queries need ops_admin auth"
    exit 0
fi

echo "=== Dashboard Query Integration Tests (extracted from JSON) ==="
echo ""

# ── Time range (last 7d) ───────────────────────────────────────────────
if ! FROM_TS=$(date -d '7 days ago' '+%Y-%m-%d %H:%M:%S'); then
    if ! FROM_TS=$(date -u -d "@$(($(date +%s)-604800))" '+%Y-%m-%d %H:%M:%S'); then
        FROM_TS=$(date -u -r "$(( $(date +%s) - 604800 ))" '+%Y-%m-%d %H:%M:%S')
    fi
fi
TO_TS=$(date '+%Y-%m-%d %H:%M:%S')
echo "[INFO] Time range: $FROM_TS to $TO_TS"

# ── Fetch all key hashes and models from ClickHouse ────────────────────
ALL_KEYS_RC=0
ALL_KEYS=$(ch_exec \
    "$(sql_render tests/dashboard-queries/all-keys.sql "TABLE=usage_log")" \
    ) || { ALL_KEYS_RC=$?; ALL_KEYS=""; }
if [ -z "$ALL_KEYS" ]; then
    ALL_KEYS_RC=0
    ALL_KEYS=$(ch_exec \
    "$(sql_render tests/dashboard-queries/all-keys.sql "TABLE=request_log")" \
    ) || { ALL_KEYS_RC=$?; ALL_KEYS=""; }
fi
[ -z "$ALL_KEYS" ] && ALL_KEYS="unknown"
CH_KEY_LIST=$(echo "$ALL_KEYS" | grep '.' | sed "s/^/'/; s/$/'/" | paste -sd, -)
[ -z "$CH_KEY_LIST" ] && CH_KEY_LIST="'unknown'"
PROM_KEY_REGEX=$(echo "$ALL_KEYS" | grep '.' | paste -sd '|' -)
[ -z "$PROM_KEY_REGEX" ] && PROM_KEY_REGEX=".*"
echo "[INFO] Keys: $(echo "$ALL_KEYS" | grep -c '.')"

ALL_MODELS_RC=0
ALL_MODELS=$(ch_exec \
    "$(sql_render tests/dashboard-queries/all-models.sql)" \
    ) || { ALL_MODELS_RC=$?; ALL_MODELS=""; }
[ -z "$ALL_MODELS" ] && ALL_MODELS="unknown"
CH_MODEL_LIST=$(echo "$ALL_MODELS" | grep '.' | sed "s/^/'/; s/$/'/" | paste -sd, -)
[ -z "$CH_MODEL_LIST" ] && CH_MODEL_LIST="'unknown'"
echo "[INFO] Models: $(echo "$ALL_MODELS" | grep -c '.')"
echo ""

# ── Query extraction helpers (jq → dashboard JSON, all 3 files) ────────

# Find which dashboard file contains a given panel id (echo path, empty if none)
find_panel_file() {
    local pid="$1"
    for df in "${ALL_DASHBOARDS[@]}"; do
        local n
        n_RC=0
        n=$(jq --arg pid "$pid" '[.panels[] | select(.id == ($pid | tonumber))] | length' "$df" ) || { n_RC=$?; n="0"; }
        [ "$n" -gt 0 ] && { printf '%s' "$df"; return; }
    done
}

# Get rawSql for a ClickHouse panel by panel id and refId (default "A").
# Searches all 3 dashboard files (panel id is unique across the set).
get_ch_sql() {
    local pid="$1"; local ref="${2:-A}"
    local df; df=$(find_panel_file "$pid")
    [ -z "$df" ] && { echo "[ERROR] panel $pid not found in any dashboard" >&2; return 1; }
    jq -r --arg pid "$pid" --arg ref "$ref" \
        '.panels[] | select(.id == ($pid | tonumber)) | .targets[] | select(.refId == $ref) | .rawSql' \
        "$df"
}

# Get expr for a Prometheus panel by panel id and refId (default "A").
# All Prometheus panels live in ops-health, but search all files for safety.
get_prom_expr() {
    local pid="$1"; local ref="${2:-A}"
    local df; df=$(find_panel_file "$pid")
    [ -z "$df" ] && { echo "[ERROR] panel $pid not found in any dashboard" >&2; return 1; }
    jq -r --arg pid "$pid" --arg ref "$ref" \
        '.panels[] | select(.id == ($pid | tonumber)) | .targets[] | select(.refId == $ref) | .expr' \
        "$df"
}

# ── Macro substitution ─────────────────────────────────────────────────
# Replaces $__timeFilter, ${api_key:singlequote}, ${model:singlequote}
# Uses sentinel tokens to avoid sed single-quote escaping hell.
sub_ch() {
    local sql="$1"
    local keys="${2:-$CH_KEY_LIST}"
    local models="${3:-$CH_MODEL_LIST}"
    # Step 1: $__timeFilter -- handle both timestamp and r.timestamp
    sql=$(printf '%s' "$sql" | sed \
        -e "s|\$__timeFilter(r\.timestamp)|r.timestamp >= toDateTime('$FROM_TS') AND r.timestamp <= toDateTime('$TO_TS')|g" \
        -e "s|\$__timeFilter(timestamp)|timestamp >= toDateTime('$FROM_TS') AND timestamp <= toDateTime('$TO_TS')|g" \
        -e "s|\$__fromTime|toDateTime('$FROM_TS')|g" \
        -e "s|\$__toTime|toDateTime('$TO_TS')|g")
    # Step 2: sentinel tokens for Grafana variables
    sql=$(printf '%s' "$sql" | sed \
        -e 's|\${api_key:singlequote}|APIKEYPLACEHOLDER|g' \
        -e 's|\${model:singlequote}|MODELPLACEHOLDER|g')
    # Step 3: bash string expansion (handles quotes in values)
    sql="${sql//APIKEYPLACEHOLDER/$keys}"
    sql="${sql//MODELPLACEHOLDER/$models}"
    printf '%s' "$sql"
}

# Substitute Prometheus $api_key variable with key regex (bash expansion, no sed delimiter issues)
sub_prom() {
    local expr="$1"
    local regex="${2:-$PROM_KEY_REGEX}"
    printf '%s' "${expr//\$api_key/$regex}"
}

# ── Execution helpers ──────────────────────────────────────────────────
exec_ch() {
    local sql; sql=$(sub_ch "$(get_ch_sql "$1" "$2")")
    ch_exec "$sql" 30
}

exec_ch_raw() {
    # $1 = already-substituted SQL
    ch_exec "$1" 30
}

prom_root() {
    [ -n "${DQ_ROOT:-}" ] && { printf '%s' "$DQ_ROOT"; return; }
    local _self="${BASH_SOURCE[0]}"
    case "$_self" in /proc/*) _self="${SHG_SCRIPT_PATH:-$_self}" ;; esac
    local root; root="$(cd "$(dirname "$_self")/../.." && pwd)"
    [ ! -f "$root/res/scripts/lifecycle/gateway-compose.sh" ] && [ -f "$PWD/res/scripts/lifecycle/gateway-compose.sh" ] && root="$PWD"
    printf '%s' "$root"
}

exec_prom() {
    local expr; expr=$(sub_prom "$(get_prom_expr "$1" "$2")")
    local encoded; encoded=$(printf '%s' "$expr" | jq -sRr @uri)
    local resp_RC=0 resp=""
    resp=$(curl -fsS --max-time 15 "$PROM_URL/api/v1/query?query=$encoded" ) || { resp_RC=$?; resp=""; }
    if [ -z "$resp" ]; then
        # 9092 is only published on the test fixture; on the live stack query
        # Prometheus in-container via the reviewed exec wrapper.
        resp="$(PODMAN_PATH="${PODMAN_PATH:?PODMAN_PATH must be set (the repo Makefile exports it)}" \
            bash "$(prom_root)/res/scripts/lifecycle/gateway-compose.sh" exec prometheus -- \
            wget -qO- --timeout=15 "http://127.0.0.1:9090/api/v1/query?query=$encoded")" || resp=""
    fi
    printf '%s' "$resp"
}

prom_val() { echo "$1" | jq -r '.data.result[0].value[1] // empty'; }
prom_cnt() { echo "$1" | jq -r '.data.result | length'; }
prom_st()  { echo "$1" | jq -r '.status // "unknown"'; }
in_range() { awk "BEGIN{exit !($1 >= $2 && $1 <= $3)}"; }

# =====================================================================
# Q1: All ClickHouse panel queries return HTTP 200
# =====================================================================
echo "--- Q1: ClickHouse Query Execution (all panels, all targets) ---"
# Iterate over every ClickHouse panel + target across all 3 dashboards
while IFS=$'\t' read -r pid ref; do
    sql=$(sub_ch "$(get_ch_sql "$pid" "$ref")")
    hc_RC=0
    hc=$(ch_code "$sql" 30) || { hc_RC=$?; hc="000"; }
    [ "$hc" = "200" ] && rp "Q1: p${pid}-${ref} HTTP 200" || rf "Q1: p${pid}-${ref} HTTP $hc"
done < <(for df in "${ALL_DASHBOARDS[@]}"; do
    jq -r '.panels[] | select(.datasource.uid == "clickhouse") | .id as $pid | .targets[] | [$pid, .refId] | @tsv' "$df"
done)
echo ""

# =====================================================================
# Q2: p3 token consistency: total = input + cached + output + reasoning
# =====================================================================
echo "--- Q2: p3 Token Consistency ---"
# Extract the WITH totals CTE from p3 refId=A and select raw token columns
P3_CTE=$(get_ch_sql 3 A | sed -n '/^WITH totals AS/,/^)/p' | sed '$ s/,$//')
P3R=$(exec_ch_raw "$(sub_ch "$(sql_render tests/dashboard-queries/p3-raw-tokens.sql "CTE=$P3_CTE")")")
PT=$(echo "$P3R" | cut -f1); PI=$(echo "$P3R" | cut -f2); PC=$(echo "$P3R" | cut -f3); PO=$(echo "$P3R" | cut -f4); PR=$(echo "$P3R" | cut -f5)
PT=${PT:-0}; PI=${PI:-0}; PC=${PC:-0}; PO=${PO:-0}; PR=${PR:-0}
PS=$((PI + PC + PO + PR))
[ "$PT" -eq "$PS" ] && rp "Q2: total($PT)=in($PI)+ca($PC)+out($PO)+re($PR)=$PS" || rf "Q2: total($PT)!=sum($PS)"
# Per-category cost conservation: the four displayed category costs sum to the
# billed total (input folds cache-write spend into its token bucket).
P3_INC=$(echo "$P3R" | cut -f6); P3_CCA=$(echo "$P3R" | cut -f7); P3_OUTC=$(echo "$P3R" | cut -f8); P3_REC=$(echo "$P3R" | cut -f9); P3_TC=$(echo "$P3R" | cut -f10)
P3_INC=${P3_INC:-0}; P3_CCA=${P3_CCA:-0}; P3_OUTC=${P3_OUTC:-0}; P3_REC=${P3_REC:-0}; P3_TC=${P3_TC:-0}
P3_CSUM=$(awk "BEGIN{printf \"%.6f\", $P3_INC + $P3_CCA + $P3_OUTC + $P3_REC}")
P3_CDIFF=$(awk "BEGIN{d=$P3_CSUM - $P3_TC; if(d<0)d=-d; printf \"%.6f\", d}")
P3_COK=$(awk "BEGIN{print ($P3_CDIFF <= 0.0001) ? 1 : 0}")
[ "$P3_COK" = "1" ] && rp "Q2: category_cost($P3_CSUM)=total_cost($P3_TC) diff=$P3_CDIFF" || rf "Q2: category_cost($P3_CSUM)!=total_cost($P3_TC) diff=$P3_CDIFF"
echo ""

# =====================================================================
# Q3: p3 all token counts >= 0, cost >= 0
# =====================================================================
echo "--- Q3: p3 Value Ranges (>= 0) ---"
for pair in "PT:total" "PI:input" "PC:cached" "PO:output" "PR:reasoning"; do
    var="${pair%%:*}"; name="${pair##*:}"; val="${!var}"
    [ "$val" -ge 0 ] && rp "Q3: $name=$val (>=0)" || rf "Q3: $name=$val (negative)"
done
# Total cost from p15 refId=A (daily spend -- the series sums to the range total)
TC=$(exec_ch 15 A | grep '.' | awk -F'\t' '{s+=$2} END{print s+0}'); TC=${TC:-0}
awk "BEGIN{exit !($TC >= 0)}" && rp "Q3: cost=$TC (>=0)" || rf "Q3: cost=$TC (negative)"
echo ""

# =====================================================================
# Q4: p3 format: every tile (4 categories + Total + 3 averages) joins a
# compact token quantity to a compact spend with a middot, where spend is
# exact "$X.YY" under 1000 and compact "$X.YY B|M|K" above it
# =====================================================================
echo "--- Q4: p3 Output Format ---"
P3_FMT_ROW=$(exec_ch 3 A | sed -n '1p')
P3_LABELS=("Input Tokens" "Cached Tokens" "Output Tokens" "Reasoning Tokens" "Total" "Monthly Average" "Weekly Average" "Daily Average")
P3_IDX=0
IFS=$'\t' read -r -a P3_COLS <<< "$P3_FMT_ROW"
for val in "${P3_COLS[@]}"; do
    label="${P3_LABELS[$P3_IDX]}"
    echo "$val" | grep -qE '^[0-9]+(\.[0-9]{1,2})?(B|M|K)? · \$[0-9]+(\.[0-9]{2})?(B|M|K)?$' \
        && rp "Q4: p3-${label} format valid" \
        || rf "Q4: p3-${label} format invalid: $val"
    P3_IDX=$((P3_IDX + 1))
done
[ "${#P3_COLS[@]}" -eq 8 ] && rp "Q4: p3 returns 8 formatted columns" || rf "Q4: p3 returns ${#P3_COLS[@]} columns (expected 8)"
echo ""

# =====================================================================
# Q5: removed -- p13 (Stream Abort Rate) was deleted; p14 (Q6) covers the
# same abort split as counts.
# =====================================================================

# =====================================================================
# Q6: p14 partition: completed + client_ab + provider_ab ≈ total streams
# (ASOF JOIN may miss a few rows; allow <=2% tolerance)
# =====================================================================
echo "--- Q6: p14 Stream Partition Consistency ---"
P14C=$(exec_ch 14 A | grep '.' | awk -F'\t' '{s+=$2} END{print s+0}')
P14CA=$(exec_ch 14 B | grep '.' | awk -F'\t' '{s+=$2} END{print s+0}')
P14PA=$(exec_ch 14 C | grep '.' | awk -F'\t' '{s+=$2} END{print s+0}')
# Total streams = count of all stream rows in usage_log
P14T_SQL=$(sql_render tests/dashboard-queries/count-stream-usage.sql "FROM_TS=$FROM_TS" "TO_TS=$TO_TS" "KEYS=$CH_KEY_LIST")
P14T=$(exec_ch_raw "$P14T_SQL" | sed -n '1p'); P14T=${P14T:-0}
P14S=$((P14C + P14CA + P14PA))
P14DIFF=$((P14T - P14S))
if [ "$P14DIFF" -lt 0 ]; then P14DIFF=$((-P14DIFF)); fi
P14PCT=$(awk "BEGIN{if($P14T > 0) printf \"%.2f\", ($P14DIFF * 100.0 / $P14T); else print 0}")
P14OK=$(awk "BEGIN{print ($P14PCT <= 2.0) ? 1 : 0}")
[ "$P14OK" = "1" ] && rp "Q6: comp($P14C)+cli($P14CA)+prov($P14PA)=$P14S≈total($P14T) diff=${P14DIFF} (${P14PCT}%)" \
    || rf "Q6: sum($P14S)!=total($P14T) diff=${P14DIFF} (${P14PCT}%)"
echo ""

# =====================================================================
# Q7: p15 daily-cost sum = total cost (cross-query consistency)
# =====================================================================
echo "--- Q7: p15 Daily Cost Sum = Total Cost ---"
P15=$(exec_ch 15 A | grep '.')  # p15 rounds each day to 2 decimals, so the series sum drifts from the raw total
P15S=$(printf '%s' "$P15" | awk -F'\t' '{s+=$2} END{print s+0}')
P15T_SQL=$(sql_render tests/dashboard-queries/sum-cost-usage.sql "FROM_TS=$FROM_TS" "TO_TS=$TO_TS" "KEYS=$CH_KEY_LIST" "MODELS=$CH_MODEL_LIST")
P15T=$(exec_ch_raw "$P15T_SQL" | sed -n '1p'); P15T=${P15T:-0}
P7DIFF=$(awk "BEGIN{d=$P15S-$P15T; if(d<0)d=-d; print d}"); P7TOL=$(printf '%s' "$P15" | awk 'END{print (NR+1)*0.005+0.01}')
awk "BEGIN{exit !($P7DIFF < $P7TOL)}" && rp "Q7: cost_sum($P15S)~=total($P15T) diff=$P7DIFF tol=$P7TOL" || rf "Q7: cost_sum($P15S)!=total($P15T) diff=$P7DIFF tol=$P7TOL"
P15BS=$(exec_ch 15 B | grep '.' | awk -F'\t' '{s+=$2} END{print s+0}')
P15BT=$(exec_ch_raw "$(sql_render tests/dashboard-queries/sum-tokens-usage.sql "FROM_TS=$FROM_TS" "TO_TS=$TO_TS" "KEYS=$CH_KEY_LIST" "MODELS=$CH_MODEL_LIST")" | sed -n '1p'); [ "$P15BS" = "${P15BT:-0}" ] && rp "Q7b: token_sum($P15BS)=total(${P15BT:-0})" || rf "Q7b: token_sum($P15BS)!=total(${P15BT:-0})"

# =====================================================================
# Q8: p8 model treemap: one row per model (token volume, spend); the
# top-20 spend sums to the range total within rounding.
# =====================================================================
echo "--- Q8: p8 Model Distribution Consistency ---"
P8D=$(exec_ch 8 A)
P8_ROWS=$(echo "$P8D" | awk 'NF>0 {n++} END {print n+0}')
while IFS=$'\t' read -r m tokens cost reqs rin rcach rout acr human prov; do
    [ -n "$m" ] && rp "Q8: '$m' model name present" || rf "Q8: empty model name"
    echo "$tokens" | grep -qE '^[0-9]+$' && rp "Q8: '$m' tokens integer ($tokens)" || rf "Q8: '$m' tokens malformed: $tokens"
    echo "$cost" | grep -qE '^[0-9]+(\.[0-9]{1,2})?$' && rp "Q8: '$m' cost numeric (\$$cost)" || rf "Q8: '$m' cost malformed: $cost"
    echo "$reqs" | grep -qE '^[0-9]+$' && rp "Q8: '$m' requests integer ($reqs)" || rf "Q8: '$m' requests malformed: $reqs"
    for _pair in "input:$rin" "cached:$rcach" "output:$rout" "avg:$acr"; do
        _name="${_pair%%:*}"; _val="${_pair#*:}"
        if [ "$_val" = '\N' ]; then
            rp "Q8: '$_name' rate for '$m' absent in range (no usage)"
        elif echo "$_val" | grep -qE '^[0-9]+(\.[0-9]+)?$'; then
            rp "Q8: '$_name' rate for '$m' numeric ($_val)"
        else
            rf "Q8: '$_name' rate for '$m' malformed: $_val"
        fi
    done
done < <(echo "$P8D" | grep '.')
P8_DUP=$(echo "$P8D" | grep '.' | cut -f1 | sort | uniq -d | awk 'NF>0 {n++} END {print n+0}')
[ "$P8_DUP" = "0" ] && rp "Q8: p8 returns each model once" || rf "Q8: p8 returned duplicate models"
P8_COST=$(echo "$P8D" | grep '.' | awk -F'\t' '{s+=$3} END{printf "%.2f", s}')
P8T_SQL="$(sql_render tests/dashboard-queries/sum-cost-usage.sql "FROM_TS=$FROM_TS" "TO_TS=$TO_TS" "KEYS=$CH_KEY_LIST" "MODELS=$CH_MODEL_LIST")"
P8T=$(exec_ch_raw "$P8T_SQL" | sed -n '1p'); P8T=${P8T:-0}
P8DIFF=$(awk "BEGIN{d=$P8_COST-$P8T; if(d<0)d=-d; printf \"%.2f\", d}")
P8OK=$(awk "BEGIN{print ($P8DIFF <= 0.25) ? 1 : 0}")
[ "$P8OK" = "1" ] && rp "Q8: p8_spend($P8_COST)≈total($P8T) diff=$P8DIFF (top-20 rounding)" \
    || rf "Q8: p8_spend($P8_COST)!=total($P8T) diff=$P8DIFF"
[ "$P8_ROWS" -gt 0 ] && rp "Q8: p8 returned $P8_ROWS model rows" || rf "Q8: p8 returned no rows"
echo ""

# =====================================================================
# Q9: p10 avg latency in (0, 300); model names non-empty
# =====================================================================
echo "--- Q9: p10 Avg Response Time Range (0, 300) ---"
P10R=$(exec_ch 10 A)
if [ -z "$P10R" ]; then
    rs "Q9: p10 no latency data"
else
    echo "$P10R" | grep '.' | while IFS=$'\t' read -r m lat _; do
        [ -z "$m" ] && { rf "Q9: empty model name lat=$lat"; return; }
        in_range "$lat" 0.001 300 && rp "Q9: '$m' lat=${lat}s in (0,300)" || rf "Q9: '$m' lat=${lat}s out of range"
    done
fi
echo ""

# =====================================================================
# Q10: All Prometheus queries return status=success with >=1 result
# (status=success with 0 results = query valid but no data = broken pipeline)
# =====================================================================
echo "--- Q10: Prometheus Query Execution (all panels, all targets) ---"
while IFS=$'\t' read -r pid ref; do
    resp=$(exec_prom "$pid" "$ref")
    st=$(prom_st "$resp"); cnt=$(prom_cnt "$resp")
    if [ "$st" != "success" ]; then
        rf "Q10: p${pid}-${ref}: status=$st"
    elif [ "$cnt" -lt 1 ]; then
        rf "Q10: p${pid}-${ref}: success but 0 results (APISIX scraping broken?)"
    else
        rp "Q10: p${pid}-${ref}: success ($cnt results)"
    fi
done < <(for df in "${ALL_DASHBOARDS[@]}"; do
    jq -r '.panels[] | select(.datasource.uid == "prometheus") | .id as $pid | .targets[] | [$pid, .refId] | @tsv' "$df"
done)
echo ""

# =====================================================================
# Q11: p4 Error Rate from ClickHouse in [0, 100], and > 0 if 4xx+5xx exist
# =====================================================================
echo "--- Q11: p4 Error Rate (ClickHouse, status >= 400) ---"
P4V=$(exec_ch 4 A | sed -n '1p'); P4V=${P4V:-0}
in_range "$P4V" 0 100 && rp "Q11: error_rate=$P4V in [0,100]" || rf "Q11: error_rate=$P4V out of range"
# Cross-check: count 4xx+5xx errors directly
P4ERR_SQL=$(sql_render tests/dashboard-queries/count-error-request.sql "FROM_TS=$FROM_TS" "TO_TS=$TO_TS" "KEYS=$CH_KEY_LIST")
P4ERR=$(exec_ch_raw "$P4ERR_SQL" | sed -n '1p'); P4ERR=${P4ERR:-0}
if [ "$P4ERR" -gt 0 ]; then
    awk "BEGIN{exit !($P4V > 0)}" && rp "Q11: 4xx+5xx errors=$P4ERR, error_rate=$P4V (>0)" \
        || rf "Q11: 4xx+5xx errors=$P4ERR but error_rate=$P4V (should be >0)"
else
    rp "Q11: no 4xx+5xx errors in range, error_rate=$P4V (0 is correct)"
fi
echo ""

# =====================================================================
# Q12: removed -- p9 (Latency Percentiles) was deleted; it plotted APISIX's
# own sub-5ms overhead, not a useful health signal.
# =====================================================================

# =====================================================================
# Q13: p12 shared dict usage in [0, 100]
# (Stack is running -- no data = broken scraping = FAIL)
# =====================================================================
echo "--- Q13: p12 Shared Dict Usage Range [0,100] ---"
P12K=$(prom_val "$(exec_prom 12 A)")
P12R=$(prom_val "$(exec_prom 12 B)")
for pair in "P12K:key_cache" "P12R:redact_state"; do
    var="${pair%%:*}"; name="${pair##*:}"; val="${!var}"
    if [ -z "$val" ]; then
        rf "Q13: $name no data -- APISIX shared_dict scraping broken"
    else
        in_range "$val" 0 100 && rp "Q13: $name=$val in [0,100]" || rf "Q13: $name=$val out of range"
    fi
done
echo ""

# =====================================================================
# Q14: Single key filter: filtered < all keys (ClickHouse, multiple panels)
# Tests that the ${api_key:singlequote} filter actually narrows results.
# Uses p1 (Total Requests) and p3 (Token Usage) -- both ClickHouse, both
# use the api_key variable. No Prometheus (p1 is ClickHouse now).
# =====================================================================
echo "--- Q14: Single Key Filter (filtered < all, ClickHouse) ---"
SK=$(echo "$ALL_KEYS" | sed -n '1p')
if [ -z "$SK" ] || [ "$SK" = "unknown" ]; then
    rf "Q14: no keys available (cannot test filter)"
else
    SKL="'$SK'"
    # p1 Total Requests: single key vs all keys
    P1_SINGLE=$(exec_ch_raw "$(sub_ch "$(get_ch_sql 1 A)" "$SKL")")
    P1_SINGLE=${P1_SINGLE:-0}
    P1_ALL=$(exec_ch 1 A | sed -n '1p'); P1_ALL=${P1_ALL:-0}
    [ "$P1_SINGLE" -lt "$P1_ALL" ] \
        && rp "Q14: p1 single_key($P1_SINGLE) < all_keys($P1_ALL)" \
        || rf "Q14: p1 single($P1_SINGLE) >= all($P1_ALL) -- filter not narrowing"

    # p3 Token Usage: single key total tokens < all keys total tokens
    P3_CTE=$(get_ch_sql 3 A | sed -n '/^WITH totals AS/,/^)/p' | sed '$ s/,$//')
    P3_SINGLE=$(exec_ch_raw "$(sub_ch "$(sql_render tests/dashboard-queries/p3-raw-total.sql "CTE=$P3_CTE")" "$SKL" "$CH_MODEL_LIST")" | cut -f1)
    P3_SINGLE=${P3_SINGLE:-0}
    [ "$P3_SINGLE" -lt "$PT" ] \
        && rp "Q14: p3 single_key_tokens($P3_SINGLE) < all_tokens($PT)" \
        || rf "Q14: p3 single($P3_SINGLE) >= all($PT) -- filter not narrowing"

    # p4 Error Rate: single key query returns HTTP 200 (filter doesn't break SQL)
    P4_SQL=$(sub_ch "$(get_ch_sql 4 A)" "$SKL")
    P4_HC_RC=0
    P4_HC=$(ch_code "$P4_SQL" 30) || { P4_HC_RC=$?; P4_HC="000"; }
    [ "$P4_HC" = "200" ] && rp "Q14: p4 single_key HTTP 200" || rf "Q14: p4 single_key HTTP $P4_HC"
fi
echo ""

# =====================================================================
# Q15: Single model filter: no SQL error (HTTP 200)
# =====================================================================
echo "--- Q15: Single Model Filter (HTTP 200) ---"
SM=$(echo "$ALL_MODELS" | sed -n '1p')
if [ -n "$SM" ] && [ "$SM" != "unknown" ]; then
    SML="'$SM'"
    for pid_ref in "3:A" "8:A" "15:A"; do
        pid="${pid_ref%%:*}"; ref="${pid_ref##*:}"
        sql=$(sub_ch "$(get_ch_sql "$pid" "$ref")" "$CH_KEY_LIST" "$SML")
        hc_RC=0
        hc=$(ch_code "$sql" 30) || { hc_RC=$?; hc="000"; }
        [ "$hc" = "200" ] && rp "Q15: p${pid}-${ref} single model HTTP 200" || rf "Q15: p${pid}-${ref} single model HTTP $hc"
    done
else
    rs "Q15: no models available"
fi
echo ""

# =====================================================================
# Q16: Dashboard macro verification (no $__conditionalAll, no allValue, UNION)
# Checks all 3 dashboards; templating is identical so api_key/model checks
# only need one file (use cost-usage as canonical).
# =====================================================================
echo "--- Q16: Dashboard Macro Verification ---"
CA=0
for df in "${ALL_DASHBOARDS[@]}"; do
    c_RC=0
    c=$(jq '[.panels[].targets[]|(.rawSql//.expr//"")|select(.!=null)|select(test("\\$\\$__conditionalAll"))]|length' "$df" ) || { c_RC=$?; c="0"; }
    CA=$((CA + c))
done
[ "$CA" = "0" ] && rp "Q16: no \$__conditionalAll (all 3 dashboards)" || rf "Q16: $CA conditionalAll macros found"
AK_RC=0
AK=$(jq -r '[.templating.list[]|select(.name=="api_key")]|if length==0 then "error" else (.[0].allValue|if .==null or .=="" then "None" else . end) end' "$COST_USAGE_FILE" ) || { AK_RC=$?; AK="error"; }
[ "$AK" = "None" ] && rp "Q16: api_key no allValue" || rf "Q16: api_key allValue=$AK"
MQ_RC=0
MQ=$(jq -r '[.templating.list[]|select(.name=="model")]|if length==0 then "error" else (.[0].query|ascii_upcase|if test("UNION") then "union" else "single" end) end' "$COST_USAGE_FILE" ) || { MQ_RC=$?; MQ="error"; }
[ "$MQ" = "union" ] && rp "Q16: model variable UNIONs both tables" || rf "Q16: model variable no UNION"
echo ""

# =====================================================================
# Summary
# =====================================================================
echo ""
echo "Dashboard query tests: $pass passed, $fail failed, $skip skipped"
[ "$fail" -gt 0 ] && exit 1 || exit 0
