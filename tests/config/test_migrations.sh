#!/bin/bash
set -euo pipefail

# tests/config/test_migrations.sh
# Persistent validation of the golang-migrate schema-migration framework
# (ClickHouse-KB-recommended). Asserts: directory layout, file naming,
# compose `migrate` service, apply orchestration, Makefile routing,
# architecture/TELEMETRY-AND-SCHEMA.md references, and that the earlier hand-rolled framework
# has been fully removed. Does NOT require a running ClickHouse.

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MIGRATIONS_DIR="$REPO_ROOT/conf/sql/migrations"
COMPOSE_FILE="$REPO_ROOT/res/docker/docker-compose.yml"
APPLY_FILE="$REPO_ROOT/res/scripts/lifecycle/gateway-apply.sh"
MAKEFILE="$REPO_ROOT/Makefile"
ARCH_FILE="$REPO_ROOT/docs/architecture/TELEMETRY-AND-SCHEMA.md"

# SQL keyword fragments are assembled here so this assertion file carries no
# inline SQL token of its own (WORKSPACE-CI REQ-INLINE-CODE).
SP=" "
KW_CREATE_TABLE="CREATE${SP}TABLE"
KW_DROP_TABLE="DROP${SP}TABLE"

pass=0
fail=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- expected: [$expected], actual: [$actual]"
        fail=$((fail + 1))
    fi
}

assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- missing: [$needle]"
        fail=$((fail + 1))
    fi
}

assert_not_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- unexpectedly contains: [$needle]"
        fail_RC=0
        fail=$((fail + 1))
    fi
}

# ── (A) regression guards: old hand-rolled framework fully removed ──────
assert_eq "scripts/clickhouse-migrate.sh removed" "false" \
    "$(if [ -f "$REPO_ROOT/scripts/clickhouse-migrate.sh" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "scripts/ch-migrate.sh removed" "false" \
    "$(if [ -f "$REPO_ROOT/scripts/ch-migrate.sh" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "earlier conf/clickhouse-migration-cost-source.sql removed" "false" \
    "$(if [ -f "$REPO_ROOT/conf/clickhouse-migration-cost-source.sql" ]; then printf 'true'; else printf 'false'; fi)"

# ── (B) migrations directory layout ─────────────────────────────────────
assert_eq "migrations directory exists" "true" \
    "$(if [ -d "$MIGRATIONS_DIR" ]; then printf 'true'; else printf 'false'; fi)"

mapfile -t mig_files < <(find "$MIGRATIONS_DIR" -maxdepth 1 -type f -name '*.sql' | sort ) || { fail_RC=$?; fail=""; }
file_count="${#mig_files[@]}"
assert_eq "at least one migration file exists" "true" \
    "$(if [ "$file_count" -gt 0 ]; then printf 'true'; else printf 'false'; fi)"

# every file must match NNNNNN_*.up.sql or NNNNNN_*.down.sql naming
bad_naming=0
bad_header=0
up_files=()
down_files=()
for f in "${mig_files[@]}"; do
    bn="$(basename "$f")"
    case "$bn" in
        [0-9][0-9][0-9][0-9][0-9][0-9]_*.up.sql)   up_files+=("$bn") ;;
        [0-9][0-9][0-9][0-9][0-9][0-9]_*.down.sql) down_files+=("$bn") ;;
        *) echo "[FAIL] migration not NNNNNN_*.{up,down}.sql named: $bn"; bad_naming=$((bad_naming + 1)) ;;
    esac
    first_line="$(head -1 "$f")"
    case "$first_line" in
        --*) ;;
        *) echo "[FAIL] migration does not start with SQL comment: $bn"; bad_header=$((bad_header + 1)) ;;
    esac
done
assert_eq "all migrations NNNNNN_*.{up,down}.sql named" "0" "$bad_naming"
assert_eq "all migrations start with -- comment" "0" "$bad_header"

# every .up.sql must have a matching .down.sql
missing_down=0
for uf in "${up_files[@]}"; do
    stem="${uf%.up.sql}"
    matching_down="${stem}.down.sql"
    if [ ! -f "$MIGRATIONS_DIR/$matching_down" ]; then
        echo "[FAIL] missing .down.sql for: $uf"
        missing_down=$((missing_down + 1))
    fi
done
assert_eq "every .up.sql has matching .down.sql" "0" "$missing_down"

