-- Backup freshness alert (AUDIT-PROVISIONING-2026-11-29 item 1): hours since
-- the last successful ClickHouse backup. Empty result (no backups recorded)
-- maps to NoData -> Alerting in the rule. system.backups is a non-persistent
-- view, so a server restart also reads as NoData until the next backup.
SELECT dateDiff('hour', max(end_time), now()) AS hours_since_backup
FROM system.backups
WHERE status = 'BACKUP_CREATED'
HAVING count() > 0