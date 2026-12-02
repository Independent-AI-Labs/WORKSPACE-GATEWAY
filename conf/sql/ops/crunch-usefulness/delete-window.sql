-- crunch-usefulness.sh: idempotent per-block delete before re-insert.
-- Lightweight delete (ClickHouse >= 23.3): mask-based, no full-table
-- mutation rewrite and no synchronous mutation wait (AUDIT-GATEWAY-FULL
-- 2026-11-29 section 2.1).
DELETE FROM {{ DB }}.request_signals
WHERE timestamp >= '{{ BLOCK_START }}' AND timestamp < '{{ BLOCK_END }}'