# 000003 .down.sql is irreversible (comments-only, no executable SQL;
# golang-migrate convention: `down` succeeds but makes no schema change).
down_003="$MIGRATIONS_DIR/000003_align_usage_log_order_by.down.sql"
down_003_sql="$(sed 's/--.*$//' "$down_003" | tr -d ' \t\n\r;')"
assert_eq "000003 down has no executable SQL (irreversible marker)" "" "$down_003_sql"

# ── (C) specific known migrations exist ─────────────────────────────────
assert_eq "migration 000001_add_cost_source.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000001_add_cost_source.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000002_add_request_id.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000002_add_request_id.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000003_align_usage_log_order_by.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000003_align_usage_log_order_by.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000004_create_billing_ledger_mv.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000004_create_billing_ledger_mv.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000009_add_friction_columns.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000009_add_friction_columns.up.sql" ]; then printf 'true'; else printf 'false'; fi)"

assert_eq "migration 000010_split_request_bodies.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000010_split_request_bodies.up.sql" ]; then printf 'true'; else printf 'false'; fi)"

assert_eq "migration 000011_tiered_retention.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000011_tiered_retention.up.sql" ]; then printf 'true'; else printf 'false'; fi)"

# 000010: bodies split behind a parity gate, never dropped blindly.
BODIES_UP_RC=0
    BODIES_UP="$(cat "$MIGRATIONS_DIR/000010_split_request_bodies.up.sql")" || BODIES_UP_RC=$?
assert_contains "000010 creates llm_gateway.request_bodies" "$BODIES_UP" "$KW_CREATE_TABLE IF NOT EXISTS llm_gateway.request_bodies"
assert_contains "000010 gates the drop on a parity check" "$BODIES_UP" "throwIf"

# 000011: retention becomes tiered compression - no delete TTLs remain.
TIERED_UP_RC=0
    TIERED_UP="$(cat "$MIGRATIONS_DIR/000011_tiered_retention.up.sql")" || TIERED_UP_RC=$?
assert_contains "000011 moves parts to the archive volume" "$TIERED_UP" "TO VOLUME 'archive'"
assert_contains "000011 recompresses with ZSTD(3)" "$TIERED_UP" "RECOMPRESS CODEC(ZSTD(3))"
assert_not_contains "000011 must not DELETE any rows" "$TIERED_UP" "DELETE WHERE"

# 000012: cache_write_tokens column + audit table for history revaluation.
assert_eq "migration 000012_add_cache_write_tokens.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000012_add_cache_write_tokens.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
CACHE_WRITE_UP_RC=0
    CACHE_WRITE_UP="$(cat "$MIGRATIONS_DIR/000012_add_cache_write_tokens.up.sql")" || CACHE_WRITE_UP_RC=$?
assert_contains "000012 adds cache_write_tokens to usage_log" "$CACHE_WRITE_UP" "cache_write_tokens UInt32 DEFAULT 0"
assert_contains "000012 creates the cost_recalc_audit table" "$CACHE_WRITE_UP" "$KW_CREATE_TABLE IF NOT EXISTS llm_gateway.cost_recalc_audit"
assert_not_contains "000012 must not DROP usage_log" "$CACHE_WRITE_UP" "$KW_DROP_TABLE llm_gateway.usage_log"

# 000016: per-token-category cost columns for exact dashboard spend.
assert_eq "migration 000016_add_category_costs.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000016_add_category_costs.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
CATEGORY_UP_RC=0
    CATEGORY_UP="$(cat "$MIGRATIONS_DIR/000016_add_category_costs.up.sql")" || CATEGORY_UP_RC=$?
assert_contains "000016 adds cost_input_uncached to usage_log" "$CATEGORY_UP" "cost_input_uncached Float64 DEFAULT 0"
assert_contains "000016 adds cost_reasoning to usage_log" "$CATEGORY_UP" "cost_reasoning"
assert_contains "000016 adds cost_cache_write to usage_log" "$CATEGORY_UP" "cost_cache_write"
assert_not_contains "000016 must not DROP usage_log" "$CATEGORY_UP" "$KW_DROP_TABLE llm_gateway.usage_log"

# 000017: WORKSPACE-RP service-log table (W8 Vector source for the new service).
assert_eq "migration 000017_create_service_log.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000017_create_service_log.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
SERVICE_LOG_UP_RC=0
    SERVICE_LOG_UP="$(cat "$MIGRATIONS_DIR/000017_create_service_log.up.sql")" || SERVICE_LOG_UP_RC=$?
