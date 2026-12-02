-- backfill-benchmark-purpose.sh: historical benchmark/classifier rows.
-- Deterministic markers (no model or key heuristics): the transcript
-- classifier task prompt in the persisted body, and the benchmark-only
-- llamafile input_tokens probe URI. Counts request_log rows still untagged
-- plus the usage_log rows that join them by request_id.
SELECT
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = ''
       AND (uri = '/llamafile/v1/chat/completions/input_tokens'
            OR event_id IN (
                SELECT event_id
                FROM {{ DB }}.request_bodies
                WHERE req_body LIKE '%You judge one completed response from an autonomous coding agent%')))
    +
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE purpose = ''
       AND request_id != ''
       AND request_id IN (
           SELECT request_id
           FROM {{ DB }}.request_log
           WHERE uri = '/llamafile/v1/chat/completions/input_tokens'
              OR event_id IN (
                  SELECT event_id
                  FROM {{ DB }}.request_bodies
                  WHERE req_body LIKE '%You judge one completed response from an autonomous coding agent%')))
FORMAT TabSeparated