-- backfill-utility-purpose.sh: post-tagging posture. remaining MUST be 0
-- (idempotent, nothing left to mark); marked counts carry purpose=utility;
-- signals_left MUST be 0 (targeted delete converged).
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
           WHERE purpose = 'utility'
             AND request_id != '')) AS remaining,
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = 'utility') AS rl_marked,
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE purpose = 'utility') AS ul_marked,
    (SELECT count()
     FROM {{ DB }}.request_signals
     WHERE request_id IN (
         SELECT request_id
         FROM {{ DB }}.request_log
         WHERE purpose = 'utility'
           AND request_id != '')) AS signals_left
FORMAT TabSeparatedWithNames