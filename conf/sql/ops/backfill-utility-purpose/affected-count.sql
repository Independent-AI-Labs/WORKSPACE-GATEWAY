-- backfill-utility-purpose.sh: historical utility (title-generator) rows.
-- Deterministic marker (no model or key heuristics): the opencode thread
-- title-generator system prompt in the persisted body. Counts request_log
-- rows still untagged plus the usage_log rows that join them by request_id.
SELECT
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = ''
       AND event_id IN (
           SELECT event_id
           FROM {{ DB }}.request_bodies
           WHERE req_body LIKE '%You are a title generator%'))
    +
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE purpose = ''
       AND request_id != ''
       AND request_id IN (
           SELECT request_id
           FROM {{ DB }}.request_log
           WHERE event_id IN (
               SELECT event_id
               FROM {{ DB }}.request_bodies
               WHERE req_body LIKE '%You are a title generator%')))
FORMAT TabSeparated