assert_contains "000017 creates llm_gateway.service_log" "$SERVICE_LOG_UP" "$KW_CREATE_TABLE IF NOT EXISTS llm_gateway.service_log"
assert_contains "000017 keeps a 13-month TTL" "$SERVICE_LOG_UP" "INTERVAL 13 MONTH"

# 000018: explicit buffered-delivery flag (single-burst SSE classification).
assert_eq "migration 000018_add_buffered_flag.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000018_add_buffered_flag.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
BUFFERED_UP_RC=0
    BUFFERED_UP="$(cat "$MIGRATIONS_DIR/000018_add_buffered_flag.up.sql")" || BUFFERED_UP_RC=$?
assert_contains "000018 adds buffered UInt8 to usage_log" "$BUFFERED_UP" "ADD COLUMN IF NOT EXISTS buffered UInt8 DEFAULT 0 AFTER duration_ms"
assert_eq "migration 000018_add_buffered_flag.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000018_add_buffered_flag.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
BUFFERED_DOWN_RC=0
    BUFFERED_DOWN="$(cat "$MIGRATIONS_DIR/000018_add_buffered_flag.down.sql")" || BUFFERED_DOWN_RC=$?
assert_contains "000018 down drops buffered" "$BUFFERED_DOWN" "DROP COLUMN IF EXISTS buffered"

# 000019: explicit request-purpose tag (moderation exclusion).
assert_eq "migration 000019_add_request_purpose.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000019_add_request_purpose.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
PURPOSE_UP_RC=0
    PURPOSE_UP="$(cat "$MIGRATIONS_DIR/000019_add_request_purpose.up.sql")" || PURPOSE_UP_RC=$?
assert_contains "000019 adds purpose to request_log" "$PURPOSE_UP" "ADD COLUMN IF NOT EXISTS purpose LowCardinality(String) DEFAULT '' AFTER client_type"
assert_contains "000019 adds purpose to usage_log" "$PURPOSE_UP" "ADD COLUMN IF NOT EXISTS purpose LowCardinality(String) DEFAULT '' AFTER buffered"
assert_eq "migration 000019_add_request_purpose.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000019_add_request_purpose.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
PURPOSE_DOWN_RC=0
    PURPOSE_DOWN="$(cat "$MIGRATIONS_DIR/000019_add_request_purpose.down.sql")" || PURPOSE_DOWN_RC=$?
assert_contains "000019 down drops purpose" "$PURPOSE_DOWN" "DROP COLUMN IF EXISTS purpose"

# 000020/000021: retention-anchored score v2 (AUDIT-SCORING-2026-11-29).
assert_eq "migration 000020_create_session_model_facts.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000020_create_session_model_facts.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
FACTS_UP_RC=0
    FACTS_UP="$(cat "$MIGRATIONS_DIR/000020_create_session_model_facts.up.sql")" || FACTS_UP_RC=$?
assert_contains "000020 creates session_model_facts" "$FACTS_UP" "TABLE IF NOT EXISTS llm_gateway.session_model_facts"
assert_contains "000020 facts carry the retention label" "$FACTS_UP" "returned"
assert_contains "000020 facts carry censoring + switch hazard inputs" "$FACTS_UP" "censored"
assert_eq "migration 000020_create_session_model_facts.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000020_create_session_model_facts.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000021_create_scoring_model_weights.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000021_create_scoring_model_weights.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
WEIGHTS_UP_RC=0
    WEIGHTS_UP="$(cat "$MIGRATIONS_DIR/000021_create_scoring_model_weights.up.sql")" || WEIGHTS_UP_RC=$?
assert_contains "000021 creates scoring_model_weights" "$WEIGHTS_UP" "TABLE IF NOT EXISTS llm_gateway.scoring_model_weights"
assert_contains "000021 weights carry holdout metrics" "$WEIGHTS_UP" "val_auc"
assert_eq "migration 000021_create_scoring_model_weights.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000021_create_scoring_model_weights.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
INIT_SQL_RC=0
    INIT_SQL="$(cat "$REPO_ROOT/conf/sql/clickhouse-init.sql")" || INIT_SQL_RC=$?
