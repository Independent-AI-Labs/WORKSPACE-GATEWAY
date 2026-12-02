-- Down: drop the stored EB prior columns (pre-000022 weights layout).
ALTER TABLE llm_gateway.scoring_model_weights
    DROP COLUMN IF EXISTS mu_rej,
    DROP COLUMN IF EXISTS k_rej,
    DROP COLUMN IF EXISTS mu_sw,
    DROP COLUMN IF EXISTS k_sw,
    DROP COLUMN IF EXISTS mu_ca,
    DROP COLUMN IF EXISTS k_ca,
    DROP COLUMN IF EXISTS mu_ab,
    DROP COLUMN IF EXISTS k_ab