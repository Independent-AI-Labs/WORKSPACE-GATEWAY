-- backfill-moderation-purpose.sh: post-tagging posture. remaining MUST be 0
-- (idempotent, nothing left to mark); marked counts carry purpose=moderation.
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
           WHERE purpose = 'moderation'
             AND request_id != '')) AS remaining,
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = 'moderation') AS rl_marked,
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE purpose = 'moderation') AS ul_marked
FORMAT TabSeparatedWithNames