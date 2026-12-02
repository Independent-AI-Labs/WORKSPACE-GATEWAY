-- AUDIT-SCORING-2026-11-29 Phase 1: session x model fact table for the
-- retention-anchored score. Grain: one row per (session_id, model) with
-- per-transition switch attribution, right-censoring flag, provenance and
-- the 7-day retention label. Built idempotently by
-- res/scripts/build-session-facts.sh (shadow + EXCHANGE).
CREATE TABLE IF NOT EXISTS llm_gateway.session_model_facts (
    session_id      String,
    model           LowCardinality(String),
    key_id          String,
    first_ts        DateTime64(3),
    last_ts         DateTime64(3),
    turns           UInt32,
    followup_turns  UInt32,
    rej_turns       UInt32,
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
    build_version   UInt64
)
ENGINE = ReplacingMergeTree(build_version)
PARTITION BY toYYYYMM(first_ts)
ORDER BY (session_id, model)
SETTINGS index_granularity = 8192