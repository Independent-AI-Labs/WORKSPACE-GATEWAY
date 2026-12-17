CREATE DATABASE IF NOT EXISTS llm_gateway;

CREATE TABLE IF NOT EXISTS llm_gateway.request_log (
    event_id                  String DEFAULT '',
    provider                  LowCardinality(String),
    model                     LowCardinality(String) DEFAULT '',
    model_raw                 LowCardinality(String) DEFAULT '',
    stream                    Bool DEFAULT false,
    method                    LowCardinality(String),
    uri                       String,
    status                    UInt16,
    upstream_response_time_s  Float64 DEFAULT 0,
    request_size              UInt32 DEFAULT 0,
    response_size             UInt32 DEFAULT 0,
    client_ip                 String DEFAULT '0.0.0.0',
    api_key_id                String DEFAULT '',
    tenant_id                 LowCardinality(String) DEFAULT '',
    user_id                   String DEFAULT '',
    key_id                    String DEFAULT '',
    session_id                String DEFAULT '',
    request_id                String DEFAULT '',
    project_id                String DEFAULT '',
    parent_session_id         String DEFAULT '',
    client_type               LowCardinality(String) DEFAULT '',
    purpose                   LowCardinality(String) DEFAULT '',
    agent_name                LowCardinality(String) DEFAULT '',
    opencode_version          LowCardinality(String) DEFAULT '',
    user_agent                String DEFAULT '',
    prompt_tokens             UInt32 DEFAULT 0,
    completion_tokens         UInt32 DEFAULT 0,
    total_tokens              UInt32 DEFAULT 0,
    req_body                  String DEFAULT '',
    resp_body                 String DEFAULT '',
    redact_active             Bool DEFAULT false,
    redact_token_count        UInt32 DEFAULT 0,
    timestamp                 DateTime64(3) DEFAULT now()
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(timestamp)
ORDER BY (provider, model, timestamp)
TTL toDateTime(timestamp) + INTERVAL 13 MONTH
SETTINGS index_granularity = 8192,
         parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;

CREATE TABLE IF NOT EXISTS llm_gateway.usage_log (
    event_id                  String,
    request_id                String DEFAULT '',
    model                     LowCardinality(String) DEFAULT '',
    model_raw                 LowCardinality(String) DEFAULT '',
    prompt_tokens             UInt32 DEFAULT 0,
    completion_tokens         UInt32 DEFAULT 0,
    total_tokens              UInt32 DEFAULT 0,
    cached_tokens             UInt32 DEFAULT 0,
    cache_write_tokens        UInt32 DEFAULT 0,
    reasoning_tokens          UInt32 DEFAULT 0,
    key_id                    String DEFAULT '',
    api_key_id                String DEFAULT '',
    aborted                   UInt8 DEFAULT 0,
    provider_refused          UInt8 DEFAULT 0,
    is_stream                 UInt8 DEFAULT 0,
    ttft_first_byte_ms        UInt32 DEFAULT 0,
    ttft_content_ms           UInt32 DEFAULT 0,
    duration_ms               UInt32 DEFAULT 0,
    buffered                  UInt8 DEFAULT 0,
    purpose                   LowCardinality(String) DEFAULT '',
    cost                      Float64 DEFAULT 0,
    cost_source               Enum8('provider_override' = 0, 'models_dev' = 1, 'unknown' = 2) DEFAULT 2,
    reported_cost             Float64 DEFAULT 0,
    provider_id               LowCardinality(String) DEFAULT '',
    pricing_source            LowCardinality(String) DEFAULT '',
    pricing_snapshot          String DEFAULT '',
    timestamp                 DateTime64(3) DEFAULT now()
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(timestamp)
ORDER BY (event_id, request_id, timestamp)
TTL toDateTime(timestamp) + INTERVAL 13 MONTH
SETTINGS index_granularity = 8192,
         parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;

CREATE TABLE IF NOT EXISTS llm_gateway.billing_ledger (
    event_id          String,
    tenant_id         LowCardinality(String),
    user_id           String,
    provider          LowCardinality(String),
    model_name        LowCardinality(String),
    model_raw         LowCardinality(String) DEFAULT '',
    route_name        LowCardinality(String),
    consumer_group    LowCardinality(String),
    request_mode      LowCardinality(String),
    cache_status      LowCardinality(String),
    prompt_tokens     UInt32,
    completion_tokens UInt32,
    reasoning_tokens  UInt32,
    cached_tokens     UInt32,
    cache_write_tokens UInt32 DEFAULT 0,
    total_tokens      UInt32,
    rate_input        Decimal64(8),
    rate_output       Decimal64(8),
    currency          LowCardinality(String),
    cost              Decimal64(6),
    success           Bool,
    error_type        LowCardinality(String),
    llm_latency_ms    UInt32,
    ttft_ms           UInt32,
    upstream_resp_id  LowCardinality(String),
    redact_active     Bool DEFAULT false,
    redact_token_count UInt32 DEFAULT 0,
    timestamp         DateTime64(3) DEFAULT now()
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(timestamp)
ORDER BY (tenant_id, user_id, timestamp)
TTL toDateTime(timestamp) + INTERVAL 13 MONTH
SETTINGS index_granularity = 8192,
         parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;

-- BEGIN request_signals
CREATE TABLE IF NOT EXISTS llm_gateway.request_signals (
    request_id        String,
    model             LowCardinality(String) DEFAULT '',
    timestamp         DateTime64(3),
    is_followup       UInt8 DEFAULT 0,
    parsed            UInt8 DEFAULT 1,
    profane           UInt8 DEFAULT 0,
    profane_count     UInt16 DEFAULT 0,
    profane_terms     Array(String) DEFAULT [],
    frustrated        UInt8 DEFAULT 0,
    frustration_count UInt16 DEFAULT 0,
    frustration_terms Array(String) DEFAULT [],
    signal_count      UInt16 DEFAULT 0,
    user_signal_count UInt16 DEFAULT 0,
    system_rejections UInt16 DEFAULT 0,
    signal_weight     Float32 DEFAULT 0,
    guard_blocks      UInt16 DEFAULT 0,
    guard_rules       Array(String) DEFAULT [],
    user_rejections   UInt16 DEFAULT 0,
    rule_denials      UInt16 DEFAULT 0,
    dict_version      LowCardinality(String) DEFAULT ''
)
ENGINE = ReplacingMergeTree()
PARTITION BY toYYYYMM(timestamp)
ORDER BY (model, timestamp, request_id)
TTL toDateTime(timestamp) + INTERVAL 13 MONTH
SETTINGS index_granularity = 8192,
         parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;
-- END request_signals

-- AUDIT-SCORING-2026-11-29 Phase 1: session x model facts for the
-- retention-anchored score (per-transition switches, censoring, retention
-- label). Derived; rebuilt by res/scripts/telemetry/build-session-facts.sh.
CREATE TABLE IF NOT EXISTS llm_gateway.session_model_facts (
    session_id      String,
    model           LowCardinality(String),
    key_id          String,
    first_ts        DateTime64(3),
    last_ts         DateTime64(3),
    turns           UInt32,
    followup_turns  UInt32,
    rej_turns       UInt32,
    user_rej_turns  UInt32 DEFAULT 0,
    system_rej_turns UInt32 DEFAULT 0,
    friction        UInt32,
    streams         UInt32,
    cancels         UInt32,
    aborts          UInt32,
    transitions     UInt32,
    switch_away     UInt32,
    arrivals        UInt32,
    migrated_turns  UInt32,
    censored        UInt8,
    returned        UInt8,
    build_version   UInt64,
    refused         UInt8 DEFAULT 0
)
ENGINE = ReplacingMergeTree(build_version)
PARTITION BY toYYYYMM(first_ts)
ORDER BY (session_id, model)
SETTINGS index_granularity = 8192;

-- AUDIT-SCORING-2026-11-29 Phase 4: learned retention-score weights.
-- Written by res/scripts/telemetry/fit-score-model.py; read by the v2 score SQL.
CREATE TABLE IF NOT EXISTS llm_gateway.scoring_model_weights (
    version      UInt64,
    fitted_ts    DateTime64(3),
    intercept    Float64,
    w_rej        Float64,
    w_sw         Float64,
    w_ca         Float64,
    w_ab         Float64,
    w_fric       Float64,
    w_logturns   Float64,
    mu_rej       Float64,
    k_rej        Float64,
    mu_sw        Float64,
    k_sw         Float64,
    mu_ca        Float64,
    k_ca         Float64,
    mu_ab        Float64,
    k_ab         Float64,
    train_rows   UInt32,
    val_rows     UInt32,
    val_auc      Float64,
    val_brier    Float64,
    notes        String
)
ENGINE = ReplacingMergeTree(version)
ORDER BY version
SETTINGS index_granularity = 8192;

-- Model metadata used by dashboards (include/exclude-local toggle).
-- Materialized from conf/model-registry.yaml + conf/providers/*.yaml
-- local flags by res/scripts/telemetry/sync-model-registry.sh; config files are
-- the source of truth, this table is a queryable copy.
CREATE TABLE IF NOT EXISTS llm_gateway.model_registry (
    model      String,
    is_local   UInt8 DEFAULT 0,
    provider   LowCardinality(String) DEFAULT '',
    updated_at DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(updated_at)
ORDER BY model;

-- Append-only history of cost revaluations performed by
-- res/scripts/cost/recalc-costs.sh. The script never deletes these rows, so any
-- usage_log cost written by the repair tool is recoverable from here.
CREATE TABLE IF NOT EXISTS llm_gateway.cost_recalc_audit (
    event_id    String,
    provider_id LowCardinality(String) DEFAULT '',
    new_provider_id LowCardinality(String) DEFAULT '',
    model       LowCardinality(String) DEFAULT '',
    old_cost    Float64,
    new_cost    Float64,
    old_source  LowCardinality(String) DEFAULT '',
    run_id      String,
    timestamp   DateTime64(3) DEFAULT now()
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(timestamp)
ORDER BY (event_id, run_id, timestamp)
TTL toDateTime(timestamp) + INTERVAL 13 MONTH;

CREATE TABLE IF NOT EXISTS llm_gateway.billing_discrepancies (
    date             Date,
    tenant_id        LowCardinality(String),
    provider         LowCardinality(String),
    model_name       LowCardinality(String),
    gateway_tokens   UInt32,
    provider_tokens  UInt32,
    divergence       Decimal64(6),
    tolerance        Decimal64(6),
    flagged_at       DateTime64(3) DEFAULT now()
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(date)
ORDER BY (date, tenant_id, provider, model_name)
SETTINGS parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS tenant_id         LowCardinality(String) DEFAULT '' AFTER api_key_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS user_id           String DEFAULT '' AFTER tenant_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS key_id            String DEFAULT '' AFTER user_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS session_id        String DEFAULT '' AFTER key_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS request_id        String DEFAULT '' AFTER session_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS project_id        String DEFAULT '' AFTER request_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS parent_session_id String DEFAULT '' AFTER project_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS client_type       LowCardinality(String) DEFAULT '' AFTER parent_session_id;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS agent_name        LowCardinality(String) DEFAULT '' AFTER client_type;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS opencode_version  LowCardinality(String) DEFAULT '' AFTER agent_name;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS user_agent        String DEFAULT '' AFTER opencode_version;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cached_tokens    UInt32 DEFAULT 0 AFTER total_tokens;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cache_write_tokens UInt32 DEFAULT 0 AFTER cached_tokens;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS reasoning_tokens UInt32 DEFAULT 0 AFTER cached_tokens;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS key_id           String DEFAULT '' AFTER reasoning_tokens;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS api_key_id       String DEFAULT '' AFTER key_id;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS aborted          UInt8 DEFAULT 0 AFTER api_key_id;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS is_stream        UInt8 DEFAULT 0 AFTER aborted;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS ttft_first_byte_ms UInt32 DEFAULT 0 AFTER is_stream;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS ttft_content_ms   UInt32 DEFAULT 0 AFTER ttft_first_byte_ms;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS duration_ms       UInt32 DEFAULT 0 AFTER ttft_content_ms;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS buffered          UInt8 DEFAULT 0 AFTER duration_ms;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost             Float64 DEFAULT 0 AFTER is_stream;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_source      Enum8('provider_override' = 0, 'models_dev' = 1, 'unknown' = 2) DEFAULT 2 AFTER cost;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS reported_cost    Float64 DEFAULT 0 AFTER cost_source;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_input_uncached Float64 DEFAULT 0 AFTER reported_cost;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_cached         Float64 DEFAULT 0 AFTER cost_input_uncached;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_cache_write    Float64 DEFAULT 0 AFTER cost_cached;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_output         Float64 DEFAULT 0 AFTER cost_cache_write;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS cost_reasoning      Float64 DEFAULT 0 AFTER cost_output;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS provider_id      LowCardinality(String) DEFAULT '' AFTER cost_reasoning;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS pricing_source   LowCardinality(String) DEFAULT '' AFTER provider_id;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS pricing_snapshot String DEFAULT '' AFTER pricing_source;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS request_id      String DEFAULT '' AFTER event_id;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS model_raw       LowCardinality(String) DEFAULT '' AFTER model;

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS purpose         LowCardinality(String) DEFAULT '' AFTER client_type;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS purpose         LowCardinality(String) DEFAULT '' AFTER buffered;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS provider_refused UInt8 DEFAULT 0 AFTER aborted;

ALTER TABLE llm_gateway.session_model_facts
    ADD COLUMN IF NOT EXISTS refused         UInt8 DEFAULT 0;

ALTER TABLE llm_gateway.billing_ledger
    ADD COLUMN IF NOT EXISTS model_raw       LowCardinality(String) DEFAULT '' AFTER model_name;

ALTER TABLE llm_gateway.billing_ledger
    ADD COLUMN IF NOT EXISTS cache_write_tokens UInt32 DEFAULT 0 AFTER cached_tokens;

ALTER TABLE llm_gateway.request_log MODIFY SETTING
    parts_to_delay_insert = 500,
    parts_to_throw_insert = 1000,
    inactive_parts_to_delay_insert = 500,
    inactive_parts_to_throw_insert = 1000,
    max_parts_in_total = 5000;

ALTER TABLE llm_gateway.usage_log MODIFY SETTING
    parts_to_delay_insert = 500,
    parts_to_throw_insert = 1000,
    inactive_parts_to_delay_insert = 500,
    inactive_parts_to_throw_insert = 1000,
    max_parts_in_total = 5000;

ALTER TABLE llm_gateway.billing_ledger MODIFY SETTING
    parts_to_delay_insert = 500,
    parts_to_throw_insert = 1000,
    inactive_parts_to_delay_insert = 500,
    inactive_parts_to_throw_insert = 1000,
    max_parts_in_total = 5000;

ALTER TABLE llm_gateway.billing_discrepancies MODIFY SETTING
    parts_to_delay_insert = 500,
    parts_to_throw_insert = 1000,
    inactive_parts_to_delay_insert = 500,
    inactive_parts_to_throw_insert = 1000,
    max_parts_in_total = 5000;

-- billing_ledger write pipeline: Materialized View populates billing_ledger
-- automatically from every usage_log INSERT. Columns only available in
-- request_log (tenant_id, user_id, provider, route_name,
-- upstream_resp_id) are left as defaults here; a future enrich
-- job can backfill them via the request_id join key. rate_input/rate_output
-- require the models.dev pricing cache (in nginx shared dict, not
-- ClickHouse), so they are 0 until a totals-job copy of the
-- pricing snapshot lands in ClickHouse. ttft_ms/llm_latency_ms receive the
-- real stream timing captured by sse-usage (ttft_content_ms/duration_ms).
CREATE MATERIALIZED VIEW IF NOT EXISTS llm_gateway.billing_ledger_mv
TO llm_gateway.billing_ledger
AS
SELECT
    event_id                AS event_id,
    ''                      AS tenant_id,
    ''                      AS user_id,
    'opencode'              AS provider,
    model                   AS model_name,
    model_raw               AS model_raw,
    ''                      AS route_name,
    ''                      AS consumer_group,
    if(is_stream = 1, 'stream', 'batch')  AS request_mode,
    if(cached_tokens > 0, 'hit', 'miss')  AS cache_status,
    prompt_tokens           AS prompt_tokens,
    completion_tokens       AS completion_tokens,
    reasoning_tokens        AS reasoning_tokens,
    cached_tokens           AS cached_tokens,
    cache_write_tokens      AS cache_write_tokens,
    total_tokens            AS total_tokens,
    CAST(0 AS Decimal64(8)) AS rate_input,
    CAST(0 AS Decimal64(8)) AS rate_output,
    'USD'                   AS currency,
    CAST(round(cost, 6) AS Decimal64(6)) AS cost,
    (aborted = 0)           AS success,
    if(aborted > 0, 'aborted', '') AS error_type,
    duration_ms             AS llm_latency_ms,
    ttft_content_ms         AS ttft_ms,
    ''                      AS upstream_resp_id,
    false                   AS redact_active,
    0                       AS redact_token_count,
    timestamp               AS timestamp
FROM llm_gateway.usage_log;

-- System log hygiene: text_log/trace_log flushes are disabled via
-- conf/clickhouse-disable-metric-logs.xml (bind-mounted by compose), but
-- deployments predating that config carry unbounded system log tables
-- (text_log reached 143 GiB / 7.4B rows). Truncating here makes every
-- deploy self-healing; once the tables are disabled these are no-ops.
-- Lift max_table_size_to_drop (default 50 GiB): old text_log is bigger
-- than the guard and must still truncate.
SET max_table_size_to_drop = 0, max_partition_size_to_drop = 0;
TRUNCATE TABLE IF EXISTS system.text_log;
TRUNCATE TABLE IF EXISTS system.trace_log;
TRUNCATE TABLE IF EXISTS system.metric_log;
TRUNCATE TABLE IF EXISTS system.asynchronous_metric_log;
TRUNCATE TABLE IF EXISTS system.processors_profile_log;
