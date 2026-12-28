-- Restored tables with engine and row count
-- (res/scripts/lifecycle/gateway-backup-restore-test.sh).
SELECT
    name,
    engine,
    ifNull(toString(total_rows), '-') AS row_count
FROM system.tables
WHERE database = '{{ DB }}'
ORDER BY name
