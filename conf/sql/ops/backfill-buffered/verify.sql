-- backfill-buffered.sh: post-classification posture. `remaining` MUST be 0
-- (idempotent, nothing left to mark); `marked` counts non-migrated streaming
-- rows now carrying buffered=1.
SELECT
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE is_stream = 1
       AND buffered = 0
       AND ttft_content_ms > 0
       AND event_id NOT LIKE 'ocm_%'
       AND (
           (ttft_first_byte_ms > 0 AND duration_ms - ttft_first_byte_ms < 100)
           OR duration_ms - ttft_content_ms < 100)) AS remaining,
    (SELECT count()
     FROM {{ DB }}.usage_log
     WHERE is_stream = 1
       AND buffered = 1
       AND event_id NOT LIKE 'ocm_%') AS marked
FORMAT TabSeparatedWithNames
