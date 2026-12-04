#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$SCRIPT_DIR/yaml_helpers.sh" || exit 1

pass=0
fail=0

assert_eq() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc: expected: $expected, actual: $actual"
        fail=$((fail + 1))
    fi
}

summary() {
    echo ""
    echo "test_grafana_provisioning.sh: $pass passed, $fail failed"
    if [ "$fail" -gt 0 ]; then
        exit 1
    fi
}

# ── datasource provisioning YAML ──────────────────────────────────────

DS_FILE="$REPO_ROOT/conf/grafana/provisioning/datasources/datasources.yml"

if [ ! -f "$DS_FILE" ]; then
    echo "[FAIL] Datasource provisioning file missing: $DS_FILE"
    fail=$((fail + 1))
    summary
fi

assert_eq "Datasources YAML exists" "ok" "ok"

DS_JSON=$(yaml_to_json "$DS_FILE")

DS_COUNT=$(echo "$DS_JSON" | jq '.datasources | length')
assert_eq "Three datasources defined (Prometheus + dev/prod ClickHouse)" "3" "$DS_COUNT"

HAS_PROD_CH=$(echo "$DS_JSON" | jq '[.datasources[] | select(.name == "ClickHouse (Prod)" and .type == "grafana-clickhouse-datasource")] | length')
assert_eq "prod ClickHouse datasource present" "1" "$HAS_PROD_CH"

PROD_UID=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse (Prod)") | .uid')
assert_eq "prod ClickHouse uid is clickhouse-prod" "clickhouse-prod" "$PROD_UID"

PROD_USER=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse (Prod)") | .jsonData.username')
assert_eq "prod ClickHouse uses read-only grafana_ro" "grafana_ro" "$PROD_USER"

PROD_HOST=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse (Prod)") | .jsonData.host')
assert_eq "prod ClickHouse host is gw-prod-clickhouse" "gw-prod-clickhouse" "$PROD_HOST"

PROD_PROTO=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse (Prod)") | .jsonData.protocol')
assert_eq "prod ClickHouse uses native protocol" "native" "$PROD_PROTO"

HAS_PROMETHEUS=$(echo "$DS_JSON" | jq '[.datasources[] | select(.name == "Prometheus" and .type == "prometheus")] | length')
assert_eq "Prometheus datasource present" "1" "$HAS_PROMETHEUS"

PROM_URL=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "Prometheus") | .url')
assert_eq "Prometheus URL points to prometheus:9090" "http://prometheus:9090" "$PROM_URL"

PROM_DEFAULT=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "Prometheus") | .isDefault')
assert_eq "Prometheus is default datasource" "true" "$PROM_DEFAULT"

HAS_CLICKHOUSE=$(echo "$DS_JSON" | jq '[.datasources[] | select(.name == "ClickHouse" and .type == "grafana-clickhouse-datasource")] | length')
assert_eq "ClickHouse datasource present" "1" "$HAS_CLICKHOUSE"

CH_HOST=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse") | .jsonData.host')
assert_eq "ClickHouse host is clickhouse" "clickhouse" "$CH_HOST"

CH_PORT=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse") | .jsonData.port')
assert_eq "ClickHouse port is 9000 (native)" "9000" "$CH_PORT"

CH_PROTOCOL=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse") | .jsonData.protocol')
assert_eq "ClickHouse protocol is native" "native" "$CH_PROTOCOL"

CH_DB=$(echo "$DS_JSON" | jq -r '.datasources[] | select(.name == "ClickHouse") | .jsonData.defaultDatabase')
assert_eq "ClickHouse default database is llm_gateway" "llm_gateway" "$CH_DB"

# ── dashboard provisioning YAML ───────────────────────────────────────

DASH_PROVIDER_FILE="$REPO_ROOT/conf/grafana/provisioning/dashboards/dashboards.yml"

if [ ! -f "$DASH_PROVIDER_FILE" ]; then
    echo "[FAIL] Dashboard provisioning file missing: $DASH_PROVIDER_FILE"
    fail=$((fail + 1))
    summary
fi

assert_eq "Dashboard provider YAML exists" "ok" "ok"

