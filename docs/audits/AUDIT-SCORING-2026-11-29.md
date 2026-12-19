# AUDIT-SCORING-2026-11-29

Scientific audit of the model experience score (p40/p47) and the remediation
plan. Operator order: rebuild the scoring scientifically (Option A:
retention-anchored, learned weights), not by tuning goalposts; and process
ALL text - no 256 KiB cap anywhere.

Scope: `conf/sql/grafana/queries/gateway-model-experience-p40-A.sql`,
`-p47-A.sql`, `conf/sql/clickhouse-init.sql` (`request_signals`),
`res/scripts/usefulness/cruncher.lua`, `conf/apisix.yaml.j2` (http-logger
caps), SPEC-USEFULNESS-TELEMETRY §6.

---

## 1. The current formula, exposed

```
index_f   = clamp(1 - rate_f / goalpost_f, 0.05, 1)   (no data -> 0.5)
PAI       = (rej_i * sw_i * canc_i)^(1/3)
Reliability = ab_i
Overall   = 100 * sqrt(PAI * Reliability)
          = 100 * (rej_i * sw_i * canc_i)^(1/6) * ab_i^(1/2)
```

Goalposts: rejection 50%, switch 100%, cancel 5%, abort 5%.
Gates: usage >= 100, reqs >= 30, fu > 0 (2026-11-29), sessions >= 2 requests
(2026-11-29), streams < 100 -> cancel neutral.

**The exponents are hidden weights.** Aborts enter at 1/2; each adherence
factor at 1/6. One reliability indicator outweighs each adherence indicator
3:1. Nobody chose this - it fell out of the nesting.

**"Switched-away has too much weight" is a symptom.** In geometric
aggregation weights are *trade-offs*, not importance coefficients
(OECD/JRC Handbook §1.6). Switching dominates the composite's variance
because its base rate is high (20-50%) and variable, while cancels sit near
zero. The linear goalpost map rescales without logging: a 100% goalpost makes
switching lenient per point, but its spread carries the score. Tuning
goalposts moves the distortion; it does not remove it.

---

## 2. Statistical flaws (complete list)

1. **Hidden unjustified exponents** (§1). The nesting defines weights nobody
   approved.
2. **Arbitrary linear normalization.** `1 - rate/g` assumes ratio-scale
   utility with magic constants (50/100/5/5). No empirical basis. Defensible
   alternatives: min-max, z-score, percentile, or model-based normalization
   (Handbook §1.5).
3. **No uncertainty quantification.** Point estimates only; n=31 and
   n=100,000 score identically. No intervals, no shrinkage. Binary gates are
   cliff-edges. Fix: empirical-Bayes beta-binomial shrinkage to a fleet
   prior + posterior intervals (Efron-Morris baseball; standard practice for
   rate leaderboards).
4. **Winner's curse / rank noise.** Ranking ~12 noisy estimates rewards
   sampling luck; ranks unstable, differences untested. LLM-leaderboard
   evidence (arXiv:2611.22227, 2026): top-rank overstatement is real;
   bootstrap rank intervals + tiers recommended instead of precise ranks.
5. **Informative missingness treated as neutral.** `ifNull -> 0.5` and
   `streams < 100 -> 0.5` inject fake data. Missingness correlates with
   usage style. (fu=0 models were removed 2026-11-29 for exactly this;
   switch-missing and small-stream neutrals remain.)
6. **Floor censoring.** Everything above goalpost collapses to 0.05: 60% and
   99% rejection indistinguishable. Tail information destroyed; improvement
   plateaus invisible.
7. **Correlated indicators double-count.** One angry user cancels, swears,
   and switches. The geometric mean multiplies correlated penalties as if
   independent (Handbook §1.6 warns explicitly). Effective n smaller than
   assumed.
8. **Clustering ignored.** Requests within session/user are correlated;
   binomial-style precision is overstated. Inference must resample
   sessions/users (cluster bootstrap).
9. **Right-censoring of sessions.** "Last request in window" is not session
   end. Active sessions at the window edge are misclassified. Switching is a
   time-to-event process; needs survival/competing-risks treatment.
10. **Multi-model interleaving penalizes all participants** (documented
    heuristic). A session using 3 models for 3 tasks counts as abandonment
    against all 3. Attribution must be per-transition.
11. **Mixed units.** Session-level switch rate × request-level cancel rate ×
    request-level rejection rate in one product; no common denominator.
    Short-session and long-session models are not comparable.
12. **Confounding / Simpson's paradox.** Raw rates mix task difficulty,
    client, key, era, prompt length. Users assign hard tasks to strong
    models, penalizing them. No risk adjustment.
13. **Non-stationarity.** Fixed windows mix model versions, dictionary
    versions, route fixes. No recency weighting, no version awareness.
