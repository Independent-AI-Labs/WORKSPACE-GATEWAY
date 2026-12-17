-- Drop the split pushback counters.
ALTER TABLE llm_gateway.request_signals DROP COLUMN IF EXISTS system_rejections;
ALTER TABLE llm_gateway.request_signals DROP COLUMN IF EXISTS user_signal_count;
ALTER TABLE llm_gateway.session_model_facts DROP COLUMN IF EXISTS system_rej_turns;
ALTER TABLE llm_gateway.session_model_facts DROP COLUMN IF EXISTS user_rej_turns;
