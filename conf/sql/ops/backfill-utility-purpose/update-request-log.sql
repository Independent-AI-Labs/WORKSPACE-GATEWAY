-- backfill-utility-purpose.sh: tag historical utility request_log rows.
-- Deterministic marker: the title-generator system prompt in the body.
-- Idempotent: untagged rows only.
ALTER TABLE {{ DB }}.request_log
UPDATE purpose = 'utility'
WHERE purpose = ''
  AND event_id IN (
      SELECT event_id
      FROM {{ DB }}.request_bodies
      WHERE req_body LIKE '%You are a title generator%')
SETTINGS mutations_sync = 1