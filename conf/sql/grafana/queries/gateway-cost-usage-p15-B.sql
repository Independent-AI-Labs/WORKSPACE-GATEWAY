SELECT
    toStartOfDay(timestamp) as time,
    toInt64(sum(total_tokens)) as "Tokens"
FROM llm_gateway.usage_log
WHERE {{ time_filter('timestamp') }} AND coalesce(nullIf(key_id,''), nullIf(api_key_id,''), 'unknown') IN ({{ gf_str_multi('api_key') }}) AND model IN ({{ gf_str_multi('model') }})
GROUP BY time
ORDER BY time
