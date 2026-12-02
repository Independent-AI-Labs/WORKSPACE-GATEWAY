-- Nearest live gateway request for one opencode refusal (session + model + time).
-- Reuses the shared template vars: NAME = session id, SEED_MODEL = model id,
-- RT = refusal epoch seconds (see conf/sql/VARS).
SELECT request_id
FROM {{ DB }}.request_log
WHERE session_id = '{{ NAME }}'
  AND model = '{{ SEED_MODEL }}'
  AND timestamp BETWEEN toDateTime({{ RT }} - 120) AND toDateTime({{ RT }} + 5)
ORDER BY abs(toUnixTimestamp(timestamp) - {{ RT }}) ASC
LIMIT 1
FORMAT TabSeparated