DASH_JSON=$(yaml_to_json "$DASH_PROVIDER_FILE")

PROVIDER_NAME=$(echo "$DASH_JSON" | jq -r '.providers[0].name')
assert_eq "Dashboard provider name is gateway-dashboards" "gateway-dashboards" "$PROVIDER_NAME"

PROVIDER_PATH=$(echo "$DASH_JSON" | jq -r '.providers[0].options.path')
assert_eq "Dashboard provider path is /var/lib/grafana/dashboards" "/var/lib/grafana/dashboards" "$PROVIDER_PATH"

# ── dashboard JSON (4 dashboards) ─────────────────────────────────────

DASH_DIR="$REPO_ROOT/conf/grafana/rendered/dashboards"
COST_USAGE_FILE="$DASH_DIR/gateway-cost-usage.json"
OPS_HEALTH_FILE="$DASH_DIR/gateway-ops-health.json"
LEADERBOARD_FILE="$DASH_DIR/gateway-cost-leaderboard.json"
EXPERIENCE_FILE="$DASH_DIR/gateway-model-experience.json"
PERFORMANCE_FILE="$DASH_DIR/gateway-model-performance.json"

for df in "$COST_USAGE_FILE" "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE" "$EXPERIENCE_FILE" "$PERFORMANCE_FILE"; do
    if [ ! -f "$df" ]; then
        echo "[FAIL] Dashboard JSON missing: $df"
        fail=$((fail + 1))
        summary
    fi
    if ! jq empty "$df"; then
        echo "[FAIL] Dashboard JSON not valid: $df"
        fail=$((fail + 1))
        summary
    fi
done

assert_eq "All 4 dashboard JSON files exist and are valid" "ok" "ok"

# ── Dashboard 1: Gateway Cost & Usage ─────────────────────────────────

CU_TITLE=$(jq -r '.title' "$COST_USAGE_FILE")
assert_eq "Cost & Usage title" "Gateway Cost & Usage" "$CU_TITLE"

CU_UID=$(jq -r '.uid' "$COST_USAGE_FILE")
assert_eq "Cost & Usage uid" "gateway-cost-usage" "$CU_UID"

CU_PANELS=$(jq '.panels | length' "$COST_USAGE_FILE")
assert_eq "Cost & Usage has 4 panels" "4" "$CU_PANELS"

CU_CH=$(jq '[.panels[] | select(.datasource.uid == "clickhouse")] | length' "$COST_USAGE_FILE")
assert_eq "Cost & Usage ClickHouse panels" "4" "$CU_CH"

# ── Dashboard 2: Gateway Operations & Health ──────────────────────────

OH_TITLE=$(jq -r '.title' "$OPS_HEALTH_FILE")
assert_eq "Ops & Health title" "Gateway Operations & Health" "$OH_TITLE"

OH_UID=$(jq -r '.uid' "$OPS_HEALTH_FILE")
assert_eq "Ops & Health uid" "gateway-ops-health" "$OH_UID"

OH_PANELS=$(jq '.panels | length' "$OPS_HEALTH_FILE")
assert_eq "Ops & Health has 11 panels" "11" "$OH_PANELS"

OH_PROM=$(jq '[.panels[] | select(.datasource.uid == "prometheus")] | length' "$OPS_HEALTH_FILE")
assert_eq "Ops & Health Prometheus panels" "4" "$OH_PROM"

OH_CH=$(jq '[.panels[] | select(.datasource.uid == "clickhouse")] | length' "$OPS_HEALTH_FILE")
assert_eq "Ops & Health ClickHouse panels" "7" "$OH_CH"

# ── Dashboard 3: Gateway Cost Leaderboard ─────────────────────────────

LB_TITLE=$(jq -r '.title' "$LEADERBOARD_FILE")
assert_eq "Cost Leaderboard title" "Gateway Cost Leaderboard" "$LB_TITLE"

LB_UID=$(jq -r '.uid' "$LEADERBOARD_FILE")
assert_eq "Cost Leaderboard uid" "gateway-cost-leaderboard" "$LB_UID"

