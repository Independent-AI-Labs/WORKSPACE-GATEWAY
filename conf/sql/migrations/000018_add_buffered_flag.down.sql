-- Reverse of 000018: drop the buffered-delivery flag.
ALTER TABLE llm_gateway.usage_log
    DROP COLUMN IF EXISTS buffered;
