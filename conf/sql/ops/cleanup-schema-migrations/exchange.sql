-- Atomic swap (run alone: ClickHouse HTTP rejects multi-statements).
EXCHANGE TABLES llm_gateway.schema_migrations AND llm_gateway.schema_migrations_clean