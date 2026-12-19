-- Meme tier list (p51): contiguous S..F rows from posterior-dominance tiers,
-- six equal-weight quality-risk factors (user pushback + system pushback +
-- switched + cancels + aborts + refusals), same EB math as p40/p50. Pairwise P(b better than a) = Phi((a.risk -
-- b.risk) / sqrt(a.se^2 + b.se^2)) via the normal approximation; b beats a
-- at P >= 0.99. Running max of the dominance count keeps tiers monotonic in
-- risk; dense_rank makes labels contiguous and empty rows are dropped. Model
-- chips carry provider icons as CSS data-URI backgrounds, name, risk %, and
-- a hover popover with CI, expected rank / rank interval and decomposition.
-- Unranked small samples are excluded (they live in p50).
WITH s AS (SELECT * FROM llm_gateway.session_model_facts WHERE {{ time_filter('last_ts') }} AND key_id IN ({{ gf_str_multi('api_key') }}) AND model != ''),
ma AS (SELECT model, count() AS sessions_n, sum(turns) AS turns_n, sum(returned) AS ret_n, sum(friction) AS fric_n, sum(followup_turns) AS fu_n, sum(rej_turns) AS rej_n, sum(user_rej_turns) AS urej_n, sum(system_rej_turns) AS srej_n, sum(transitions) AS tr_n, sum(switch_away) AS sw_n, sum(streams) AS st_n, sum(cancels) AS ca_n, sum(aborts) AS ab_n, sum(refused) AS rf_n FROM s GROUP BY model),
p0 AS (SELECT sum(urej_n) / nullIf(sumIf(fu_n, fu_n > 0), 0) AS mu_urej, sumIf(fu_n, fu_n > 0) AS n_urej, countIf(fu_n > 0) AS m_urej, sum(srej_n) / nullIf(sumIf(fu_n, fu_n > 0), 0) AS mu_srej, sumIf(fu_n, fu_n > 0) AS n_srej, countIf(fu_n > 0) AS m_srej, sum(sw_n) / nullIf(sumIf(tr_n, tr_n > 0), 0) AS mu_sw, sumIf(tr_n, tr_n > 0) AS n_sw, countIf(tr_n > 0) AS m_sw, sum(ca_n) / nullIf(sumIf(st_n, st_n > 0), 0) AS mu_ca, sumIf(st_n, st_n > 0) AS n_st, countIf(st_n > 0) AS m_st, sum(ab_n) / nullIf(sumIf(st_n, st_n > 0), 0) AS mu_ab, sum(rf_n) / nullIf(sum(sessions_n), 0) AS mu_rf, sum(sessions_n) AS n_rf, count() AS m_rf FROM ma),
p1 AS (SELECT any(mu_urej) AS mu_urej, any(n_urej) AS n_urej, any(m_urej) AS m_urej, any(mu_srej) AS mu_srej, any(n_srej) AS n_srej, any(m_srej) AS m_srej, any(mu_sw) AS mu_sw, any(n_sw) AS n_sw, any(m_sw) AS m_sw, any(mu_ca) AS mu_ca, any(n_st) AS n_st, any(m_st) AS m_st, any(mu_ab) AS mu_ab, any(mu_rf) AS mu_rf, any(n_rf) AS n_rf, any(m_rf) AS m_rf, sumIf(fu_n * pow(urej_n / fu_n - p0.mu_urej, 2), fu_n > 0) / nullIf(any(p0.n_urej), 0) AS v_urej, sumIf(fu_n * pow(srej_n / fu_n - p0.mu_srej, 2), fu_n > 0) / nullIf(any(p0.n_srej), 0) AS v_srej, sumIf(tr_n * pow(sw_n / tr_n - p0.mu_sw, 2), tr_n > 0) / nullIf(any(p0.n_sw), 0) AS v_sw, sumIf(st_n * pow(ca_n / st_n - p0.mu_ca, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ca, sumIf(st_n * pow(ab_n / st_n - p0.mu_ab, 2), st_n > 0) / nullIf(any(p0.n_st), 0) AS v_ab, sumIf(sessions_n * pow(rf_n / sessions_n - p0.mu_rf, 2), sessions_n > 0) / nullIf(any(p0.n_rf), 0) AS v_rf FROM ma CROSS JOIN p0),
pr AS (SELECT mu_urej, ifNull(greatest(mu_urej * (1 - mu_urej) / nullIf(greatest(v_urej - mu_urej * (1 - mu_urej) * m_urej / nullIf(n_urej, 0), 1e-6), 0) - 1, 0), 1e6) AS k_urej, mu_srej, ifNull(greatest(mu_srej * (1 - mu_srej) / nullIf(greatest(v_srej - mu_srej * (1 - mu_srej) * m_srej / nullIf(n_srej, 0), 1e-6), 0) - 1, 0), 1e6) AS k_srej, mu_sw, ifNull(greatest(mu_sw * (1 - mu_sw) / nullIf(greatest(v_sw - mu_sw * (1 - mu_sw) * m_sw / nullIf(n_sw, 0), 1e-6), 0) - 1, 0), 1e6) AS k_sw, mu_ca, ifNull(greatest(mu_ca * (1 - mu_ca) / nullIf(greatest(v_ca - mu_ca * (1 - mu_ca) * m_st / nullIf(n_st, 0), 1e-6), 0) - 1, 0), 1e6) AS k_ca, mu_ab, ifNull(greatest(mu_ab * (1 - mu_ab) / nullIf(greatest(v_ab - mu_ab * (1 - mu_ab) * m_st / nullIf(n_st, 0), 1e-6), 0) - 1, 0), 1e6) AS k_ab, mu_rf, ifNull(greatest(mu_rf * (1 - mu_rf) / nullIf(greatest(v_rf - mu_rf * (1 - mu_rf) * m_rf / nullIf(n_rf, 0), 1e-6), 0) - 1, 0), 1e6) AS k_rf FROM p1),
q AS (SELECT ma.*, pr.k_urej, pr.k_srej, pr.k_sw, pr.k_ca, pr.k_ab, pr.k_rf, ifNull((urej_n + k_urej * mu_urej) / nullIf(fu_n + k_urej, 0), mu_urej) AS urej_p, ifNull((srej_n + k_srej * mu_srej) / nullIf(fu_n + k_srej, 0), mu_srej) AS srej_p, ifNull((sw_n + k_sw * mu_sw) / nullIf(tr_n + k_sw, 0), mu_sw) AS sw_p, ifNull((ca_n + k_ca * mu_ca) / nullIf(st_n + k_ca, 0), mu_ca) AS ca_p, ifNull((ab_n + k_ab * mu_ab) / nullIf(st_n + k_ab, 0), mu_ab) AS ab_p, ifNull((rf_n + k_rf * mu_rf) / nullIf(sessions_n + k_rf, 0), mu_rf) AS rf_p FROM ma CROSS JOIN pr),
qb AS (SELECT *, (urej_p + srej_p + sw_p + ca_p + ab_p + rf_p) / 6 AS risk, sqrt(urej_p * (1 - urej_p) / (fu_n + k_urej + 1) + srej_p * (1 - srej_p) / (fu_n + k_srej + 1) + sw_p * (1 - sw_p) / (tr_n + k_sw + 1) + ca_p * (1 - ca_p) / (st_n + k_ca + 1) + ab_p * (1 - ab_p) / (st_n + k_ab + 1) + rf_p * (1 - rf_p) / (sessions_n + k_rf + 1)) / 6 AS se, turns_n >= 100 AS ranked FROM q),
qc AS (SELECT *, greatest(0, risk - 1.96 * se) AS lo, least(1, risk + 1.96 * se) AS hi FROM qb),
prc AS (SELECT model, (sum(cost_input_uncached) / nullIf(sum(greatest(prompt_tokens - cached_tokens - cache_write_tokens, 0)), 0) + sum(cost_output) / nullIf(sum(greatest(completion_tokens - reasoning_tokens, 0)), 0)) / 2 * 1e6 AS price, sum(cost_input_uncached) / nullIf(sum(greatest(prompt_tokens - cached_tokens - cache_write_tokens, 0)), 0) * 1e6 AS rate_in, sum(cost_output) / nullIf(sum(greatest(completion_tokens - reasoning_tokens, 0)), 0) * 1e6 AS rate_out, sum(cost_cached) / nullIf(sum(cached_tokens), 0) * 1e6 AS rate_cache, avg(price) OVER () AS mprice FROM llm_gateway.usage_log WHERE {{ time_filter('timestamp') }} AND model != '' AND cost_source != 'unknown' AND purpose NOT IN ('moderation', 'benchmark', 'utility') GROUP BY model),
rankbase AS (SELECT qc.model AS model, qc.risk AS risk, qc.se AS se, ifNull(qc.risk * (greatest(ifNull(prc.price, prc.mprice), 0.01) / nullIf(prc.mprice, 0)), qc.risk) AS nrisk, ifNull(qc.se * (greatest(ifNull(prc.price, prc.mprice), 0.01) / nullIf(prc.mprice, 0)), qc.se) AS nse FROM qc LEFT JOIN prc ON qc.model = prc.model WHERE qc.ranked),
rankarr AS (SELECT CAST(groupArray(tuple(model, risk, se, nrisk, nse)), 'Array(Tuple(model String, risk Float64, se Float64, nrisk Float64, nse Float64))') AS base, CAST(groupArrayIf(tuple(model, nrisk, nse), '{{ gf_num('include_local') }}' = 'yes' OR model NOT IN (SELECT model FROM llm_gateway.model_registry WHERE is_local = 1)), 'Array(Tuple(model String, nrisk Float64, nse Float64))') AS price FROM rankbase),
rankraw AS (SELECT tupleElement(base[i], 'model') AS model, tupleElement(base[i], 'risk') AS risk, tupleElement(base[i], 'nrisk') AS nrisk, arrayMap((a, b) -> 0.5 * (1 + erf((a.risk - b.risk) / (sqrt(2) * (sqrt(a.se * a.se + b.se * b.se) + 1e-12)))) * (a.model != b.model), CAST(arrayMap(j -> base[i], base), 'Array(Tuple(model String, risk Float64, se Float64, nrisk Float64, nse Float64))'), base) AS raw_p, arrayMap((a, b) -> 0.5 * (1 + erf((a.nrisk - b.nrisk) / (sqrt(2) * (sqrt(a.nse * a.nse + b.nse * b.nse) + 1e-12)))) * (a.model != b.model), CAST(arrayMap(j -> base[i], base), 'Array(Tuple(model String, risk Float64, se Float64, nrisk Float64, nse Float64))'), price) AS price_p FROM rankarr ARRAY JOIN arrayEnumerate(base) AS i),  -- noqa: RF03
ranked AS (SELECT model, risk, nrisk, 1 + arraySum(raw_p) AS erank, sqrt(arraySum(arrayMap(p -> p * (1 - p), raw_p))) AS erank_se, arrayCount(p -> p >= 0.99, raw_p) AS dom_better, 1 + arraySum(price_p) AS nerank, sqrt(arraySum(arrayMap(p -> p * (1 - p), price_p))) AS nerank_se, arrayCount(p -> p >= 0.99, price_p) AS ndom_better FROM rankraw),
rankwin AS (SELECT model, erank, erank_se, nerank, nerank_se, max(dom_better) OVER (ORDER BY risk ASC, erank ASC, model ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS raw, max(ndom_better) OVER (ORDER BY nrisk ASC, nerank ASC, model ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS nraw FROM ranked),
t AS (SELECT model, erank, erank_se, nerank, nerank_se, dense_rank() OVER (ORDER BY raw ASC) AS tier, dense_rank() OVER (ORDER BY nraw ASC) AS ntier FROM rankwin),
graded AS (SELECT qc.model AS model, t.erank AS erank, t.erank_se AS erank_se, t.nerank AS nerank, t.nerank_se AS nerank_se, t.ntier AS tiern, count() OVER () AS nmodels, least(t.tier, 7) AS tier, toString(round(100 * qc.risk, 2)) AS riskstr, concat(toString(round(100 * qc.lo, 2)), ' .. ', toString(round(100 * qc.hi, 2))) AS cistr, multiIf(qc.model LIKE 'claude-%', 'claude', qc.model LIKE 'gpt-%', 'openai', qc.model LIKE 'gemini-%', 'gemini', qc.model LIKE 'deepseek-%', 'deepseek', qc.model LIKE 'qwen%', 'qwen', qc.model LIKE 'kimi-%', 'moonshot', qc.model LIKE 'grok-%', 'grok', qc.model LIKE 'glm-%', 'zhipu', qc.model = 'big-pickle', 'bigpickle', '') AS prov, transform(qc.model, ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5', 'claude-fable-5-2', 'claude-fable-5-1', 'gpt-5.6-luna', 'gpt-5.6-sol', 'gemini-3.8-flash', 'deepseek-v4.1-flash', 'deepseek-v4.1-flash-1017', 'deepseek-v4.1-flash-1214', 'deepseek-v4-flash', 'qwen4-max', 'qwen3.8-max', 'kimi-k3', 'kimi-k3.1-pro', 'grok-4.7', 'glm-5.3', 'big-pickle', 'minicpm5-1b-q8_0.gguf', 'minicpm5-2b-fp8-q8_0.gguf'], ['Claude Opus 5.5', 'Claude Sonnet 5.5', 'Claude Haiku 5.5', 'Claude Fable 5.2', 'Claude Fable 5.1', 'GPT 5.6 Luna', 'GPT 5.6 Sol', 'Gemini 3.8 Flash', 'DeepSeek V4.1 Flash', 'DeepSeek V4.1 Flash 1017', 'DeepSeek V4.1 Flash 1214', 'DeepSeek V4 Flash', 'Qwen4 Max', 'Qwen3.8 Max', 'Kimi K3', 'Kimi K3.1 Pro', 'Grok 4.7', 'GLM 5.3', 'Big Pickle', 'MiniCPM5 1B Q8', 'MiniCPM5 2B FP8 Q8'], concat(upper(substring(qc.model, 1, 1)), substring(qc.model, 2))) AS human, concat(toString(round(100 * qc.urej_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.urej_p * (1 - qc.urej_p) / (qc.fu_n + qc.k_urej + 1)), 2))) AS urejstr, concat(toString(round(100 * qc.srej_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.srej_p * (1 - qc.srej_p) / (qc.fu_n + qc.k_srej + 1)), 2))) AS srejstr, concat(toString(round(100 * qc.sw_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.sw_p * (1 - qc.sw_p) / (qc.tr_n + qc.k_sw + 1)), 2))) AS swstr, concat(toString(round(100 * qc.ca_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.ca_p * (1 - qc.ca_p) / (qc.st_n + qc.k_ca + 1)), 2))) AS castr, concat(toString(round(100 * qc.ab_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.ab_p * (1 - qc.ab_p) / (qc.st_n + qc.k_ab + 1)), 2))) AS abstr, concat(toString(round(100 * qc.rf_p, 2)), '% +/- ', toString(round(100 * 1.96 * sqrt(qc.rf_p * (1 - qc.rf_p) / (qc.sessions_n + qc.k_rf + 1)), 2))) AS rfstr, toString(round(100 * qc.fric_n / nullIf(qc.turns_n, 0), 2)) AS fricstr, toString(round(100 * qc.ret_n / nullIf(qc.sessions_n, 0), 1)) AS repeatstr, qc.sessions_n AS sessions_n, qc.turns_n AS turns_n, qc.risk AS risknum, ifNull(prc.price, 0) AS price, least(greatest(ifNull(prc.price, 0), 1), 50) AS pc, if(isNull(prc.price), '', concat('avg. $', toString(round(ifNull(prc.price, 0), 2)), ' / 1M')) AS pricestr, concat('#', leftPad(hex(toUInt8(round(multiIf(pc <= 15, 255 * (pc - 1) / 14, pc <= 30, 255, 255 - 116 * (pc - 30) / 20)))), 2, '0'), leftPad(hex(toUInt8(round(multiIf(pc <= 15, 128 + 37 * (pc - 1) / 14, pc <= 30, 165 - 165 * (pc - 15) / 15, 0)))), 2, '0'), '00') AS pricecolor, if(isNull(prc.price), 'n/a', concat('$', toString(round(ifNull(prc.rate_in, 0), 2)), ' / $', toString(round(ifNull(prc.rate_out, 0), 2)), ' / $', toString(round(ifNull(prc.rate_cache, 0), 2)))) AS tokstr, ifNull(qc.risk * (greatest(ifNull(prc.price, prc.mprice), 0.01) / nullIf(prc.mprice, 0)), qc.risk) AS nrisk FROM qc INNER JOIN t ON qc.model = t.model LEFT JOIN prc ON qc.model = prc.model WHERE qc.ranked AND ('{{ gf_num('include_local') }}' = 'yes' OR qc.model NOT IN (SELECT model FROM llm_gateway.model_registry WHERE is_local = 1))),
chips AS (
    SELECT
        graded.tier AS tier,
        concat(
            '<span class="tl-chip tl-i-', graded.prov, '">',
            '<span class="tl-price" style="color:', graded.pricecolor, '">', graded.pricestr, '</span>',
            '<span class="tl-name">', graded.human, '</span>',
            '<span class="tl-prov">', transform(graded.prov, ['claude', 'openai', 'gemini', 'deepseek', 'qwen', 'moonshot', 'grok', 'zhipu', 'bigpickle'], ['Anthropic', 'OpenAI', 'Google', 'DeepSeek', 'Alibaba', 'Moonshot', 'xAI', 'Zhipu', 'OpenCode'], ''), '</span>',
            '<span class="tl-risk">', graded.riskstr, '%</span>',
            '<span class="tl-pop"><span class="tl-pop-h">', graded.human, ' - quality risk ', graded.riskstr, '%</span>',
            '<span class="tl-pop-sub">95% CI ', graded.cistr, ' - mean of the six problem rates, lower is better</span>',
            '<table class="tl-pop-t">',
            '<tr class="tl-pop-price"><td>Token pricing $/1M (in/out/cache)</td><td>', graded.tokstr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>User Pushback</td><td>', graded.urejstr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>System Pushback</td><td>', graded.srejstr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>User Switched</td><td>', graded.swstr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>User Cancels</td><td>', graded.castr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>Provider aborts</td><td>', graded.abstr, '</td></tr>',
            '<tr class="tl-pop-rate"><td>Provider refusals (whole session)</td><td>', graded.rfstr, '</td></tr>',
            '<tr><td>Expected rank (normal approx.)</td><td>',
            multiIf({{ gf_str('nprice') }} = '1',
                concat(toString(round(graded.nerank, 1)), ' (95% ', toString(toUInt32(greatest(1, round(graded.nerank - 1.96 * graded.nerank_se)))), '..', toString(toUInt32(least(toFloat64(graded.nmodels), round(graded.nerank + 1.96 * graded.nerank_se)))), ') of ', toString(toUInt32(graded.nmodels))),
                concat(toString(round(graded.erank, 1)), ' (95% ', toString(toUInt32(greatest(1, round(graded.erank - 1.96 * graded.erank_se)))), '..', toString(toUInt32(least(toFloat64(graded.nmodels), round(graded.erank + 1.96 * graded.erank_se)))), ') of ', toString(toUInt32(graded.nmodels)))),
            '</td></tr>',
            '<tr><td>Friction /100 reqs (context)</td><td>', graded.fricstr, '</td></tr>',
            '<tr><td>Repeat use % (context)</td><td>', graded.repeatstr, '</td></tr>',
            '<tr><td>Sessions / turns</td><td>', toString(graded.sessions_n), ' / ', toString(graded.turns_n), '</td></tr>',
            '</table>',
            '<span class="tl-pop-foot">Each rate shows rate% +/- 95% CI. Small samples shrink toward the fleet average.</span>',
            '</span></span>'
        ) AS chip,
        graded.risknum AS risknum,
        graded.price AS pricenum,
        least(graded.tiern, 7) AS tiern,
        graded.nrisk AS nrisknum
    FROM graded
),
letters AS (
    SELECT 1 AS tier, 'S' AS letter
    UNION ALL SELECT 2 AS tier, 'A' AS letter
    UNION ALL SELECT 3 AS tier, 'B' AS letter
    UNION ALL SELECT 4 AS tier, 'C' AS letter
    UNION ALL SELECT 5 AS tier, 'D' AS letter
    UNION ALL SELECT 6 AS tier, 'E' AS letter
    UNION ALL SELECT 7 AS tier, 'F' AS letter
)
SELECT letter, cells
FROM (
    SELECT
        letters.tier AS tier,
        letters.letter AS letter,
        if({{ gf_str('nprice') }} = '1',
            arrayStringConcat(arrayMap(x -> x.3, arraySort(groupArrayIf(tuple(chips.nrisknum, chips.pricenum, chips.chip), chips.chip != '' AND chips.tiern = letters.tier))), ''),
            arrayStringConcat(arrayMap(x -> x.3, arraySort(groupArrayIf(tuple(chips.risknum, chips.pricenum, chips.chip), chips.chip != '' AND chips.tier = letters.tier))), '')
        ) AS cells
    FROM letters
    LEFT JOIN chips ON (chips.tier = letters.tier OR chips.tiern = letters.tier)
    GROUP BY letters.tier, letters.letter
) WHERE cells != ''
ORDER BY tier ASC