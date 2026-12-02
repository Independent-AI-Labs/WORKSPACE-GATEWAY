-- Atomic swap after the shadow build (run alone: CH HTTP rejects
-- multi-statements).
EXCHANGE TABLES {{ DB }}.session_model_facts AND {{ DB }}.session_model_facts_shadow