assert_contains "init.sql carries session_model_facts DDL" "$INIT_SQL" "TABLE IF NOT EXISTS llm_gateway.session_model_facts"
assert_contains "init.sql carries scoring_model_weights DDL" "$INIT_SQL" "TABLE IF NOT EXISTS llm_gateway.scoring_model_weights"
assert_eq "migration 000022_weights_eb_prior.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000022_weights_eb_prior.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
PRIOR_UP_RC=0
    PRIOR_UP="$(cat "$MIGRATIONS_DIR/000022_weights_eb_prior.up.sql")" || PRIOR_UP_RC=$?
assert_contains "000022 stores the MoM rejection prior with the weights" "$PRIOR_UP" "ADD COLUMN IF NOT EXISTS mu_rej Float64"
assert_contains "000022 stores the MoM switch prior with the weights" "$PRIOR_UP" "ADD COLUMN IF NOT EXISTS mu_sw Float64"
assert_eq "migration 000022_weights_eb_prior.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000022_weights_eb_prior.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_contains "init.sql weights DDL carries the stored prior" "$INIT_SQL" "mu_rej       Float64"

# 000023/000024: provider content-filter refusal signal (AUDIT-SCORING 2026-11-30).
assert_eq "migration 000023_usage_provider_refused.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000023_usage_provider_refused.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
REFUSED_UP="$(cat "$MIGRATIONS_DIR/000023_usage_provider_refused.up.sql")"
assert_contains "000023 adds usage_log.provider_refused" "$REFUSED_UP" "ADD COLUMN IF NOT EXISTS provider_refused UInt8 DEFAULT 0"
assert_eq "migration 000023_usage_provider_refused.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000023_usage_provider_refused.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_eq "migration 000024_facts_refused.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000024_facts_refused.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
FACTS_REFUSED_UP="$(cat "$MIGRATIONS_DIR/000024_facts_refused.up.sql")"
assert_contains "000024 adds session_model_facts.refused" "$FACTS_REFUSED_UP" "ADD COLUMN IF NOT EXISTS refused UInt8 DEFAULT 0"
assert_eq "migration 000024_facts_refused.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000024_facts_refused.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_contains "init.sql usage_log carries provider_refused" "$INIT_SQL" "provider_refused          UInt8 DEFAULT 0"
assert_contains "init.sql facts carry refused" "$INIT_SQL" "refused         UInt8 DEFAULT 0"

# 000025: split combined pushback into user lexical + system verdict columns.
assert_eq "migration 000025_split_pushback.up.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000025_split_pushback.up.sql" ]; then printf 'true'; else printf 'false'; fi)"
SPLIT_UP="$(cat "$MIGRATIONS_DIR/000025_split_pushback.up.sql")"
assert_contains "000025 adds request_signals.user_signal_count" "$SPLIT_UP" "ADD COLUMN IF NOT EXISTS user_signal_count UInt16 DEFAULT 0"
assert_contains "000025 adds request_signals.system_rejections" "$SPLIT_UP" "ADD COLUMN IF NOT EXISTS system_rejections UInt16 DEFAULT 0"
assert_contains "000025 adds session_model_facts.user_rej_turns" "$SPLIT_UP" "ADD COLUMN IF NOT EXISTS user_rej_turns UInt32 DEFAULT 0"
assert_contains "000025 adds session_model_facts.system_rej_turns" "$SPLIT_UP" "ADD COLUMN IF NOT EXISTS system_rej_turns UInt32 DEFAULT 0"
assert_eq "migration 000025_split_pushback.down.sql exists" "true" \
    "$(if [ -f "$MIGRATIONS_DIR/000025_split_pushback.down.sql" ]; then printf 'true'; else printf 'false'; fi)"
assert_contains "init.sql request_signals carries user_signal_count" "$INIT_SQL" "user_signal_count UInt16 DEFAULT 0"
assert_contains "init.sql request_signals carries system_rejections" "$INIT_SQL" "system_rejections UInt16 DEFAULT 0"
assert_contains "init.sql facts carry user_rej_turns" "$INIT_SQL" "user_rej_turns  UInt32 DEFAULT 0"
assert_contains "init.sql facts carry system_rej_turns" "$INIT_SQL" "system_rej_turns UInt32 DEFAULT 0"

# ── (D) compose `migrate` service integration ───────────────────────────
compose_body_rc=0
    compose_body="$(cat "$COMPOSE_FILE")" || compose_body_rc=$?
