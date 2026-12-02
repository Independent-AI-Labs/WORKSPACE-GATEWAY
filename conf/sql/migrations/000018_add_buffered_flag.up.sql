-- Explicit buffered-delivery flag for usefulness telemetry
-- (REQ-USEFULNESS-TELEMETRY FR-1). SSE responses delivered as a single
-- burst carry no incremental timing. sse-usage marks them buffered=1 so
-- speed panels can separate the cohorts instead of mixing them.
-- NOTE: the migrate driver splits on semicolons, so comments here must
-- not contain them.

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS buffered UInt8 DEFAULT 0 AFTER duration_ms;
