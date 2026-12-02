-- build-session-facts.sh: shadow copy of the canonical DDL.
CREATE TABLE {{ DB }}.session_model_facts_shadow AS {{ DB }}.session_model_facts