14. **No construct validation.** Nothing checks the score against ground
    truth (retention, explicit feedback, task success). Lexicon proxy has
    unknown sensitivity/specificity. Handbook: theoretical framework first,
    then statistical coherence checks.
15. **Constant-elasticity substitutability.** Geometric mean implies a 10%
    relative gain anywhere is equally valuable at any absolute level. No
    diminishing returns; partial compensability where non-compensability may
    be wanted (Handbook §1.6).
16. **Cold-start bias.** Volume gates exclude new models until traffic
    accumulates; shrinkage handles this instead.

---

## 3. Other issues (measurement & engineering)

- **256 KiB request-body cap** (`conf/apisix.yaml.j2`, http-logger
  `max_req_body_bytes: 262144` on all 18 routes) + **1 MiB response cap**
  (`max_resp_body_bytes: 1048576`). Long sessions truncate into invalid JSON
  → `parsed=0` → missingness correlated with heavy usage; friction counts a
  lower bound; last-message extraction loses the actual last message on long
  histories. **Operator order: remove caps everywhere.** Storage headroom
  verified: ws-fast 585 G free; bodies TTL 13 months already bounds growth.
- **Lexicon validity.** English-only, culturally biased profanity list,
  narrow frustration phrases; measures language style, not rejection.
  Dictionary-version drift breaks historical comparability (dict_version is
  recorded but scores mix versions).
- **`is_followup` is a packaging artifact** - presence of assistant messages
  in the body, not true turn structure; varies by client.
- **Cancel ≠ dissatisfaction** (early answer, impatience, UI, long tasks).
  **Abort ≠ provider quality** (network/route/client timeouts mixed in).
- **session_id trust.** Clients omit/spoof; migrated opencode rows carry
  synthetic sessions and repaired fields - mixed provenance in one score.
- **Purpose tagging is compliance-based.** Untagged synthetic traffic
  remains (minicpm5-1b residual includes unmarked sessionless calls).
- **No cost/latency dimension.** "Good" says nothing about value.
- **Goodhart exposure.** Once targeted, clients can game retries/session
  shapes.
- **Key-scoped views have tiny n** but render the same precise-looking
  number.

---

## 4. Remediation: Option A - retention-anchored, learned weights

Construct: **probability the user keeps relying on this model**. Weights are
learned from observable retention, validated out-of-sample, and refit as
data grows. The goalpost argument disappears: the scale is a probability.

### Phase 1 - session-model fact table

New table `session_model_facts` (ReplacingMergeTree, PARTITION BY
toYYYYMM(first_ts), ORDER BY (session_id, model)), built idempotently by
`res/scripts/build-session-facts.sh` from request_log + usage_log +
request_signals:

- grain: session × model (session_id != '', purpose NOT IN
  ('moderation','benchmark')).
- counts: turns, followup_turns, rej_turns, guard friction, streams,
  cancels, aborts.
- **transitions**: `leadInFrame(model)` / `lagInFrame(model)` over
  (PARTITION BY session_id ORDER BY timestamp) in a plain subquery (the
  CH window-in-join trap applies only to CTEs under joins): switch_away =
  requests whose successor used a different model; arrivals likewise.
  Attribution is per-transition, fixing the interleaving penalty.
- **censoring**: session_last_ts; `censored = now() - session_last_ts < 24h`
  (session may still be active). Risk set for the switch hazard = requests
  with an observed successor; censored sessions contribute their observed
  transitions only.
- provenance: migrated_turns (request_id LIKE 'ocm_%'), first_ts, last_ts.

### Phase 2 - empirical-Bayes shrinkage + intervals

Per factor (rejection, switch hazard, cancel, abort): beta-binomial with a
fleet prior fitted by method of moments across models (weighted by n).
Posterior mean `(k + α) / (n + α + β)`; 95% interval via normal approximation
on the posterior variance `p(1-p)/(n+κ+1)` (documented approximation; exact
beta quantiles need scipy - used offline in validation, not in Grafana SQL).
Replaces gates, neutrals, goalposts, and the floor. Small n shrinks to the
fleet mean with a wide interval instead of a fake score.

### Phase 3 - switch hazard (replaces last-model snapshot)

Discrete-time cause-specific hazard: `switch_away / transitions_observed`
per model, EB-shrunk. Right-censored sessions contribute observed
transitions; no window-edge snapshot bias; interleaving attributed to the
transition, not every participant.

### Phase 4 - retention label + learned composite

- **Label** (session × model grain): `returned` = the same key uses the same
  model in a LATER session within 7 days after this session's last request.
  Observable in request_log; no human annotation needed.
- **Features**: EB-shrunk rejection rate, switch hazard, cancel rate, abort
  rate, friction per 100, log(turns).
