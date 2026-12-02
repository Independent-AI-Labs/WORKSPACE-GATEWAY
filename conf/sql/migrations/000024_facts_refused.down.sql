-- Drop session-level provider refusal flag
ALTER TABLE llm_gateway.session_model_facts DROP COLUMN IF EXISTS refused;