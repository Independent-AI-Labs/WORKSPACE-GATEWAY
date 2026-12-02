-- Keep only the latest (max-sequence) row per version: the driver's
-- authoritative state. dirty flags of superseded marker rows are discarded.
INSERT INTO llm_gateway.schema_migrations_clean
SELECT version, argMax(dirty, sequence), max(sequence)
FROM llm_gateway.schema_migrations
GROUP BY version