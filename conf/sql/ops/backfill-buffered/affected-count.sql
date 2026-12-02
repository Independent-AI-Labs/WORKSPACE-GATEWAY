-- backfill-buffered.sh: historical rows the classification would mark
-- (read-only). A streaming row whose whole body arrived within 100 ms of the
-- first byte, or whose first content token arrived within 100 ms of EOF, was
-- delivered as a single burst and carries no incremental timing. Migrated
-- opencode rows (ocm_ event ids) keep real per-message timing and are never
-- reclassified.
SELECT count()
FROM {{ DB }}.usage_log
WHERE is_stream = 1
  AND buffered = 0
  AND ttft_content_ms > 0
  AND event_id NOT LIKE 'ocm_%'
  AND (
      (ttft_first_byte_ms > 0 AND duration_ms - ttft_first_byte_ms < 100)
      OR duration_ms - ttft_content_ms < 100)
FORMAT TabSeparated
