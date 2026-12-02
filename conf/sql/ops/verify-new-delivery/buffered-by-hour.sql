-- Hourly buffered-delivery split: isolates whether buffered rows predate
-- the route fix or persist after it.
SELECT
    toStartOfHour(timestamp) AS hour,
    model,
    count() AS n,
    countIf(buffered = 1) AS buffered,
    round(avg(duration_ms - ttft_content_ms)) AS avg_decode_ms
FROM {{ DB }}.usage_log
WHERE provider_id LIKE '%anthropic%'
  AND timestamp >= toDateTime('{{ FROM_TS }}')
GROUP BY hour, model
ORDER BY hour DESC, model DESC
FORMAT PrettyCompactNoEscapes