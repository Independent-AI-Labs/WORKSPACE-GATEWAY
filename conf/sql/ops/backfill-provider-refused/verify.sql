-- Post-backfill posture: refused usage rows.
SELECT countIf(provider_refused = 1) AS refused_rows
FROM {{ DB }}.usage_log
FORMAT TabSeparatedWithNames