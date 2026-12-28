-- Restore drill (res/scripts/lifecycle/gateway-backup-restore-test.sh).
RESTORE DATABASE {{ DB }} FROM Disk('backups', '{{ NAME }}')