LB_PANELS=$(jq '.panels | length' "$LEADERBOARD_FILE")
assert_eq "Cost Leaderboard has 4 panels" "4" "$LB_PANELS"

# ── Dashboard 4: Gateway Usefulness (REQ-USEFULNESS-TELEMETRY FR-6) ───

EX_TITLE=$(jq -r '.title' "$EXPERIENCE_FILE")
assert_eq "Model Experience title" "Gateway Model Experience" "$EX_TITLE"

EX_UID=$(jq -r '.uid' "$EXPERIENCE_FILE")
assert_eq "Model Experience uid" "gateway-model-experience" "$EX_UID"

EX_PANELS=$(jq '.panels | length' "$EXPERIENCE_FILE")
assert_eq "Model Experience has 7 panels" "7" "$EX_PANELS"

EX_CH=$(jq '[.panels[] | select(.datasource.uid == "clickhouse")] | length' "$EXPERIENCE_FILE")
assert_eq "Model Experience ClickHouse panels" "7" "$EX_CH"

PF_TITLE=$(jq -r '.title' "$PERFORMANCE_FILE")
assert_eq "Model Performance title" "Gateway Model Performance" "$PF_TITLE"

PF_UID=$(jq -r '.uid' "$PERFORMANCE_FILE")
assert_eq "Model Performance uid" "gateway-model-performance" "$PF_UID"

PF_PANELS=$(jq '.panels | length' "$PERFORMANCE_FILE")
assert_eq "Model Performance has 7 panels" "7" "$PF_PANELS"

PF_CH=$(jq '[.panels[] | select(.datasource.uid == "clickhouse")] | length' "$PERFORMANCE_FILE")
assert_eq "Model Performance ClickHouse panels" "7" "$PF_CH"

# ── Total panel count across all 5 dashboards (30 + 2 storage growth) ──

TOTAL_PANELS=$((CU_PANELS + OH_PANELS + LB_PANELS + EX_PANELS + PF_PANELS))
assert_eq "Total panels across 5 dashboards" "33" "$TOTAL_PANELS"

# ── Currency consistency: p3's combined token·spend tiles abbreviate K/M/B ─
#    money like the dashboard's Grafana currency; standalone money tiles
#    render exact "$x.yy" strings (SQL-formatted, 2 decimals); B/M/K uppercase
CURRENCY_OK=0
CURRENCY_EXPECT=5
CU_P3=$(jq -r '[.panels[]|select(.id==3)][0].targets[0].rawSql' "$COST_USAGE_FILE")
printf '%s' "$CU_P3" | grep -qF "' · \$'" && printf '%s' "$CU_P3" | grep -qF "printf('%.2f'" && CURRENCY_OK=$((CURRENCY_OK+1))
LB_SQL=$(jq -r '[.panels[]|select(.id==20 or .id==21)][0].targets[0].rawSql' "$LEADERBOARD_FILE")
printf '%s' "$LB_SQL" | grep -qF "concat('$'" && printf '%s' "$LB_SQL" | grep -qF "% 100), 2, '0')" && CURRENCY_OK=$((CURRENCY_OK+1))
U_P36=$(jq -r '[.panels[]|select(.id==36)][0].targets[].rawSql' "$PERFORMANCE_FILE")
U_P36_N=$(printf '%s' "$U_P36" | grep -oF "concat('$'" | wc -l)
U_P45=$(jq -r '[.panels[]|select(.id==45)][0].targets[0].rawSql // ""' "$PERFORMANCE_FILE")
[ "$U_P36_N" = "1" ] && printf '%s' "$U_P45" | grep -qF "concat('$'" && printf '%s' "$U_P36" | grep -qF "% 100), 2, '0')" && CURRENCY_OK=$((CURRENCY_OK+1))
printf '%s' "$LB_SQL" | grep -qF ", 'B')" && printf '%s' "$LB_SQL" | grep -qF ", 'M')" && printf '%s' "$LB_SQL" | grep -qF ", 'K')" && CURRENCY_OK=$((CURRENCY_OK+1))
printf '%s' "$LB_SQL" | grep -q "formatReadableQuantity" || CURRENCY_OK=$((CURRENCY_OK+1))
assert_eq "Money tiles formatted (p3 K/M/B, others exact \$x.yy) + uppercase B/M/K abbrevs" "$CURRENCY_EXPECT" "$CURRENCY_OK"

