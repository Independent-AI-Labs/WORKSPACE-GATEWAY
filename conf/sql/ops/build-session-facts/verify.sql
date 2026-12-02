-- Post-build posture: rows, sessions, models, censored share, returned share.
SELECT count() AS rows,
       uniqExact(session_id) AS sessions,
       uniqExact(model) AS models,
       round(100 * countIf(censored = 1) / count(), 2) AS censored_pct,
       round(100 * countIf(returned = 1) / count(), 2) AS returned_pct
FROM {{ DB }}.session_model_facts
FORMAT TabSeparatedWithNames