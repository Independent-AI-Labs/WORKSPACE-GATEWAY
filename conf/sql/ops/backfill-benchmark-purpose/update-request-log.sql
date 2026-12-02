-- backfill-benchmark-purpose.sh: tag historical benchmark request_log rows.
-- Deterministic markers: the classifier task prompt in the body, or the
-- benchmark-only input_tokens probe URI. Idempotent: untagged rows only.
ALTER TABLE {{ DB }}.request_log
UPDATE purpose = 'benchmark'
WHERE purpose = ''
  AND (uri = '/llamafile/v1/chat/completions/input_tokens'
       OR event_id IN (
           SELECT event_id
           FROM {{ DB }}.request_bodies
           WHERE req_body LIKE '%You judge one completed response from an autonomous coding agent%'))
SETTINGS mutations_sync = 1