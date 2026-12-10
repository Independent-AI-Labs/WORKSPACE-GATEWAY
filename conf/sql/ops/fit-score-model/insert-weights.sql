-- Weight insert for the retired retention fit (audit trail only; the serving
-- score reads the EB quality rates, not these weights). ClickHouse-style query
-- parameters are substituted by res/scripts/telemetry/fit-score-model.py (its own loader,
-- not the shell renderer).
INSERT INTO {db:String}.scoring_model_weights
    (version, fitted_ts, intercept, w_rej, w_sw, w_ca, w_ab, w_fric,
     w_logturns, mu_rej, k_rej, mu_sw, k_sw, mu_ca, k_ca, mu_ab, k_ab,
     train_rows, val_rows, val_auc, val_brier, notes)
VALUES
    ({version:UInt64}, now64(3), {vals:String}, {prior_vals:String},
     {train_rows:UInt64}, {val_rows:UInt64}, {val_auc:Float64}, {val_brier:Float64}, {notes:String})