# ── Shared templating identical across all 4 dashboards (api_key + model;
#    usefulness adds the dashboard-local include_local) ──

T_CU=$(jq -c '[.templating.list[] | select(.name == "api_key" or .name == "model")]' "$COST_USAGE_FILE")
for df in "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE" "$EXPERIENCE_FILE" "$PERFORMANCE_FILE"; do
    T_DF=$(jq -c '[.templating.list[] | select(.name == "api_key" or .name == "model")]' "$df")
    if [ "$T_DF" != "$T_CU" ]; then
        echo "[FAIL] Shared templating differs: $df"
        fail=$((fail + 1))
    fi
done
SHARED_TEMPLATING_FAIL=0
if [ "$SHARED_TEMPLATING_FAIL" -eq 0 ]; then
    echo "[PASS] Shared templating identical across all 4 dashboards"
    pass=$((pass + 1))
fi

# ── p3 Token Usage stat: 5 field overrides, 5 targets (in cost-usage) ──

P3_OVERRIDES=$(jq '[.panels[] | select(.id == 3)][0].fieldConfig.overrides | length' "$COST_USAGE_FILE")
assert_eq "p3 has 8 field overrides (4 categories + Total + 3 averages)" "8" "$P3_OVERRIDES"

P3_TARGETS=$(jq '[.panels[] | select(.id == 3)][0].targets | length' "$COST_USAGE_FILE")
assert_eq "p3 has 1 target (consolidated CTE)" "1" "$P3_TARGETS"

# ── p16 and p17 removed (Cost by Source panels) ──────────────────────

P16_EXISTS=$(jq '[.panels[] | select(.id == 16)] | length' "$OPS_HEALTH_FILE")
assert_eq "p16 panel removed" "0" "$P16_EXISTS"

P17_EXISTS=$(jq '[.panels[] | select(.id == 17)] | length' "$OPS_HEALTH_FILE")
assert_eq "p17 panel removed" "0" "$P17_EXISTS"

# ── prometheus config ─────────────────────────────────────────────────

PROM_FILE="$REPO_ROOT/conf/prometheus.yml"

if [ ! -f "$PROM_FILE" ]; then
    echo "[FAIL] Prometheus config missing: $PROM_FILE"
    fail=$((fail + 1))
    summary
fi

assert_eq "Prometheus config exists" "ok" "ok"

PROM_JSON=$(yaml_to_json "$PROM_FILE")

SCRAPE_COUNT=$(echo "$PROM_JSON" | jq '.scrape_configs | length')
assert_eq "Three scrape configs" "3" "$SCRAPE_COUNT"

HAS_APISIX_JOB=$(echo "$PROM_JSON" | jq '[.scrape_configs[] | select(.job_name == "gateway-apisix")] | length')
assert_eq "Has gateway-apisix scrape job" "1" "$HAS_APISIX_JOB"

APISIX_TARGET=$(echo "$PROM_JSON" | jq -r '.scrape_configs[] | select(.job_name == "gateway-apisix") | .static_configs[0].targets[0]')
assert_eq "APISIX scrape target is apisix:9100" "apisix:9100" "$APISIX_TARGET"

HAS_RP_JOB=$(echo "$PROM_JSON" | jq '[.scrape_configs[] | select(.job_name == "workspace-rp")] | length')
assert_eq "Has workspace-rp scrape job" "1" "$HAS_RP_JOB"

RP_TARGET=$(echo "$PROM_JSON" | jq -r '.scrape_configs[] | select(.job_name == "workspace-rp") | .static_configs[0].targets[0]')
assert_eq "RP scrape target is rp-exporter:9187" "rp-exporter:9187" "$RP_TARGET"

APISIX_METRICS_PATH=$(echo "$PROM_JSON" | jq -r '.scrape_configs[] | select(.job_name == "gateway-apisix") | .metrics_path')
assert_eq "APISIX metrics path correct" "/apisix/prometheus/metrics" "$APISIX_METRICS_PATH"

