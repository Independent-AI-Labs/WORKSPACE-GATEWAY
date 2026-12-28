-- Low free space alert (REQ-SECURITY-HARDENING FR-4.3): lowest free percentage
-- across ClickHouse disks. Counts everything on the volume, including local
-- backup archives, which system.parts does not see.
SELECT round(min(free_space / total_space) * 100, 2) AS free_pct
FROM system.disks
WHERE total_space > 0
