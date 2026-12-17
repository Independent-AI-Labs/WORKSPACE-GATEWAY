-- Split combined pushback into user lexical signals and system moderation/classification verdicts.
ALTER TABLE llm_gateway.request_signals
    ADD COLUMN IF NOT EXISTS user_signal_count UInt16 DEFAULT 0 AFTER signal_count;
ALTER TABLE llm_gateway.request_signals
    ADD COLUMN IF NOT EXISTS system_rejections UInt16 DEFAULT 0 AFTER user_signal_count;
ALTER TABLE llm_gateway.session_model_facts
    ADD COLUMN IF NOT EXISTS user_rej_turns UInt32 DEFAULT 0 AFTER rej_turns;
ALTER TABLE llm_gateway.session_model_facts
    ADD COLUMN IF NOT EXISTS system_rej_turns UInt32 DEFAULT 0 AFTER user_rej_turns;
