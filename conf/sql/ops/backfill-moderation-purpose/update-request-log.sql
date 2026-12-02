-- backfill-moderation-purpose.sh: tag historical moderator request_log rows.
-- Deterministic protocol marker: only the moderator declares the
-- moderator_verdict tool. Idempotent: untagged rows only.
ALTER TABLE {{ DB }}.request_log
UPDATE purpose = 'moderation'
WHERE purpose = ''
  AND event_id IN (
      SELECT event_id
      FROM {{ DB }}.request_bodies
      WHERE req_body LIKE '%moderator_verdict%')
SETTINGS mutations_sync = 1