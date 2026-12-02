-- backfill-utility-purpose.sh: drop signals of tagged utility requests.
-- Lightweight delete (mask-based): targeted, no rewrite of unaffected rows.
-- The crunch fetch excludes purpose='utility', so future runs never
-- re-create them.
DELETE FROM {{ DB }}.request_signals
WHERE request_id IN (
    SELECT request_id
    FROM {{ DB }}.request_log
    WHERE purpose = 'utility'
      AND request_id != '')