-- Quality-risk bargauge (p40). Mean of the six empirical-Bayes shrunk
-- quality rates (user pushback, system pushback, switched, cancels, aborts,
-- refusals), MoM fleet prior from session_model_facts, lower is better.
-- Ranked models only (>= 100 turns); unranked small samples live in p50.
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
        sum(user_rej_turns) AS urej_n,
        sum(system_rej_turns) AS srej_n,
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
        sum(urej_n) / nullIf(sumIf(fu_n, fu_n > 0), 0) AS mu_urej,
        sumIf(fu_n, fu_n > 0) AS n_urej,
        countIf(fu_n > 0) AS m_urej,
        sum(srej_n) / nullIf(sumIf(fu_n, fu_n > 0), 0) AS mu_srej,
        sumIf(fu_n, fu_n > 0) AS n_srej,
        countIf(fu_n > 0) AS m_srej,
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
        any(mu_urej) AS mu_urej,
        any(n_urej) AS n_urej,
        any(m_urej) AS m_urej,
        any(mu_srej) AS mu_srej,
        any(n_srej) AS n_srej,
        any(m_srej) AS m_srej,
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
        sumIf(fu_n * pow(urej_n / fu_n - p0.mu_urej, 2), fu_n > 0) / nullIf(any(p0.n_urej), 0) AS v_urej,
        sumIf(fu_n * pow(srej_n / fu_n - p0.mu_srej, 2), fu_n > 0) / nullIf(any(p0.n_srej), 0) AS v_srej,
        sumIf(tr_n * pow(sw_n / tr_n - p0.mu_sw, 2), tr_n > 0) / nullIf(any(p0.n_sw), 0) AS v_sw,
        sumIf(st_n * pow(ca_n / st_n - p0.mu_ca, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ca,
        sumIf(st_n * pow(ab_n / st_n - p0.mu_ab, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ab,
        sumIf(sessions_n * pow(rf_n / sessions_n - p0.mu_rf, 2), sessions_n > 0) / nullIf(any(p0.n_rf), 0) AS v_rf
    FROM ma
    CROSS JOIN p0
),
pr AS (
    SELECT
        mu_urej,
        ifNull(greatest(mu_urej * (1 - mu_urej) / nullIf(greatest(v_urej - mu_urej * (1 - mu_urej) * m_urej / nullIf(n_urej, 0), 1e-6), 0) - 1, 0), 1e6) AS k_urej,
        mu_srej,
        ifNull(greatest(mu_srej * (1 - mu_srej) / nullIf(greatest(v_srej - mu_srej * (1 - mu_srej) * m_srej / nullIf(n_srej, 0), 1e-6), 0) - 1, 0), 1e6) AS k_srej,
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
        pr.k_urej,
        pr.k_srej,
        pr.k_sw,
        pr.k_ca,
        pr.k_ab,
        pr.k_rf,
        ifNull((urej_n + k_urej * mu_urej) / nullIf(fu_n + k_urej, 0), mu_urej) AS urej_p,
        ifNull((srej_n + k_srej * mu_srej) / nullIf(fu_n + k_srej, 0), mu_srej) AS srej_p,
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
        (urej_p + srej_p + sw_p + ca_p + ab_p + rf_p) / 6 AS risk,
        sqrt(
            urej_p * (1 - urej_p) / (fu_n + k_urej + 1)
            + srej_p * (1 - srej_p) / (fu_n + k_srej + 1)
            + sw_p * (1 - sw_p) / (tr_n + k_sw + 1)
            + ca_p * (1 - ca_p) / (st_n + k_ca + 1)
            + ab_p * (1 - ab_p) / (st_n + k_ab + 1)
            + rf_p * (1 - rf_p) / (sessions_n + k_rf + 1)
        ) / 6 AS se
    FROM q
)
SELECT
    model AS name_str,
    round(100 * risk, 2) AS value
FROM qb
WHERE turns_n >= 100
    AND ('{{ gf_num('include_local') }}' = 'yes' OR model NOT IN (SELECT model FROM llm_gateway.model_registry WHERE is_local = 1))
ORDER BY value ASC