- **Fit**: regularized logistic regression, offline committed script
  `res/scripts/fit-score-model.py` (`make gw-fit-score-model`), time-split
  holdout (train on older sessions, validate on newer). Reports AUC +
  calibration + coefficients. Weights written to CH table
  `scoring_model_weights` (single row, versioned).
- **Score SQL** reads the weights table: `score = 100 * sigmoid(β·x)`.
  Predicted retention probability - interpretable, validated, no magic
  constants.
- **Display**: new panel p50 (score v2) alongside old p40/p47 during
  transition; per-factor posteriors + intervals + evidence flags; tiers by
  interval overlap, not precise ranks.

### Validation & governance

- Holdout AUC + calibration reported on every fit; refit weekly (timer) or
  on demand.
- Sensitivity analysis over normalization/aggregation choices (Handbook
  §1.7) recorded with each fit.
- Old score kept until v2 is validated; then operator decides retirement.

---

## 5. References

- OECD/JRC, *Handbook on Constructing Composite Indicators* (2008), §1.5
  normalisation, §1.6 weighting/aggregation (weights are trade-offs;
  collinearity double-counts; geometric = partial compensability), §1.7
  uncertainty & sensitivity analysis.
  https://www.oecd.org/content/dam/oecd/en/publications/reports/2008/08/handbook-on-constructing-composite-indicators-methodology-and-user-guide_g1gh9301/9789264043466-en.pdf
- Efron-Morris hierarchical beta-binomial shrinkage (baseball); empirical
  Bayes rate ranking with credible intervals (ebbr, cienciadedatos.net
  statistical-ranking tutorial).
- Xu et al., *SOTA or Luck? The Winner's Curse in LLM Leaderboards*,
  arXiv:2611.22227 (2026): m-out-of-N bootstrap rank correction, tiers.
- Wilson (1927) interval; Kaplan-Meier / cause-specific hazards for
  censored session data.

---

## 6. Execution log

- 2026-11-29: audit written; operator approved Option A + full-text capture.
- 2026-11-29: Phase 1 landed. Migration 000020 `session_model_facts`
  (ReplacingMergeTree(build_version), shadow + atomic EXCHANGE via
  `make gw-build-session-facts`). Build: 1,575 rows, 1,243 sessions,
  28 models, censored 1.21%, returned 87.17%. Windows via
  leadInFrame/lagInFrame; joins guarded on non-empty request_id;
  24 h right-censoring; 7-day same-key/same-model return label.
- 2026-11-29: Phases 2+3 landed in the p50 query
  (`conf/sql/grafana/queries/gateway-model-experience-p50-A.sql`):
  empirical-Bayes shrinkage `(k+κμ)/(n+κ)` (μ volume-weighted fleet mean,
  κ mean positive denominator), 95% normal-approx intervals, evidence
  flags instead of neutral factors; switch term is the cause-specific
  per-transition hazard `switch_away/transitions` (censoring-aware), not
  the last-model snapshot. No goalposts, no floor, no clamp.
- 2026-11-29: Phase 4 landed. Migration 000021 `scoring_model_weights`;
  `res/scripts/fit-score-model.py` (+ `.sh` uv wrapper, `make
  gw-fit-score-model`): L2 logistic on session-level EB features, label =
  7-day return, censored + incomplete-label rows excluded, time-split
  holdout (train ≤ now−37 d, val now−37 d … now−7 d). First fit: 1,509
  labelled rows, 1,324 train / 185 val, **holdout AUC 0.626, Brier 0.239**;
  weights version 1795962414 written. `w_rej` positive (+1.09): argued-with
  users return; unobserved abandonment is the churn signal. `w_logturns`
  negative (−1.00): long one-off task sessions return less. Modest AUC is
  expected - the lexicon proxy is weak (§2); refit after label/feature
  improvements. Fit refuses to write when AUC ≤ 0.5.
- 2026-11-29: p50 panel added to gateway-model-experience (7 panels),
  rendered + deployed (`make gw-restart-grafana`, health ok). Live 90-day
  check: 19 models, scores 86.1-92.8 predicted return %, small samples
  shrink to fleet prior with wide CIs (claude-sonnet-5-5: 2 sessions,
  observed 0% vs predicted 92.8% - honest uncertainty, flagged). SPEC §6.4
  + changelog; test_dashboard_experience p50 block, test_migrations
  000020/000021 + init parity, provisioning panel counts 6→7. v1 p40/p47
  kept in parallel during transition.
