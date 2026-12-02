-- migrate-opencode-stats.sh --compare-only: event ids of already-migrated
-- usage rows (ocm_<opencode message id>).
SELECT event_id
FROM {{ DB }}.usage_log
WHERE event_id LIKE 'ocm_%'
FORMAT TabSeparated