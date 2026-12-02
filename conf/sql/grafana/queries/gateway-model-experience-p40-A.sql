-- Quality-risk bargauge (p40). Same math as p47/p50: mean of the five
-- empirical-Bayes shrunk quality rates, MoM fleet prior from
-- session_model_facts, lower is better. Ranked models only (>= 100 turns
-- ); unranked small samples live in the p50 table.
WITH s AS (
    SELECT *
    FROM llm_gateway.session_model_facts
    WHERE {{ time_filter('last_ts') }}
        AND key_id IN ({{ gf_str_multi('api_key') }})
        AND model != ''
),
ma AS (
    SELECT
        model,
        count() AS sessions_n,
        sum(turns) AS turns_n,
        sum(returned) AS ret_n,
        sum(followup_turns) AS fu_n,
        sum(rej_turns) AS rej_n,
        sum(transitions) AS tr_n,
        sum(switch_away) AS sw_n,
        sum(streams) AS st_n,
        sum(cancels) AS ca_n,
        sum(aborts) AS ab_n,
        sum(refused) AS rf_n,
        sum(friction) AS fric_n
    FROM s
    GROUP BY model
),
p0 AS (
    SELECT
        sum(rej_n) / nullIf(sumIf(fu_n, fu_n > 0), 0) AS mu_rej,
        sumIf(fu_n, fu_n > 0) AS n_rej,
        countIf(fu_n > 0) AS m_rej,
        sum(sw_n) / nullIf(sumIf(tr_n, tr_n > 0), 0) AS mu_sw,
        sumIf(tr_n, tr_n > 0) AS n_sw,
        countIf(tr_n > 0) AS m_sw,
        sum(ca_n) / nullIf(sumIf(st_n, st_n > 0), 0) AS mu_ca,
        sumIf(st_n, st_n > 0) AS n_st,
        countIf(st_n > 0) AS m_st,
        sum(ab_n) / nullIf(sumIf(st_n, st_n > 0), 0) AS mu_ab,
        sum(rf_n) / nullIf(sum(sessions_n), 0) AS mu_rf,
        sum(sessions_n) AS n_rf,
        count() AS m_rf
    FROM ma
),
p1 AS (
    SELECT
        any(mu_rej) AS mu_rej,
        any(n_rej) AS n_rej,
        any(m_rej) AS m_rej,
        any(mu_sw) AS mu_sw,
        any(n_sw) AS n_sw,
        any(m_sw) AS m_sw,
        any(mu_ca) AS mu_ca,
        any(n_st) AS n_st,
        any(m_st) AS m_st,
        any(mu_ab) AS mu_ab,
        any(mu_rf) AS mu_rf,
        any(n_rf) AS n_rf,
        any(m_rf) AS m_rf,
        sumIf(fu_n * pow(rej_n / fu_n - p0.mu_rej, 2), fu_n > 0) / nullIf(any(p0.n_rej), 0) AS v_rej,
        sumIf(tr_n * pow(sw_n / tr_n - p0.mu_sw, 2), tr_n > 0) / nullIf(any(p0.n_sw), 0) AS v_sw,
        sumIf(st_n * pow(ca_n / st_n - p0.mu_ca, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ca,
        sumIf(st_n * pow(ab_n / st_n - p0.mu_ab, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ab,
        sumIf(sessions_n * pow(rf_n / sessions_n - p0.mu_rf, 2), sessions_n > 0) / nullIf(any(p0.n_rf), 0) AS v_rf
    FROM ma
    CROSS JOIN p0
),
pr AS (
    SELECT
        mu_rej,
        ifNull(greatest(mu_rej * (1 - mu_rej) / nullIf(greatest(v_rej - mu_rej * (1 - mu_rej) * m_rej / nullIf(n_rej, 0), 1e-6), 0) - 1, 0), 1e6) AS k_rej,
        mu_sw,
        ifNull(greatest(mu_sw * (1 - mu_sw) / nullIf(greatest(v_sw - mu_sw * (1 - mu_sw) * m_sw / nullIf(n_sw, 0), 1e-6), 0) - 1, 0), 1e6) AS k_sw,
        mu_ca,
        ifNull(greatest(mu_ca * (1 - mu_ca) / nullIf(greatest(v_ca - mu_ca * (1 - mu_ca) * m_st / nullIf(n_st, 0), 1e-6), 0) - 1, 0), 1e6) AS k_ca,
        mu_ab,
        ifNull(greatest(mu_ab * (1 - mu_ab) / nullIf(greatest(v_ab - mu_ab * (1 - mu_ab) * m_st / nullIf(n_st, 0), 1e-6), 0) - 1, 0), 1e6) AS k_ab,
        mu_rf,
        ifNull(greatest(mu_rf * (1 - mu_rf) / nullIf(greatest(v_rf - mu_rf * (1 - mu_rf) * m_rf / nullIf(n_rf, 0), 1e-6), 0) - 1, 0), 1e6) AS k_rf
    FROM p1
),
q AS (
    SELECT
        ma.*,
        pr.k_rej,
        pr.k_sw,
        pr.k_ca,
        pr.k_ab,
        pr.k_rf,
        ifNull((rej_n + k_rej * mu_rej) / nullIf(fu_n + k_rej, 0), mu_rej) AS rej_p,
        ifNull((sw_n + k_sw * mu_sw) / nullIf(tr_n + k_sw, 0), mu_sw) AS sw_p,
        ifNull((ca_n + k_ca * mu_ca) / nullIf(st_n + k_ca, 0), mu_ca) AS ca_p,
        ifNull((ab_n + k_ab * mu_ab) / nullIf(st_n + k_ab, 0), mu_ab) AS ab_p,
        ifNull((rf_n + k_rf * mu_rf) / nullIf(sessions_n + k_rf, 0), mu_rf) AS rf_p
    FROM ma
    CROSS JOIN pr
),
qb AS (
    SELECT
        *,
        (rej_p + sw_p + ca_p + ab_p + rf_p) / 5 AS risk,
        sqrt(
            rej_p * (1 - rej_p) / (fu_n + k_rej + 1)
            + sw_p * (1 - sw_p) / (tr_n + k_sw + 1)
            + ca_p * (1 - ca_p) / (st_n + k_ca + 1)
            + ab_p * (1 - ab_p) / (st_n + k_ab + 1)
            + rf_p * (1 - rf_p) / (sessions_n + k_rf + 1)
        ) / 5 AS se
    FROM q
)
SELECT
    model AS name_str,
    round(100 * risk, 2) AS value
FROM qb
WHERE turns_n >= 100
    AND ('{{ gf_num('include_local') }}' = 'yes' OR model NOT IN (SELECT model FROM llm_gateway.model_registry WHERE is_local = 1))
ORDER BY value ASC