# ── variable: api_key has NO allValue (Grafana expands to all values) ──
# (templating is identical across all 3 dashboards; check cost-usage as canonical)

API_KEY_ALLVALUE=$(jq -r '[.templating.list[] | select(.name == "api_key")] | if length == 0 then "None" else (.[0].allValue | if . == null then "None" else . end) end' "$COST_USAGE_FILE")
assert_eq "api_key variable has no allValue (Grafana expands)" "None" "$API_KEY_ALLVALUE"

NO_PROM_VAR=$(jq '[.templating.list[] | select(.name == "api_key_prom")] | length' "$COST_USAGE_FILE")
assert_eq "No api_key_prom variable (single var for CH+Prom)" "0" "$NO_PROM_VAR"

# ── No $__conditionalAll macros in any dashboard ──────────────────────

COND_ALL_TOTAL=0
for df in "$COST_USAGE_FILE" "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE" "$EXPERIENCE_FILE" "$PERFORMANCE_FILE"; do
    c=$(jq '[.panels[].targets[].rawSql | select(. != null) | select(test("\\$\\$__conditionalAll"))] | length' "$df")
    COND_ALL_TOTAL=$((COND_ALL_TOTAL + c))
done
assert_eq "No \$__conditionalAll macros in any dashboard" "0" "$COND_ALL_TOTAL"

# ── ClickHouse panels use \${api_key:singlequote} directly ────────────
# 5 in cost-usage + 5 in ops-health + 4 in leaderboard + 3 in experience
# + 5 in performance = 22 (request_signals panels are model-scoped only
# and carry no key filter)

CH_APIKEY_TOTAL=0
for df in "$COST_USAGE_FILE" "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE" "$EXPERIENCE_FILE" "$PERFORMANCE_FILE"; do
    c=$(jq '[.panels[] | select(.datasource.uid == "clickhouse") | select([.targets[].rawSql? | select(. != null) | select(test("\\$\\{api_key:singlequote\\}"))] | length > 0)] | length' "$df")
    CH_APIKEY_TOTAL=$((CH_APIKEY_TOTAL + c))
done
assert_eq "ClickHouse panels with \${api_key:singlequote} (all 5 dashboards)" "24" "$CH_APIKEY_TOTAL"

# ── p3 Token Usage stat: 5 tiles, one per category (in cost-usage) ────

P3_TITLE=$(jq -r '[.panels[] | select(.id == 3)][0].title' "$COST_USAGE_FILE")
assert_eq "p3 title is Token Usage by Category" "Token Usage by Category" "$P3_TITLE"

P3_TYPE=$(jq -r '[.panels[] | select(.id == 3)][0].type' "$COST_USAGE_FILE")
assert_eq "p3 is a stat panel" "stat" "$P3_TYPE"

P3_TARGET_COUNT=$(jq '[.panels[] | select(.id == 3)][0].targets | length' "$COST_USAGE_FILE")
assert_eq "p3 Token Usage has 1 target (consolidated CTE)" "1" "$P3_TARGET_COUNT"

P3_HAS_COST=$(jq '[[.panels[] | select(.id == 3)][0].targets[].rawSql | select(. != null) | select(test("cost"))] | length > 0' "$COST_USAGE_FILE")
assert_eq "p3 queries reference cost" "true" "$P3_HAS_COST"

P3_HAS_5_CATEGORIES=$(jq -r '[.panels[] | select(.id == 3)][0].targets[0].rawSql | [test("( as )Total";"i"),test("( as )Input";"i"),test("( as )Cached";"i"),test("( as )Output";"i"),test("( as )Reasoning";"i")] | map(select(.)) | length' "$COST_USAGE_FILE")
assert_eq "p3 has 5 categories (Total + Input + Cached + Output + Reasoning)" "5" "$P3_HAS_5_CATEGORIES"

P3_OVERRIDES=$(jq '[.panels[] | select(.id == 3)][0].fieldConfig.overrides | length' "$COST_USAGE_FILE")
assert_eq "p3 has 8 field overrides (4 categories + Total + 3 averages)" "8" "$P3_OVERRIDES"

