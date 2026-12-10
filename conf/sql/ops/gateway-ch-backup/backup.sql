-- Nightly ClickHouse backup (res/scripts/lifecycle/gateway-ch-backup.sh).
BACKUP DATABASE {{ DB }} TO Disk('backups', '{{ NAME }}')
