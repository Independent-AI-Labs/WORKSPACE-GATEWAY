-- Post-cleanup posture: one row per version, latest version clean.
SELECT count() AS rows, uniqExact(version) AS versions, max(version) AS latest,
       argMax(dirty, sequence) AS latest_dirty
FROM llm_gateway.schema_migrations
FORMAT TabSeparatedWithNames