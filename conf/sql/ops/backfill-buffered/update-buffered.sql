-- backfill-buffered.sh: mark historical single-burst SSE deliveries.
-- Mirrors the live sse-usage classification from the stored stamps: the
-- last-chunk stamp is not persisted, so the whole-body branch uses duration
-- (an upper bound on the last chunk) and only fires when even that bound is
-- inside the 100 ms burst window. Idempotent: buffered=0 rows only. Migrated
-- opencode rows keep real per-message timing and are never reclassified.
ALTER TABLE {{ DB }}.usage_log
UPDATE buffered = 1
WHERE is_stream = 1
  AND buffered = 0
  AND ttft_content_ms > 0
  AND event_id NOT LIKE 'ocm_%'
  AND (
      (ttft_first_byte_ms > 0 AND duration_ms - ttft_first_byte_ms < 100)
      OR duration_ms - ttft_content_ms < 100)
SETTINGS mutations_sync = 1
