-- Session-level provider refusal flag (AUDIT-SCORING 2026-11-30)
-- 1 when any request in the session-model carried a provider refusal.
ALTER TABLE llm_gateway.session_model_facts ADD COLUMN IF NOT EXISTS refused UInt8 DEFAULT 0;