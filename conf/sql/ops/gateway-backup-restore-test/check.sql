-- Checksum check of one restored table; prints 1 when intact
-- (res/scripts/lifecycle/gateway-backup-restore-test.sh).
CHECK TABLE {{ DB }}.{{ TABLE }} SETTINGS check_query_single_value_result = 1
