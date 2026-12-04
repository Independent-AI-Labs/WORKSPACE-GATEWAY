-- p15 total tokens with the dashboard's key/model filters.
SELECT toInt64(sum(total_tokens)) FROM llm_gateway.usage_log
WHERE timestamp >= toDateTime('{{ FROM_TS }}') AND timestamp <= toDateTime('{{ TO_TS }}')
  AND coalesce(nullIf(key_id, ''), nullIf(api_key_id, ''), 'unknown') IN ({{ KEYS }})
  AND model IN ({{ MODELS }})
