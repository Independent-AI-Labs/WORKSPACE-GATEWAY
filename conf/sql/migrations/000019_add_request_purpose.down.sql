-- 000019_add_request_purpose.down.sql

ALTER TABLE llm_gateway.usage_log DROP COLUMN IF EXISTS purpose;

ALTER TABLE llm_gateway.request_log DROP COLUMN IF EXISTS purpose;