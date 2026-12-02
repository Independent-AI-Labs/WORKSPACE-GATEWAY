-- backfill-moderation-purpose.sh: tag the matching usage_log rows by
-- request_id after request_log is tagged. Idempotent: untagged rows only.
ALTER TABLE {{ DB }}.usage_log
UPDATE purpose = 'moderation'
WHERE purpose = ''
  AND request_id != ''
  AND request_id IN (
      SELECT request_id
      FROM {{ DB }}.request_log
      WHERE purpose = 'moderation'
        AND request_id != '')
SETTINGS mutations_sync = 1