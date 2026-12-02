-- backfill-benchmark-purpose.sh: post-tagging posture. remaining MUST be 0
-- (idempotent, nothing left to mark); marked counts carry purpose=benchmark;
-- signals_left MUST be 0 (targeted delete converged).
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
           WHERE purpose = 'benchmark'
             AND request_id != '')) AS remaining,
    (SELECT count()
     FROM {{ DB }}.request_log
     WHERE purpose = 'benchmark') AS rl_marked,
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE purpose = 'benchmark') AS ul_marked,
    (SELECT count()
     FROM {{ DB }}.request_signals
     WHERE request_id IN (
         SELECT request_id
         FROM {{ DB }}.request_log
         WHERE purpose = 'benchmark'
           AND request_id != '')) AS signals_left
FORMAT TabSeparatedWithNames