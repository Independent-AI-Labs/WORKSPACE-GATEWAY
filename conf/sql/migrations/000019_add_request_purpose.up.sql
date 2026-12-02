-- Explicit request-purpose tag for experience telemetry
-- (REQ-USEFULNESS-TELEMETRY FR-1). Moderation/classification clients send
-- x-gateway-purpose: moderation so their calls can be excluded from model
-- experience metrics without model or key heuristics. Empty means untagged
-- agent traffic.
-- NOTE: the migrate driver splits on semicolons, so comments here must
-- not contain them.

ALTER TABLE llm_gateway.request_log
    ADD COLUMN IF NOT EXISTS purpose LowCardinality(String) DEFAULT '' AFTER client_type;

ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS purpose LowCardinality(String) DEFAULT '' AFTER buffered;