-- migrate-opencode-stats.sh --compare-only: live gateway coverage keyed by
-- opencode session + canonical model + request-start millisecond stamp.
SELECT session_id, model, toUnixTimestamp64Milli(timestamp)
FROM {{ DB }}.request_log
WHERE session_id != ''
  AND timestamp >= toDateTime('{{ FROM_TS }}')
FORMAT TabSeparated