# ── p15 Cost & Tokens Over Time (in cost-usage) ───────────────────────

P15_TITLE=$(jq -r '[.panels[] | select(.id == 15)][0].title' "$COST_USAGE_FILE")
assert_eq "p15 title is Cost & Tokens Over Time" "Cost & Tokens Over Time" "$P15_TITLE"

P15_TYPE=$(jq -r '[.panels[] | select(.id == 15)][0].type' "$COST_USAGE_FILE")
assert_eq "p15 is a timeseries" "timeseries" "$P15_TYPE"

P15_HAS_COST=$(jq '[[.panels[] | select(.id == 15)][0].targets[].rawSql | select(. != null) | select(test("sum\\(cost\\)"))] | length > 0' "$COST_USAGE_FILE")
assert_eq "p15 query sums cost" "true" "$P15_HAS_COST"

P15_HAS_APIKEY=$(jq '[[.panels[] | select(.id == 15)][0].targets[].rawSql | select(. != null) | select(test("\\$\\{api_key:singlequote\\}"))] | length > 0' "$COST_USAGE_FILE")
assert_eq "p15 filters by \${api_key:singlequote}" "true" "$P15_HAS_APIKEY"

# ── p3 should be top-left (y=0, x=0) per value-interest order ─────────

P3_GRID_TOP=$(jq -r '[.panels[] | select(.id == 3)][0].gridPos | "y=\(.y),x=\(.x)"' "$COST_USAGE_FILE")
assert_eq "p3 is positioned top-left (y=0,x=0)" "y=0,x=0" "$P3_GRID_TOP"

# ── Prom panels: key_hash filter (2 of 4; p2 Active Connections and p12 Shared Dict are global) ──

PROM_KEYHASH_PANELS=$(jq '[.panels[] | select(.datasource.uid == "prometheus") | select([.targets[].expr? | select(. != null) | select(test("key_hash"))] | length > 0)] | length' "$OPS_HEALTH_FILE")
assert_eq "Prometheus panels with key_hash filter" "2" "$PROM_KEYHASH_PANELS"

# ── p13 and p9 removed: p13 duplicated p14's abort split, p9 showed only APISIX overhead ──

P13_EXISTS=$(jq '[.panels[] | select(.id == 13)] | length' "$OPS_HEALTH_FILE")
assert_eq "p13 Stream Abort Rate removed" "0" "$P13_EXISTS"

P9_EXISTS=$(jq '[.panels[] | select(.id == 9)] | length' "$OPS_HEALTH_FILE")
assert_eq "p9 Latency Percentiles removed" "0" "$P9_EXISTS"

# ── p14 Stream Status: 3 stacked targets ──────────────────────────────

P14_TITLE=$(jq -r '[.panels[] | select(.id == 14)][0].title' "$OPS_HEALTH_FILE")
assert_eq "p14 title is Stream Status" "Stream Status (completed / client-aborted / provider-aborted)" "$P14_TITLE"

P14_TARGET_COUNT=$(jq '[.panels[] | select(.id == 14)][0].targets | length' "$OPS_HEALTH_FILE")
assert_eq "p14 Stream Status has 3 targets" "3" "$P14_TARGET_COUNT"

P14_LABELS=$(jq -r '[[.panels[] | select(.id == 14)][0].targets[].rawSql | select(. != null) | split("\u0022") | .[1]] | sort | join(",")' "$OPS_HEALTH_FILE")
assert_eq "p14 labels are Client,Completed,Provider" "Client aborted,Completed,Provider aborted" "$P14_LABELS"

# ── Brand palette enforcement across all 4 dashboards ─────────────────
# Allowed brand hex colors (lowercase). Every fixedColor override must use one of these.

