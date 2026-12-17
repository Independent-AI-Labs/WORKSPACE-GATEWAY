WITH per_model AS (
    SELECT
        model,
        toInt64(sum(total_tokens)) AS tokens,
        sum(cost) AS cost,
        count() AS requests,
        sum(greatest(prompt_tokens - cached_tokens - cache_write_tokens, 0)) AS input_tok,
        sum(cached_tokens) AS cached_tok,
        sum(greatest(completion_tokens - reasoning_tokens, 0)) AS output_tok,
        sum(cost_input_uncached) AS input_cost,
        sum(cost_cached) AS cached_cost,
        sum(cost_output) AS output_cost
    FROM llm_gateway.usage_log
    WHERE {{ time_filter('timestamp') }} AND model != '' AND coalesce(nullIf(key_id,''), nullIf(api_key_id,''), 'unknown') IN ({{ gf_str_multi('api_key') }}) AND model IN ({{ gf_str_multi('model') }})
    GROUP BY model
    ORDER BY tokens DESC
    LIMIT 20
)
SELECT
    model,
    tokens,
    round(cost, 2) AS cost,
    requests,
    round(input_cost / nullIf(input_tok, 0) * 1000000, 4) AS rate_input,
    round(cached_cost / nullIf(cached_tok, 0) * 1000000, 4) AS rate_cached,
    round(output_cost / nullIf(output_tok, 0) * 1000000, 4) AS rate_output,
    round(cost / nullIf(requests, 0), 6) AS avg_cost,
    multiIf(model = 'claude-opus-5-5', 'Claude Opus 5.5', model = 'claude-sonnet-5-5', 'Claude Sonnet 5.5', model = 'claude-haiku-5-5', 'Claude Haiku 5.5', model = 'claude-fable-5-2', 'Claude Fable 5.2', model = 'claude-fable-5-1', 'Claude Fable 5.1', model = 'gpt-5.6-luna', 'GPT 5.6 Luna', model = 'gpt-5.6-sol', 'GPT 5.6 Sol', model = 'gemini-3.8-flash', 'Gemini 3.8 Flash', model = 'deepseek-v4.1-flash', 'DeepSeek V4.1 Flash', model = 'deepseek-v4.1-flash-1017', 'DeepSeek V4.1 Flash 1017', model = 'deepseek-v4.1-flash-1214', 'DeepSeek V4.1 Flash 1214', model = 'deepseek-v4-flash', 'DeepSeek V4 Flash', model = 'qwen4-max', 'Qwen4 Max', model = 'qwen3.8-max', 'Qwen3.8 Max', model = 'kimi-k3', 'Kimi K3', model = 'kimi-k3.1-pro', 'Kimi K3.1 Pro', model = 'grok-4.7', 'Grok 4.7', model = 'glm-5.3', 'GLM 5.3', model = 'big-pickle', 'Big Pickle', model = 'minicpm5-1b-q8_0.gguf', 'MiniCPM5 1B Q8', model = 'minicpm5-2b-fp8-q8_0.gguf', 'MiniCPM5 2B FP8 Q8', concat(upper(substring(model, 1, 1)), substring(model, 2))) AS human,
    multiIf(model LIKE 'claude-%', 'claude', model LIKE 'gpt-%', 'openai', model LIKE 'gemini-%', 'gemini', model LIKE 'deepseek-%', 'deepseek', model LIKE 'qwen%', 'qwen', model LIKE 'kimi-%', 'moonshot', model LIKE 'grok-%', 'grok', model LIKE 'glm-%', 'zhipu', model = 'big-pickle', 'bigpickle', '') AS prov
FROM per_model
ORDER BY tokens DESC