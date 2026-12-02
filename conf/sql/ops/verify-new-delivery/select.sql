-- Post-fix delivery posture for recent traffic: streamed rows must land
-- buffered=0 with real decode time (duration_ms - ttft_content_ms), while
-- genuine single-burst deliveries stay flagged buffered=1.
SELECT
    model,
    count() AS n,
    countIf(is_stream = 1) AS streamed,
    countIf(buffered = 1) AS buffered,
    round(avg(duration_ms)) AS avg_dur_ms,
    round(avg(ttft_content_ms)) AS avg_ttft_ms,
    round(avg(completion_tokens)) AS avg_tok,
    max(timestamp) AS latest
FROM {{ DB }}.usage_log
WHERE provider_id LIKE '%anthropic%'
  AND timestamp >= toDateTime('{{ FROM_TS }}')
GROUP BY model
ORDER BY latest DESC
FORMAT PrettyCompactNoEscapes