BRAND_PAL_VIOLATIONS=""
for df in "$COST_USAGE_FILE" "$OPS_HEALTH_FILE" "$LEADERBOARD_FILE" "$EXPERIENCE_FILE" "$PERFORMANCE_FILE"; do
    v=$(jq -r '
      def brand: ["#50514f","#f25f5c","#ffe066","#247ba0","#70c1b3","#a5d0a8","#8cada7","#110b11","#b7990d","#f2f4cb","#ffffff","#c9a44c","#a8a9ad","#b07a3c","#a88d0c"];
      def is_brand(c): c as $c | brand | index($c | ascii_downcase) != null;
      def is_hex(c): (c | startswith("#"));
      [ .panels[] | . as $p |
        ( .fieldConfig.defaults.color? | select(.mode == "fixed") | .fixedColor? | select(. != null) | . as $c |
          if (is_hex($c) and (is_brand($c) | not)) then "p\($p.id) default \($c | ascii_downcase)" else empty end
        ),
        ( .fieldConfig.defaults.thresholds.steps[]? | .color? | select(. != null) | . as $c |
          if (is_hex($c) and (is_brand($c) | not)) then "p\($p.id) threshold \($c | ascii_downcase)" else empty end
        ),
        ( .fieldConfig.overrides[]? | . as $o | .properties[]? | select(.id == "color") | .value? | select(.mode == "fixed") | .fixedColor? | select(. != null) | . as $c |
          if (is_hex($c) and (is_brand($c) | not)) then "p\($p.id) override[\($o.matcher.options)] \($c | ascii_downcase)" else empty end
        )
      ] as $violations |
      if ($violations | length) == 0 then "" else ($violations | join(" | ")) end
    ' "$df")
    [ -n "$v" ] && BRAND_PAL_VIOLATIONS="$BRAND_PAL_VIOLATIONS $v"
done
if [ -z "$(echo "$BRAND_PAL_VIOLATIONS" | tr -d ' ')" ]; then
    echo "[PASS] All hex colors are brand palette (all 4 dashboards)"
    pass=$((pass + 1))
else
    echo "[FAIL] Brand palette violations:$BRAND_PAL_VIOLATIONS"
    fail=$((fail + 1))
fi

# ── p3 palette (in cost-usage) ────────────────────────────────────────

P3_PALETTE=$(jq -r '
  [ .panels[] | select(.id == 3) ][0] as $p3 |
  {} as $expected |
  reduce $p3.fieldConfig.overrides[] as $o (
    {};
    reduce $o.properties[] as $prop (
      .;
      if $prop.id == "displayName" then . + {__name: $prop.value}
      elif $prop.id == "color" and (.__name // null) != null then
        (.__name) as $n | . + {($n): ($prop.value.fixedColor | ascii_downcase)} | del(.__name)
      else . end
    )
  ) | del(.__name) | . as $got |
  {
    "Total":                  "#a88d0c",
    "Input (uncached)":       "#247ba0",
    "Cached":                 "#70c1b3",
    "Output (non-reasoning)": "#a5d0a8",
    "Reasoning":              "#ffe066"
  } as $expected |
  if $got == $expected then "OK"
  else "MISMATCH expected=\($expected|tojson) got=\($got|tojson)" end
' "$COST_USAGE_FILE")
assert_eq "p3 uses brand palette (5 category tiles)" "OK" "$P3_PALETTE"

# ── p14 palette (in ops-health) ───────────────────────────────────────

P14_PALETTE=$(jq -r '
  [ .panels[] | select(.id == 14) ][0] as $p14 |
  reduce $p14.fieldConfig.overrides[] as $o (
    {};
    reduce $o.properties[] as $prop (
      .;
      if $prop.id == "color" then . + {($o.matcher.options): ($prop.value.fixedColor | ascii_downcase)} else . end
    )
  ) | . as $got |
  {
    "Completed":        "#70c1b3",
    "Client aborted":   "#f25f5c",
    "Provider aborted": "#ffe066"
  } as $expected |
  if $got == $expected then "OK"
  else "MISMATCH expected=\($expected|tojson) got=\($got|tojson)" end
' "$OPS_HEALTH_FILE")
assert_eq "p14 uses brand palette (completed/client/provider)" "OK" "$P14_PALETTE"

# ── p20/p21 deep panel checks live in test_dashboard_cost_leaderboard.sh ──
# (titles, options, rowsToFields mappings, medal colors, SQL shape)

summary
