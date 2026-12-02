-- backfill-moderation-purpose.sh: historical moderation/classification rows.
-- The moderator's wire protocol always declares the moderator_verdict tool,
-- so its persisted request bodies carry a deterministic marker (no model or
-- key heuristics). Counts request_log rows still untagged plus the usage_log
-- rows that join them by request_id.
SELECT
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = ''
       AND event_id IN (
           SELECT event_id
           FROM {{ DB }}.request_bodies
           WHERE req_body LIKE '%moderator_verdict%'))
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
               WHERE req_body LIKE '%moderator_verdict%')))
FORMAT TabSeparated