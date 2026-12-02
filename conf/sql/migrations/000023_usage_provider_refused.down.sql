-- Drop provider refusal signal from usage_log
ALTER TABLE llm_gateway.usage_log DROP COLUMN IF EXISTS provider_refused;