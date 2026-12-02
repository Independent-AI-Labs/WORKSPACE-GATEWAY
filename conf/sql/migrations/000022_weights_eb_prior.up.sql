-- AUDIT-SCORING-2026-11-29 Phase 2 completion: the empirical-Bayes fleet
-- prior (method of moments across models) is fitted with the weights and
-- stored versioned, so the score SQL applies exactly the prior the fit
-- used. One mu/kappa pair per factor (rejection, switch, cancel, abort).
ALTER TABLE llm_gateway.scoring_model_weights
    ADD COLUMN IF NOT EXISTS mu_rej Float64 AFTER w_logturns,
    ADD COLUMN IF NOT EXISTS k_rej Float64 AFTER mu_rej,
    ADD COLUMN IF NOT EXISTS mu_sw Float64 AFTER k_rej,
    ADD COLUMN IF NOT EXISTS k_sw Float64 AFTER mu_sw,
    ADD COLUMN IF NOT EXISTS mu_ca Float64 AFTER k_sw,
    ADD COLUMN IF NOT EXISTS k_ca Float64 AFTER mu_ca,
    ADD COLUMN IF NOT EXISTS mu_ab Float64 AFTER k_ca,
    ADD COLUMN IF NOT EXISTS k_ab Float64 AFTER mu_ab