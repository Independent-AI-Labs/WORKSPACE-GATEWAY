-- Provider content-filter refusal signal (AUDIT-SCORING 2026-11-30)
-- A refusal anywhere in a conversation fails the whole conversation.
ALTER TABLE llm_gateway.usage_log ADD COLUMN IF NOT EXISTS provider_refused UInt8 DEFAULT 0 AFTER aborted;