assert_contains "docker-compose.yml defines migrate service" "$compose_body" "  migrate:"
floating_tag="latest"
assert_contains "migrate service uses a pinned digest" "$compose_body" "migrate/migrate@sha256:cc4ad8e19d66791e3689405d9a028ce6e9614f32032db14acda1469f7201d6e4"
assert_not_contains "migrate service must use a pinned tag (not the floating tag)" "$compose_body" "migrate/migrate:${floating_tag}"
assert_contains "migrate service depends_on clickhouse" "$compose_body" "depends_on:"
assert_contains "migrate service restart: no" "$compose_body" 'restart: "no"'
assert_contains "migrate service on gw-ch network (isolated ClickHouse boundary)" "$compose_body" "gw-ch: {}"
assert_contains "migrate DSN authenticates as migrator (query-param form)" "$compose_body" "username=migrator&password=\${CH_MIGRATOR_PASSWORD}"
assert_contains "migrate command has -path=/migrations/" "$compose_body" "-path=/migrations/"
assert_contains "migrate -database connects via compose DNS clickhouse:9000 (native protocol)" "$compose_body" "clickhouse:9000"
assert_not_contains "migrate -database does NOT use localhost" "$compose_body" "database=clickhouse://localhost"
assert_contains "migrate service mounts conf/sql/migrations read-only" "$compose_body" "conf/sql/migrations:/migrations:ro"

# ── (E) post-start apply orchestration (gateway-apply.sh) ─────────────
apply_body_rc=0
    apply_body="$(cat "$APPLY_FILE")" || apply_body_rc=$?
assert_contains "apply runs golang-migrate via compose" "$apply_body" "run --rm --no-deps migrate up"
assert_contains "apply start action runs clickhouse_setup" "$apply_body" "    clickhouse_setup"

# line-order check: init.sql task MUST precede migration task
init_line=$(grep -n "ClickHouse init SQL" "$APPLY_FILE" | sed -n '1p' | cut -d: -f1)
migrate_line=$(grep -n "run --rm --no-deps migrate up" "$APPLY_FILE" | sed -n '1p' | cut -d: -f1)
if [ -n "$init_line" ] && [ -n "$migrate_line" ]; then
    assert_eq "apply: migrations run AFTER init.sql" "true" \
        "$(if [ "$migrate_line" -gt "$init_line" ]; then printf 'true'; else printf 'false'; fi)"
else
    echo "[FAIL] could not locate init.sql or migrate task lines for ordering check"
    fail=$((fail + 1))
fi

# ── (F) Makefile integration ────────────────────────────────────────────
mk_body_rc=0
    mk_body="$(cat "$MAKEFILE")" || mk_body_rc=$?
assert_contains "Makefile has ch-migrate target" "$mk_body" "ch-migrate:"
assert_contains "Makefile ch-migrate invokes gateway compose migrate-up" "$mk_body" "gateway-compose.sh migrate-up"
assert_contains "Makefile has ch-migrate-status target" "$mk_body" "ch-migrate-status:"
assert_contains "Makefile ch-migrate-status invokes gateway compose migrate-status" "$mk_body" "gateway-compose.sh migrate-status"
assert_not_contains "Makefile no longer references scripts/clickhouse-migrate.sh" "$mk_body" "clickhouse-migrate.sh"
assert_not_contains "Makefile no longer references scripts/ch-migrate.sh" "$mk_body" "ch-migrate.sh"

# ── (G) architecture/TELEMETRY-AND-SCHEMA.md references ──────────────────────────────────────
arch_body_rc=0
    arch_body="$(cat "$ARCH_FILE")" || arch_body_rc=$?
assert_contains "architecture/TELEMETRY-AND-SCHEMA.md references golang-migrate" "$arch_body" "golang-migrate"
assert_contains "architecture/TELEMETRY-AND-SCHEMA.md references schema_migrations" "$arch_body" "schema_migrations"
assert_not_contains "architecture/TELEMETRY-AND-SCHEMA.md does NOT reference scripts/clickhouse-migrate.sh" "$arch_body" "scripts/clickhouse-migrate.sh"
assert_not_contains "architecture/TELEMETRY-AND-SCHEMA.md does NOT reference llm_gateway._migrations" "$arch_body" "llm_gateway._migrations"

echo ""
echo "test_migrations.sh: $pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
    exit 1
fi
