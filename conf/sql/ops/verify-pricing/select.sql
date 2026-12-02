-- Recent billing posture per model: confirms overrides reach new rows
-- (cost_source=provider_override) instead of unknown/zero pricing.
SELECT
    model,
    cost_source,
    count() AS n,
    round(sum(cost), 4) AS total_cost,
    round(avg(cost), 6) AS avg_cost,
    max(timestamp) AS latest
FROM {{ DB }}.usage_log
WHERE provider_id LIKE '%alibaba%'
  AND timestamp >= toDateTime('{{ FROM_TS }}')
GROUP BY model, cost_source
ORDER BY latest DESC
FORMAT PrettyCompactNoEscapes