- 2026-11-29: plan completion. (a) Phase 2 prior upgraded to true
  method of moments across model aggregates (was mean-n heuristic);
  prior stored WITH the weights (migration 000022) so fit and score SQL
  are guaranteed consistent. (b) p50 gains score 95% CI
  (weighted-Bernoulli variance, clamped [0,1]) and interval-overlap tiers
  (`1 + #{lo_j > hi_i}`); live 90-day: all 19 models tier 1 - no
  statistically significant separation at current sample sizes, which is
  the honest answer. (c) Fit reports calibration deciles + sensitivity
  (L2 0.1/1/10, raw unshrunk rates) in the weights notes. MoM refit:
  **AUC 0.655 / Brier 0.234** (was 0.626); shrinkage beats raw rates
  (0.627); L2=10 marginally better (0.663); top-decile overprediction
  recorded (train/val base-rate shift). (d) Governance: `make
  gw-refit-score` (facts rebuild + fit) and `gateway-score-refit.timer`
  (weekly Sun 03:00, Persistent, Nice=19/idle I/O/ws-fast tmp) rendered,
  installed, enabled - next run 2026-12-06. Tests: p50 CI/tier/stored-prior
  assertions, migration 000022 + init parity, systemd refit unit block.
- 2026-11-29: ranking-integrity fix (operator review: "the most dogshit
  models are on top"). Verified causes: (a) point-estimate sort let
  unmeasured models ride the fleet prior to the top; (b) no evidence gate
  in v2; (c) minicpm5-1b's 90 sessions / 98.9% return were opencode
  title-generator calls through test key 1 (body marker verified), and
  the model was absent from provider yamls so is_local=0. Fixes landed:
  p50 ranks by CI lower bound (ranked-first), gate sessions>=5 AND fu>0,
  unranked flagged at bottom; purpose `utility` added (backfill 546 rl +
  473 ul tagged, signals dropped, remaining=0), excluded in all
  experience/performance panels + crunch fetch + fact build; refit
  wrapper converges utility/benchmark tags before rebuild; MiniCPM5-1B
  registered local (2 local models). Post-cleanup facts: 1,368 rows /
  1,219 sessions / 26 models. Refit: AUC 0.715 / Brier 0.251 (1,196/125).
  Sensitivity: no-logturns 0.536 (kept logturns); raw rates 0.771
  (rejected: reintroduces fake-neutral for zero-evidence rows; recorded).
  Live ranked order: deepseek-v4.1-flash (lo 70.1, observed 90.5%),
  big-pickle, opus, fable-5-2, glm-5.3, kimi-k3, grok-4.7, qwen4-max;
  1-4-session models unranked below. Tests: purpose regexes (3 values),
  p50 ranking/gate assertions, utility backfill + fetch + refit block.
- 2026-11-29: construct correction (operator review: "top-10 predicted
  return = least-used models; this tells me nothing about quality").
  Verified: the learned composite's holdout signal was session length
  (drop logturns → AUC 0.536); low-data models rode the ~88% intercept;
  repeat-use is habit/preference, not quality. Also corrected an earlier
  FALSE claim in this log's discussion: the gateway does NOT assign
  models by cost/routing - clients choose freely; only auxiliary
  (title/moderation/benchmark) traffic was config-assigned. Fix in place,
  no new system: p50 headline = equal-weight mean of the four EB-shrunk
  quality rates already in the panel (rejection, switch hazard, cancels,
  aborts), lower = better; MoM prior now computed in-SQL from the fact
  table; risk CI (sqrt of summed posterior variances / 4); conservative
  ranking by CI upper bound; gate/tiers/unranked unchanged; observed
  return demoted to "habit, context". Retention fit + weights retired to
  audit trail (files/table kept; serving path reads neither); weekly
  timer = purpose tags + facts rebuild only. Live 90-day ranked:
  fable-5-2 0.78 (0.55..1.01), opus 0.94 (0.8..1.07), qwen4-max 2.98,
  grok 5.36, deepseek-v4.1-flash 5.79 (5.64..5.94), glm 9.73, kimi-k3
  10.18, big-pickle 15.86; tiers 1/1/3/4/4/6/6/8 - real separation.
  §6.4 rewritten; p50 test block replaced; panel description updated.
- 2026-11-29: operator order - replace the v1 top with the quality risk.
  p47 cards + p40 bargauge now carry the same EB quality-risk mean as p50
  (cards: risk % headline, CI + sessions subline, hover = four rates ± CI
  + friction/repeat-use context; display bands 2/8; bargauge thresholds
  2/8, zero-based). Ranked-only; unranked small samples stay in p50.
  Intro card + descriptions rewritten in plain language (methodology
  slogans removed from user-facing text). Live cards: fable-5-2 0.78 good,
  opus 0.94 good, qwen4-max 2.98 mixed, deepseek-v4.1-flash 5.79 mixed,
  grok 5.36 mixed, glm 9.73 poor, kimi-k3 10.18 poor, big-pickle 15.86
  poor. v1 §6.1-6.2 retained as historical record only. Tests: p40/p47
  blocks replaced; gate/purpose exemptions extended; make test 8/8.
- 2026-11-29: meme tier list p51 (operator order, reference image). S..F
  grid with the exact meme grade colors; tiers = quality-risk CI-overlap
  tiers (1→S … 7+→F). Live: S = opus + fable-5-2, B = qwen4-max,
  C = deepseek-v4.1-flash + grok-4.7, E = kimi-k3 + glm-5.3,
  F = big-pickle; A/D empty. Provider icons vendored from lobe-icons
  (MIT) inline in the SQL (no runtime fetch); unknown providers uniconed.
  SQL kept under the root-locked sqlfluff 20 KB skip limit. Counts/tests
  updated; make test 8/8.
- 2026-11-29: p51 render fix (operator: icons missing, grades uncolored).
  Two causes: Grafana `textUtil.sanitize` (DOMPurify, plugin module.js)
  strips inline SVG from Business Text content HTML; and grade CSS classes
  were lowercase while the template emits uppercase letters. Fix: icons
  moved to base64 SVG data-URIs in panel styles (styles bypass content
  sanitization), grade classes uppercased, SQL slimmed to 5 KB. Verified
  rendered styles carry 8 icon data-URIs; live chips carry provider
  classes. make test 8/8.
- 2026-11-29: p51 icons still blank after the styles move: minification had
  stripped `xmlns`, which standalone SVG images (data-URIs) require
  (inline HTML SVG does not). Restored xmlns in all 8 vendored icons,
  re-encoded, redeployed; regression assertion decodes the first data-URI
  and checks xmlns. make test 8/8.
- 2026-11-29: p51 polish (operator order): 40px icons stacked above the
  chip text; provider brand colors added via
  `conf/grafana/provider-colors.json` (claude #FFDBAC, openai #10A37F,
  gemini #4285F4, deepseek #4D6BFE, qwen #615CED, moonshot #110B11,
  grok #000000, zhipu #0066FF, openrouter #6467F2); each vendored SVG's
  fill is replaced with its map color before base64 encoding. Test
  decodes the deepseek icon and asserts it matches the map. make test 8/8.
- 2026-11-29: tier list to top (operator order). p51 now leads the
  dashboard and replaces the p47 cards (panel, SQL file and test block
  deleted); methodology intro stays above the lanes; chips uniform
  168x112 with 40px colored icon above human-readable names (explicit
  id->name map); hover popover transplanted from the cards (four rates
  +/- CI, friction, repeat-use, sessions/turns; light+dark themes).
  Layout: 51 -> 40/37 -> 42 -> 34/43 -> 50. Counts 8->7 / 34->33 / 25->24.
  make test 8/8.
- 2026-11-29: p51 popover clipping fixed (width: max-content, min 258 /
  max 380) and full theme reactivity added: dark default via Grafana CSS
  vars (lanes/chips/pop/borders), light overrides via body.theme-light &;
  grade pastels + black letters stay identical in both themes (meme
  identity); black-brand icons (moonshot, grok) get light fills in dark
  theme and brand fills in light theme. make test 8/8.
- 2026-11-30: rejection scan widened per operator order. (1) fetch-window
  scores ALL trailing user messages (since last assistant turn), not just
  the last; reverse + arraySlice + element-passing arrayMap, messages
  materialized once. The first indexed form (arrayMap over arrayEnumerate
  with msgs[i]) re-parsed JSONExtractArrayRaw per element -> 119 GiB vs the
  8 GiB query limit; reverse/slice form completes. (2) moderator ⚠️
  unfinished-work + answer-continuation verdicts counted as rejections
  (operator-required + ✅/❔/⏹️ status excluded); moderator text kept out of
  the sentiment blob. New 10th input field mod_rejections; cruncher
  split9->split10 folds it into signal_count. Output col 12 unchanged ->
  orchestrator/insert-signals/facts.rej_turns/p40/p50/p51 untouched, no
  migration, dict_version stable. (3) recalc strategy: in-place full-range
  re-crunch (no DROP, no dashboard gap) + atomic facts rebuild; idempotent
  (aligned hourly DELETE+INSERT, flock), idle CPU/IO, TMPDIR off encrypted
  root; derived tables recomputable so an interrupted run converges.
  `make gw-recrunch-signals` added. Live: 1,729 windows / 283,422 rows
  recomputed; request_signals 268,617 rows; facts stable 1,368/1,219/26,
  censored 1.17%, returned 88.38%; fleet rej_turns/fu = 29.97%. lua 78 pass,
  SQL config assertions added; make test 8/8.
- 2026-11-30: provider content-filter refusal signal added as a 5th
  equal-weight quality factor (operator order). A refusal anywhere fails the
  whole conversation: facts.refused = 1 if any request in the session-model
  carried usage_log.provider_refused; rate = refused_sessions / all_sessions.
  Detection: live sse-usage (Anthropic stop_reason refusal, OpenAI
  finish_reason content_filter / message.refusal, content-filter error events)
  via sse_usage_lib.event_is_refusal; historical from opencode sqlite
  error.name=ContentFilterError. Migrations 000023 (usage_log.provider_refused)
  + 000024 (facts.refused), additive metadata-only. Backfill: the 8 historical
  refusals are LIVE gateway rows (opencode msg_id != gateway request_id), so
  backfill-provider-refused.sh maps opencode (session,time,model) to the
  nearest request_log request -> 8 usage rows flagged -> 4 refused sessions
  (claude-opus-5-5 1, claude-fable-5-2 3). Migration awk+jq carry the signal
  for future imports. p40/p50/p51 risk = mean of 5 EB rates, CI sqrt(sum var)/5;
  p50 gains "Provider refusal rate (95% CI)", p51 popover row. Kept separate
  from transport aborts. Fix: facts INSERT now uses an explicit column list
  (the migration appends refused after build_version; positional insert had
  mis-mapped it). lua sse 137 pass; make test 8/8.
- 2026-12-01: tier-list final touches. (1) Each chip shows avg price per 1M
  tokens top-left, color-coded on a green->dark-red gradient anchored
  $1 green / $15 orange / $30 red / $50+ dark red (piecewise-linear RGB in
  SQL). Price = mean of effective input & output list rates
  (cost_input_uncached/uncached_tok + cost_output/output_tok)/2*1e6 from
  usage_log (same derivation as cost p8); realized blended-with-cache was
  rejected (all <$1, gradient unused). (2) Big Pickle icon derived from
  ~/Pictures/BIG_DAX2.jpeg: background + black corners removed, trimmed,
  resized 96px, stored conf/grafana/provider-icons/bigpickle{,-white}.svg
  (UTF-8 SVG wrapping the raster so commit hooks can text-scan it), embedded
  as base64 raster in panel styles (.tl-i-bigpickle). (3) Chips within each
  tier ordered by quality risk then price (arraySort over
  tuple(risk,price,chip)), best/cheapest first. Descriptive texts updated
  to five factors. make test 8/8.
- 2026-12-01: tier-list refinements. (1) Hover popover gains a detailed token
  pricing row ($/1M input / output / cache-read, effective rates from
  usage_log cost components). (2) Price badge moved to top-RIGHT. (3)
  "Normalise for price" checkbox above the lanes: pure-CSS viewer-only toggle
  (input:checked ~ sibling lanes) swapping to a second, price-normalised
  bucketing computed in SQL (nrisk = risk * price/fleet_mean_price, tiers by
  the same CI-overlap on scaled intervals; cheap models rise, e.g. big-pickle
  S, deepseek-flash A; expensive fall). Table/score unchanged. (4) Big Pickle
  icon re-trimmed to non-transparent bbox then padded to a square (max side),
  96px; white inverted variant for dark mode (base), black for light theme.
  make test 8/8.
- 2026-12-01: ranking gate corrected to valid turns. Operator: do not rank on
  session count; rank everything with >=100 valid turns. Old gate
  (sessions>=5 AND followups>0) hid 3K+-turn single-session models and ranked
  a 51-turn model. New gate `turns_n >= 100` in p40/p50/p51; p50 evidence
  `unranked: <100 turns`; intro/descriptions/spec §6.4 + changelog updated.
  Live: deepseek-v4.1-flash-1017 (3779 turns), deepseek-v4-flash (361),
  kimi-k3.1-pro (173) ranked; big-pickle (51) unranked. make test 8/8.
- 2026-12-01: tier inversion fixed + UI/price repairs. Operator flagged
  DeepSeek V4 Flash (6.35%) in B while V4.1 Flash (5.84%) in D. Root cause:
  raw overlap tier rewards wide low-sample CIs. Fix: running max of raw tier
  in risk order (p50/p51 t and t2) -> monotonic; both flashes now D. Also:
  Grafana strips <input> so the Normalise checkbox was a bare label -> replaced
  with anchor :target toggle (checkbox look via ::before). Chip gains centered
  thin provider line. deepseek-v4.1-flash-1017 unpriced ($0) -> alibaba-token-plan
  passthrough pricing.overrides bills both flash snapshots at models.dev list
  0.15/0.6/0.003; recalc-costs.sh gains --model (Makefile MODEL=); 66,145 rows
  revalued, backup verified, audit written, re-run converges to 0; both badges
  now $0.38. make test 8/8.
- 2026-12-01: hover card rhythm. Token pricing row moved to the TOP of the
  popover table (was mid-table), separated from the rate rows by a bold 2px
  bottom border (.tl-pop-price). make test 8/8.
- 2026-12-01: Anthropic cost forward-fill. Confirmed Anthropic native sends
  token counts only (no price, no cost; reported_cost=0); thinking inclusive in
  output_tokens billed at output rate; dedicated cache read/write fields billed
  at own rates. Found 7,102 anthropic rows cost_source=unknown ($0) from a
  lagging pricing snapshot. Backfilled via gw-recalc-costs SOURCE=unknown
  MODEL=opus/fable/haiku (7,105 rows) + provenance pass; recalc now rewrites
  pricing_source (alter-cost + recalc.lua + candidates column) and gains
  --model (Makefile MODEL=). All 41,308 anthropic rows now models_dev/models_dev,
  $5,101.11. Forward-fill guard: hourly gateway-provider-sync.timer +
  sync-providers.sh (sync + unpriced-traffic check, make gw-sync-providers /
  gw-verify-pricing); verify reports 0. SPEC-COST-CALC §6.1/§6.2 + tests updated.
- 2026-12-01: Normalise-for-price persistence. The in-panel CSS :target hash
  toggle reset on Grafana refresh (fragment not preserved). Replaced with a
  Grafana dashboard variable `nprice` (custom, constant label "Normalise for
  price", off/on, allValue 0) stored in the URL query (var-nprice) so it survives
  auto-refresh; p51 SQL switches cells raw vs price-normalised on the variable.
  Pure Grafana, no WORKSPACE-CI react-shell change. make test 8/8.
- 2026-12-01: datasource 400 fixed + testing gap closed. Operator hit a 400 on
  p51: gf_str('nprice') already emits a single-quoted Grafana format, and I had
  wrapped it in extra quotes (''0'' = '1') -> CH syntax error. Removed the wrap.
  Testing gap: I had only exercised sql_render + direct CH, not the
  Grafana-interpolated rawSql. Added a datasource-path regression to
  test_dashboard_experience.sh that substitutes vars/$__timeFilter into the
  rendered p40/p50/p51 rawSql and executes it against ClickHouse (passes for
  nprice off and on). make test 8/8.
- 2026-12-01: intro completeness + collapse. "How to read this dashboard" now
  covers every hover-table row (quality risk, pushback, switched away, cancels,
  aborts, refusals, token pricing, friction, repeat use, sessions/turns) with
  concise one-liners, and collapses to just the title; clicking the title
  animates the body open/closed. First attempt used a CSS :target anchor toggle
  which Grafana's sanitizer stripped (blank gap); replaced with native
  <details>/<summary> (sanitize-safe) + open animation. make test 8/8.
- 2026-12-01: user-action renames + intro persistence. Hover rows and intro
  bullets renamed: User & Moderator Pushback, User Switched, User Cancels.
  Intro open state now survives refresh: panel afterRender JS (Business Text
  "After Content Ready", sanitize-safe option code) reads/writes var-intro in
  the URL via locationService and restores <details open> on render; title
  click still toggles natively. make test 8/8.
- 2026-12-01: afterRender ReferenceError fixed. Business Text 6.3.1 compiles
  afterRender as new Function("context", code) - only `context` is in scope, so
  bare `element` threw. Switched to context.element / context.grafana.*.
  Regression assertion added (context-scoped, no bare element). make test 8/8.
- 2026-12-01: hover tooltip spacing/alignment cleaned (tabular numerals, edge
  anchoring, foot hairline); price badge now reads "avg. $x.yy / 1M" with a
  clear margin below the price line (chip top padding 20px, height 134px).
  make test 8/8.
- 2026-12-01: price integrity fix. Kimi K3.1 Pro badge read $0.562 (should be
  $6 mean / $10 out) and Qwen3.8 Max read $0 (should be $4 / $6): the effective
  rate blended zero-cost cost_source=unknown rows (Kimi 154/205 rows = 79.7% of
  output tokens; Qwen 4/5). Repaired: (1) qwen3.8-max added to alibaba-token-plan
  passthrough pricing.overrides (2/6/0.25/2.5, models.dev alibaba list); synced
  catalog; gw-recalc-costs SOURCE=unknown revalued Kimi (154 rows) + Qwen (4),
  backups verified, audited, converge to 0 unknown. (2) p51 prc now excludes
  cost_source=unknown so a future new model can never dilute the badge; badge
  and hover token-pricing render empty/'n/a' when a model has no priced data
  (never a wrong $0); price-normalised tier falls back to the fleet mean price.
  (3) verify-pricing guard broadened from anthropic/alibaba-only to all providers
  (free/local big-pickle/beam-free/minicpm* and non-experience purpose excluded),
  closing the forward-fill gap that let Kimi's opencode-provider unknown rows
  slip past the hourly check. Live: Kimi $6/$10, Qwen $4/$6, guard 0. Tests +
  make test 8/8.
- 2026-12-01: Model Distribution treemap (p8) readability. Tiles now use the same
  readable human names as the tier list (new `human` + `prov` columns in p8 SQL,
  appended after avg_cost so positional consumers stay valid; textField stays
  `model`). A pure-white provider logo (never brand colors) renders above the
  percent, scaled to the tile; logos committed under the plugin's img/providers/
  and embedded as base64 by build.sh (GwTreemapIcons). Names wrap to <=2 lines
  with ellipsis instead of hiding when wide; lineFit hides logo->percent->name
  in order on small rects (value always shows). Plugin bumped 1.0.6->1.1.0.
  Tests: lineFit logo/2-line cases, p8 human/prov + treemap assertions, T4 column
  count 8->10, Q8 read widened. Live: rendered p8 returns DeepSeek V4.1 Flash /
  Claude Opus 5.5 / Kimi K3.1 Pro + prov; Grafana serves the new module.js (200).
- 2026-12-03: tier-list card clipping + rate coloring + friction scale. Single-chip
  rows matched both popover edge anchors; the last-child rule won and pushed the
  card left of the panel overflow:hidden box (Kimi K3.1 Pro cut in half), and
  bottom rows overflowed the scroll viewport. Edge rules removed; afterRender
  clamps the popover into the intersection of all clipping ancestors and keeps it
  adjacent to its chip (6px below, or 6px above when the bottom is tight; never
  covering the chip). Playwright: 10/10 chips unclipped and adjacent. The five
  problem-rate rows are
  now tinted/colored apart from context rows (tl-pop-rate, both themes). Friction
  /100 was per turn while labelled per 100 requests; p50/p51 now x100 (live Opus
  7.51, GLM 486.94). Intro + panel description rewritten to define all five rates
  with numerator/denominator, gate, shrinkage, tier rule, context and scope.
- 2026-12-04: wide-CI top-tier regression. After the nightly facts rebuild Kimi
  K3.1 Pro (mean 4.45%, CI 1.43..7.46) landed in S beside Opus 1.12%: the overlap
  rule counts only models whose whole CI is below its lower bound, and a wide CI
  overlaps everything, so nothing counted as "better". Not a lower-bound-vs-mean
  coding bug, a rule gap. Predicate now `b.hi < a.lo OR a.risk > b.hi` in p50 and
  p51 (raw + price-normalised): a model also loses to any better model whose whole
  CI sits below its mean. Live: S = Opus + Fable, Kimi/Qwen B, GLM C. Tests: config
  predicate assertion + live pairwise invariant over the p50 rows; intro and panel
  description restate the rule.
  make test 8/8.
- 2026-12-19: Big Pickle icon trimmed. The embedded raster held a 36x49 mark in
  a 96x96 canvas plus faint edge alpha noise, leaving wide empty padding in the
  tier-list chip and treemap tile. Cropped black/white provider SVGs and the
  treemap copy to 38x51 (1px antialias margin), replaced the panel-style PNG
  data URIs, re-rendered the dashboard, and rebuilt the treemap module.
- 2026-12-19: p51 tier-list query rewrite (same output, fewer repeated scans).
  Root cause was nested CTE expansion: pairp/npair/ntt/t2 and graded repeated
  the session stats, EB math, ranking, and usage_log price scans (EXPLAIN
  ~2.97s; about 8x the 197k-row usage_log window). Replaced raw and
  price-normalised self-joins with one rankbase/rankarr array pass
  (arrayMap/arraySum preserving posterior dominance and window tiers),
  moved the fleet mean price into a prc window (no pm cross join), and
  replaced large model/provider multiIf maps with transform(). Live
  system.query_log on key 5faaa9c617d17e51, 90d: duration 3044-3095ms ->
  755-880ms warm; read_rows 1.58M -> 522k; read_bytes 68.1MiB -> 25.2MB;
  memory 541MB -> 164MB. Output checked against pre-change p51 for nprice
  0/1 and include_local yes/no: tiers, risk values, ordering and popover
  match (only a pre-existing half-cent float rounding flip on one price
  badge). Tests: sqlfluff p51, test_dashboard_experience 124/124,
  test_clickhouse_sql 114/114, ops_health 51/51, sql_render, no_inline_sql,
  Grafana panel + tier-list hover 9/9.
- 2026-12-19: p51 400 on all-key/6-month view. The rewrite moved fleet mean
  price into the prc window; for ranked models without a priced usage_log row
  (deepseek-v4-flash-free, minicpm5-1b-q8_0.gguf) LEFT JOIN left prc.mprice
  at 0, nulling nrisk/nse and failing the non-nullable array CAST (CH 349).
  Restored the prior risk-based value with ifNull(..., qc.risk/se) in
  rankbase and graded, so unpriced models behave as before (ratio 1 to fleet
  mean). Verified byte-identical old/new output on unknown 6mo nprice 0/1
  (~3.3s -> ~0.9s), all-key 6mo executes (~1.3s), added an unpriced-model
  regression to test_dashboard_experience.