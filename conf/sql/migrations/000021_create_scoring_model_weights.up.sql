-- AUDIT-SCORING-2026-11-29 Phase 4: learned weights for the retention-anchored
-- score. One row per fit (versioned). res/scripts/fit-score-model.py writes
-- it, the score SQL reads the latest version. Weights are learned from the
-- 7-day retention label, validated on a time-split holdout.
CREATE TABLE IF NOT EXISTS llm_gateway.scoring_model_weights (
    version      UInt64,
    fitted_ts    DateTime64(3),
    intercept    Float64,
    w_rej        Float64,
    w_sw         Float64,
    w_ca         Float64,
    w_ab         Float64,
    w_fric       Float64,
    w_logturns   Float64,
    train_rows   UInt32,
    val_rows     UInt32,
    val_auc      Float64,
    val_brier    Float64,
    notes        String
)
ENGINE = ReplacingMergeTree(version)
ORDER BY version
SETTINGS index_granularity = 8192