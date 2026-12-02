-- One-off repair (AUDIT-PROVISIONING-2026-11-29 item 5): the golang-migrate
-- ClickHouse driver appends a dirty=1 marker row before each step and a
-- dirty=0 row after, so schema_migrations accumulates rows per version.
-- State is the max-sequence row; this rebuild keeps exactly that row per
-- version. Same DDL as the driver-created table.
CREATE TABLE llm_gateway.schema_migrations_clean
(
    `version` Int64,
    `dirty` UInt8,
    `sequence` UInt64
)
ENGINE = MergeTree
ORDER BY sequence
SETTINGS index_granularity = 8192