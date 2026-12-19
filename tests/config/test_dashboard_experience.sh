#!/bin/bash
set -euo pipefail

# Structure tests for Dashboard: Gateway Model Experience
# (conf/grafana/dashboards/gateway-model-experience.json)
# Panels: score leaderboard + scorecard + score cards, rejection rate/
# baseline/net, top rejection strings, session depth, friction rate,
# top guard rules.
# REQ-USEFULNESS-TELEMETRY FR-6/FR-8/FR-9/FR-10.

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
source "$SCRIPT_DIR/dashboard_assert.sh" || exit 1

F="$EXPERIENCE_FILE"
LABEL="experience"

echo "=== Dashboard Structure Tests: Gateway Model Experience ==="
echo ""

[ -f "$F" ] || { echo "[FAIL] $LABEL missing: $F"; fail=$((fail+1)); summary "test_dashboard_experience.sh"; }

assert_json_valid "$LABEL: dashboard JSON is valid" "$F"

# Identity
assert_eq "$LABEL: title is Gateway Model Experience" "Gateway Model Experience" "$(jq -r '.title' "$F")"
assert_eq "$LABEL: uid is gateway-model-experience" "gateway-model-experience" "$(jq -r '.uid' "$F")"

# Panel inventory: 7 CH panels (p35/p33/p38 removed 2026-09-17:
# heavy per-bucket query, dubious reader value; p47 score cards added
# 2026-09-19: score cards with hover detail; p50 retention-anchored
# score v2 added 2026-11-29: AUDIT-SCORING Option A)
assert_eq "$LABEL: panel count is 7" "7" "$(jq '.panels|length' "$F")"
assert_eq "$LABEL: panel ids" "34 37 40 42 43 50 51" "$(jq -r '[.panels[].id] | sort | map(tostring) | join(" ")' "$F")"
assert_eq "$LABEL: ClickHouse panels" "7" "$(jq '[.panels[]|select(.datasource.uid=="clickhouse")]|length' "$F")"
assert_eq "$LABEL: Prometheus panels" "0" "$(jq '[.panels[]|select(.datasource.uid=="prometheus")]|length' "$F")"

# Generic structural checks (title/type/datasource/gridPos/target, refId,
# rawSql, brand palette, 90d/5s, no meta keys, formats, single-target tiles)
check_dashboard_basics "$F" "$LABEL"

# Template variables: model + api_key shared, plus dashboard-local
# include_local (rejection_mode and its p32 consumer removed 2026-09-17:
# the metric was vader/frustration/profanity lexicon coverage mislabeled
# as user rejections; explicit rejections remain in the p47 cards + p42)

# Local-model toggle (2026-09-17): include_local custom variable, default
# exclude, backed by llm_gateway.model_registry (synced from provider yamls)
IL_TYPE=$(jq -r '[.templating.list[]|select(.name=="include_local")]|if length==0 then "missing" else (.[0].type) end' "$F")
assert_eq "$LABEL: include_local variable exists" "custom" "$IL_TYPE"
IL_CURRENT=$(jq -r '.templating.list[]|select(.name=="include_local")|.current.value' "$F")
assert_eq "$LABEL: include_local default is exclude" "no" "$IL_CURRENT"
IL_VALUES=$(jq -r '[.templating.list[]|select(.name=="include_local")|.options[].value] | sort | join(",")' "$F")
assert_eq "$LABEL: include_local offers yes/no" "no,yes" "$IL_VALUES"
IL_ALL=$(jq -r '.templating.list[]|select(.name=="include_local")|.allValue // "missing"' "$F")
assert_eq "$LABEL: include_local has allValue (S6f quoted context)" "yes" "$IL_ALL"

# Every per-model rawSql gates on >= 100 responses and never scans req_body.
# p40/p47/p50 exempt: they read the pre-aggregated session_model_facts table
# and their relevance handling is EB shrinkage + the session evidence gate,
# not a volume gate.
ALL_SQL=$(jq -r '[.panels[].targets[].rawSql] | join("\n")' "$F")
GATED_PANELS=$(jq '[.panels[] | select(.id != 50 and .id != 40 and .id != 51) | select((([.targets[].rawSql | test("count\\(\\) >= 100")]) | all) and ((.targets | length) > 0))] | length' "$F")
assert_eq "$LABEL: every panel query carries the >=100 relevance gate" "4" "$GATED_PANELS"
if grep -q 'req_body' <<< "$ALL_SQL"; then
    echo "[FAIL] $LABEL: rawSql references req_body (forbidden at refresh time)"; fail=$((fail+1))
else
    echo "[PASS] $LABEL: no rawSql references req_body"; pass=$((pass+1))
fi

# Moderation/classification and benchmark traffic are purpose-tagged and
# must never enter experience metrics (deterministic tags, no heuristics).
# p40/p47/p50 exempt at query time: their source table is built
# purpose-filtered (asserted below against the build SQL).
PURPOSE_PANELS=$(jq '[.panels[] | select(.id != 50 and .id != 40 and .id != 51) | select((([.targets[].rawSql | test("purpose NOT IN \\(.moderation., .benchmark., .utility.\\)")]) | all) and ((.targets | length) > 0))] | length' "$F")
assert_eq "$LABEL: every panel excludes moderation/benchmark/utility-purpose traffic" "4" "$PURPOSE_PANELS"
FACTS_BUILD=$(cat "$REPO_ROOT/conf/sql/ops/build-session-facts/insert-facts.sql")
grep -qF "purpose NOT IN ('moderation', 'benchmark', 'utility')" <<< "$FACTS_BUILD" && { echo "[PASS] $LABEL: session_model_facts build excludes moderation/benchmark/utility purpose"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: facts build missing purpose filter"; fail=$((fail+1)); }

# rejection_mode removed with p32: no variable, no consumer panel
RM_GONE=$(jq '[.templating.list[]|select(.name=="rejection_mode")]|length' "$F")
assert_eq "$LABEL: rejection_mode variable removed" "0" "$RM_GONE"
P32_GONE=$(jq '[.panels[]|select(.id==32)]|length' "$F")
assert_eq "$LABEL: p32 panel removed" "0" "$P32_GONE"

# Top rejection strings (FR-10.3): one merged table, censored, readable headers
P34_SQL=$(jq -r '[.panels[]|select(.id==34)][0].targets[0].rawSql' "$F")
grep -q 'arrayJoin(profane_terms)' <<< "$P34_SQL" && { echo "[PASS] $LABEL: p34 ranks profane_terms via arrayJoin"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p34 missing arrayJoin(profane_terms)"; fail=$((fail+1)); }
grep -qF 'substring(term, 1, 1)' <<< "$P34_SQL" && grep -qF "'***'" <<< "$P34_SQL" && { echo "[PASS] $LABEL: p34 censors profanity (first/last char + ***)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p34 missing censoring"; fail=$((fail+1)); }
grep -qF 'UNION ALL' <<< "$P34_SQL" && grep -qF "'Frustration phrase'" <<< "$P34_SQL" && { echo "[PASS] $LABEL: p34 merges profanity + frustration with Category column"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p34 missing merged UNION ALL table"; fail=$((fail+1)); }
assert_eq "$LABEL: p34 is a single target (no A/B tabs)" "1" "$(jq '[.panels[]|select(.id==34)][0].targets|length' "$F")"
assert_eq "$LABEL: p34 title is censored rejection strings" "Top User Rejection Strings (censored)" "$(jq -r '[.panels[]|select(.id==34)][0].title' "$F")"

# Readable display names (FR-10.5): carried by the p51 chip human-name map
# (p41 scorecard table removed 2026-09-19 -- superseded by the score cards)

# Quality Risk bargauge (p40, replaced the v1 goalpost score 2026-11-29):
# mean of the five EB-shrunk quality rates from session_model_facts.
P40_SQL=$(jq -r '[.panels[]|select(.id==40)][0].targets[0].rawSql' "$F")
grep -qF 'session_model_facts' <<< "$P40_SQL" && grep -qF '(urej_p + srej_p + sw_p + ca_p + ab_p + rf_p) / 6' <<< "$P40_SQL" && { echo "[PASS] $LABEL: p40 scores the EB quality-risk mean from the fact table"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p40 missing quality-risk composite"; fail=$((fail+1)); }
grep -qF 'turns_n >= 100' <<< "$P40_SQL" && { echo "[PASS] $LABEL: p40 gates to models with >=100 valid turns"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p40 missing evidence gate"; fail=$((fail+1)); }
if printf '%s' "$P40_SQL" | grep -qE 'net_rej|/ 50|/ 100|clamp|0\.05'; then
    echo "[FAIL] $LABEL: p40 still carries v1 goalposts/floor"; fail=$((fail+1))
else
    echo "[PASS] $LABEL: p40 has no goalposts, floor or clamp"; pass=$((pass+1))
fi
grep -qF 'guard_blocks' <<< "$P40_SQL" && { echo "[FAIL] $LABEL: p40 must not merge friction into the score (separate construct)"; fail=$((fail+1)); } || { echo "[PASS] $LABEL: p40 excludes friction (reported separately)"; pass=$((pass+1)); }
grep -qF 'ttft_content_ms' <<< "$P40_SQL" && { echo "[FAIL] $LABEL: p40 must not merge speed into the score"; fail=$((fail+1)); } || { echo "[PASS] $LABEL: p40 excludes speed factors"; pass=$((pass+1)); }
P40_STEPS=$(jq -c '[.panels[]|select(.id==40)][0].fieldConfig.defaults.thresholds.steps' "$F")
grep -q '"value":2' <<< "$P40_STEPS" && grep -q '"value":8' <<< "$P40_STEPS" && { echo "[PASS] $LABEL: p40 display bands at 2/8 (lower is better)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p40 missing 2/8 display thresholds"; fail=$((fail+1)); }
P40_DESC=$(jq -r '[.panels[]|select(.id==40)][0].description' "$F")
printf '%s' "$P40_DESC" | grep -qi 'lower is better' && grep -qF 'provider aborts' <<< "$P40_DESC" && { echo "[PASS] $LABEL: p40 description states the construct in plain words"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p40 missing plain-language description"; fail=$((fail+1)); }

# Quality-risk cards retired 2026-11-29: the tier list (p51) replaced the
# p47 cards at the top; its hover popover carries the decomposition.

# Key scoping: the quality-risk queries honour the api_key template variable
# in their single fact-table scan, so selecting a key narrows every factor.
KEY_PRED="key_id IN (\${api_key:singlequote})"
assert_eq "$LABEL: p40 key-scopes the fact scan" "1" "$(printf '%s' "$P40_SQL" | grep -oF "$KEY_PRED" | wc -l)"

# The v1 last-model snapshot (argMax over sessions) is retired: switch-away
# is a per-transition hazard in the fact table, and one-shot / no-evidence
# models are handled by the session evidence gate (asserted above) plus the
# unranked section in p50.
if grep -qF 'argMax(model, timestamp)' <<< "$P40_SQL"; then
    echo "[FAIL] $LABEL: p40 still carries the v1 last-model snapshot"; fail=$((fail+1))
else
    echo "[PASS] $LABEL: p40 uses the per-transition hazard, not the snapshot"; pass=$((pass+1))
fi

# Friction panels (FR-8.5): three marker classes, sparse suppression, stacking
P42_SQL=$(jq -r '[.panels[]|select(.id==42)][0].targets[].rawSql' "$F")
grep -q 'sum(guard_blocks)' <<< "$P42_SQL" && grep -q 'sum(user_rejections)' <<< "$P42_SQL" && grep -q 'sum(rule_denials)' <<< "$P42_SQL" && { echo "[PASS] $LABEL: p42 charts all three friction classes"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p42 missing a friction class"; fail=$((fail+1)); }
grep -q 'HAVING count() >= 5' <<< "$P42_SQL" && { echo "[PASS] $LABEL: p42 suppresses sparse buckets (<5)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p42 missing sparse-bucket HAVING"; fail=$((fail+1)); }
grep -q 'toStartOfDay' <<< "$P42_SQL" && ! grep -q 'toStartOfHour' <<< "$P42_SQL" && { echo "[PASS] $LABEL: p42 uses daily volume-weighted buckets"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p42 still buckets hourly"; fail=$((fail+1)); }
P42_STACK=$(jq -r '[.panels[]|select(.id==42)][0].fieldConfig.defaults.custom.stacking' "$F")
assert_eq "$LABEL: p42 stacks the three classes" "normal" "$P42_STACK"
P42_DESC=$(jq -r '[.panels[]|select(.id==42)][0].description' "$F")
printf '%s' "$P42_DESC" | grep -qi 'lower bound' && { echo "[PASS] $LABEL: p42 documents the lower-bound caveat"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p42 missing lower-bound caveat"; fail=$((fail+1)); }
P42_NAMES=$(jq -r '[.panels[]|select(.id==42)][0].fieldConfig.overrides[].properties[]|select(.id=="displayName")|.value' "$F" | sort | tr '\n' ',')
assert_eq "$LABEL: p42 legend shows friendly class names (no A/B/C refIds)" "Guard blocks,Rule denials,User rejections," "$P42_NAMES"

# Top guard rules (FR-8.5): arrayJoin over stored rule ids
P43_SQL=$(jq -r '[.panels[]|select(.id==43)][0].targets[0].rawSql' "$F")
grep -q 'arrayJoin(guard_rules)' <<< "$P43_SQL" && { echo "[PASS] $LABEL: p43 ranks guard_rules via arrayJoin"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p43 missing arrayJoin(guard_rules)"; fail=$((fail+1)); }

# Grouping (FR-10.6): score cards first, then verdict -> session depth,
# then friction-rate on its own full-width row, then the detail tables
assert_eq "$LABEL: panels grouped top-to-bottom" "51 40 37 42 34 43 50" "$(jq -r '[.panels[].id] | map(tostring) | join(" ")' "$F")"
P42_GRID=$(jq -r '[.panels[]|select(.id==42)][0].gridPos | "\(.x),\(.w),\(.y)"' "$F")
P34_Y=$(jq -r '[.panels[]|select(.id==34)][0].gridPos.y' "$F")
P37_Y=$(jq -r '[.panels[]|select(.id==37)][0].gridPos.y' "$F")
P42_Y=$(jq -r '[.panels[]|select(.id==42)][0].gridPos.y' "$F")
assert_eq "$LABEL: p42 friction rate owns a full-width row" "0,24,46" "$P42_GRID"
if [ "$P37_Y" -lt "$P42_Y" ] && [ "$P34_Y" -gt "$P42_Y" ]; then
    echo "[PASS] $LABEL: friction row sits between session depth and the detail tables"; pass=$((pass+1))
else
    echo "[FAIL] $LABEL: friction row is not between session depth (y=$P37_Y) and detail tables (y=$P34_Y)"; fail=$((fail+1))
fi

# Local-model toggle reaches both score surfaces (p40 + p51)
grep -qF 'model_registry' <<< "$P40_SQL" && grep -qF "'\${include_local}'" <<< "$P40_SQL" && { echo "[PASS] $LABEL: p40 honours include_local via model_registry"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p40 missing include_local predicate"; fail=$((fail+1)); }

# Row-keyed bargauges show one gauge per row; bars compare from zero
assert_eq "$LABEL: bargauge panels use all-values reduce" "2/2" "$(jq -r '[.panels[]|select(.type=="bargauge")]|"\([.[]|select(.options.reduceOptions.values==true)]|length)/\(length)"' "$F")"
assert_eq "$LABEL: bargauge bars are zero-based" "2/2" "$(jq -r '[.panels[]|select(.type=="bargauge")]|"\([.[]|select(.fieldConfig.defaults.min==0)]|length)/\(length)"' "$F")"

# Quality risk v2 (AUDIT-SCORING-2026-11-29, corrected composite): mean of
# the four EB-shrunk behavioral quality rates. The learned retention
# composite is retired (session-length artifact; habit != quality).
P50_SQL=$(jq -r '[.panels[]|select(.id==50)][0].targets[0].rawSql' "$F")
grep -qF 'session_model_facts' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 reads the session-model fact table"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing fact source"; fail=$((fail+1)); }
if grep -qF 'scoring_model_weights' <<< "$P50_SQL"; then
    echo "[FAIL] $LABEL: p50 still reads the retired retention weights"; fail=$((fail+1))
else
    echo "[PASS] $LABEL: p50 no longer reads the retired retention weights"; pass=$((pass+1))
fi
grep -qF 'Quality risk (%)' <<< "$P50_SQL" && grep -qF '(urej_p + srej_p + sw_p + ca_p + ab_p + rf_p) / 6' <<< "$P50_SQL" && grep -qF 'Provider refusal rate (95% CI)' <<< "$P50_SQL" && grep -qF 'User pushback rate (95% CI)' <<< "$P50_SQL" && grep -qF 'System pushback rate (95% CI)' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 headline is the equal-weight mean of the six EB quality rates"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing quality-risk composite"; fail=$((fail+1)); }
grep -qF 'v_urej' <<< "$P50_SQL" && grep -qF 'mu_urej' <<< "$P50_SQL" && grep -qF 'v_srej' <<< "$P50_SQL" && grep -qF 'mu_srej' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 computes the MoM fleet prior from the fact table"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing in-SQL MoM prior"; fail=$((fail+1)); }
grep -qF '1.96 * sqrt(' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 factor rates carry 95% intervals"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing confidence intervals"; fail=$((fail+1)); }
grep -qF 'Switch-away rate (95% CI)' <<< "$P50_SQL" && grep -qF 'switch_away' <<< "$P50_SQL" && grep -qF 'transitions' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 switch term is a per-transition hazard, not a snapshot"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing cause-specific switch hazard"; fail=$((fail+1)); }
grep -qF 'no transitions' <<< "$P50_SQL" && grep -qF 'few streams' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 flags missing evidence instead of faking neutral factors"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing evidence flags"; fail=$((fail+1)); }
grep -qF 'Repeat use % (context)' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 keeps repeat-use only as a labelled context column"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing labelled habit context column"; fail=$((fail+1)); }
grep -qF 'Risk 95% CI' <<< "$P50_SQL" && grep -qF '0.5 * (' <<< "$P50_SQL" && grep -qF 'erf(' <<< "$P50_SQL" && grep -qF 'countIf(p_beaten >= 0.99' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 risk carries CIs and posterior-dominance tiers (no precise ranks)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing risk CI/tier construction"; fail=$((fail+1)); }
grep -qF 'ORDER BY m.ranked DESC, m.hi ASC' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 ranks by CI upper bound ascending, ranked first (conservative, lower-is-better)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing conservative upper-bound ranking"; fail=$((fail+1)); }
grep -qF 'turns_n >= 100 AS ranked' <<< "$P50_SQL" && grep -qF 'unranked: <100 turns' <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 gates the ranked list at >=100 turns and flags unranked small samples"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing evidence gate/unranked flags"; fail=$((fail+1)); }
grep -qF 'model_registry' <<< "$P50_SQL" && grep -qF "'\${include_local}'" <<< "$P50_SQL" && { echo "[PASS] $LABEL: p50 honours include_local"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p50 missing include_local predicate"; fail=$((fail+1)); }
if printf '%s' "$P50_SQL" | grep -v '^--' | grep -qE 'goalpost|0\.5,'; then
    echo "[FAIL] $LABEL: p50 still carries goalposts or neutral 0.5 factors"; fail=$((fail+1))
else
    echo "[PASS] $LABEL: p50 has no goalposts and no neutral 0.5 factors"; pass=$((pass+1))
fi

# Meme tier list (p51): S..F rows from the quality-risk tiers, provider
# icons vendored inline (lobe-icons), chips carry risk % + CI hover title.
P51_TYPE=$(jq -r '[.panels[]|select(.id==51)][0].type // "missing"' "$F")
assert_eq "$LABEL: p51 is a Business Text panel" "marcusolsson-dynamictext-panel" "$P51_TYPE"
assert_eq "$LABEL: p51 renders once over all rows" "allRows" "$(jq -r '[.panels[]|select(.id==51)][0].options.renderMode' "$F")"
P51_CONTENT=$(jq -r '[.panels[]|select(.id==51)][0].options.content' "$F")
P51_STYLES=$(jq -r '[.panels[]|select(.id==51)][0].options.styles' "$F")
grep -qF '{{#each data}}' <<< "$P51_CONTENT" && grep -qF 'tl-{{letter}}' <<< "$P51_CONTENT" && grep -qF '{{{cells}}}' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 iterates tier rows with unescaped chip cells"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 tier-row markup missing"; fail=$((fail+1)); }
grep -qF '.tl-S { background: #f08c8c; }' <<< "$P51_STYLES" && grep -qF '.tl-F { background: #f28bf2; }' <<< "$P51_STYLES" && grep -qF '.tl-chip::before' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 carries the meme grade colors and chip icon sizing"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 grade colors/icon CSS missing"; fail=$((fail+1)); }
grep -qF 'data:image/svg+xml;base64,' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 provider icons are vendored base64 SVG CSS backgrounds (sanitize-proof)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing vendored icon data URIs"; fail=$((fail+1)); }
P51_ICON_XMLNS=$(printf '%s' "$P51_STYLES" | grep -o 'base64,[A-Za-z0-9+/=]*' | sed -n '1p' | sed 's/base64,//' | base64 -d | grep -c 'xmlns="http://www.w3.org/2000/svg"') || P51_ICON_XMLNS=0
assert_eq "$LABEL: p51 icon SVGs keep xmlns (required for data-URI images)" "1" "$P51_ICON_XMLNS"
PCOLORS="$REPO_ROOT/conf/grafana/provider-colors.json"
assert_eq "$LABEL: provider color map exists" "true" "$(if [ -f "$PCOLORS" ]; then printf 'true'; else printf 'false'; fi)"
P51_DEEPSEEK_FILL=$(printf '%s' "$P51_STYLES" | grep -o 'base64,[A-Za-z0-9+/=]*' | sed -n '4p' | sed 's/base64,//' | base64 -d | grep -o 'fill="[^"]*"' | sed 's/fill="//; s/"//')
assert_eq "$LABEL: p51 icons colored from the provider color map (deepseek blue)" "$(jq -r '.deepseek' "$PCOLORS")" "$P51_DEEPSEEK_FILL"
grep -qF 'flex-direction: column' <<< "$P51_STYLES" && grep -qF 'width: 40px; height: 40px' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 chips stack a 40px icon above the text"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 chip icon layout missing"; fail=$((fail+1)); }
grep -qF 'width: 168px; height: 134px' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 chips are uniform fixed size"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 chips not uniform size"; fail=$((fail+1)); }
grep -qF '.tl-chip:hover .tl-pop' <<< "$P51_STYLES" && grep -qF '.tl-pop { display: none' <<< "$P51_STYLES" && grep -qF 'body.theme-light & .tl-pop' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 chips carry the transplanted CSS-only hover popover (both themes)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 hover popover CSS missing"; fail=$((fail+1)); }
grep -qF 'body.theme-light & .tl-chip' <<< "$P51_STYLES" && grep -qF 'body.theme-light & .tl-cells' <<< "$P51_STYLES" && grep -qF 'var(--grafana-background-secondary' <<< "$P51_STYLES" && grep -qF 'body.theme-light & .tl-i-moonshot::before' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 lanes/chips/icons react to the shell theme (dark default, light override)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing theme reactivity"; fail=$((fail+1)); }
grep -qF 'gw-intro' <<< "$P51_CONTENT" && grep -qF 'How to read this dashboard' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 keeps the methodology intro above the lanes"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro missing"; fail=$((fail+1)); }
grep -qF 'Sessions / turns' <<< "$P51_CONTENT" && grep -qF 'Repeat use % (context)' <<< "$P51_CONTENT" && grep -qF 'Friction /100 reqs (context)' <<< "$P51_CONTENT" && grep -qF 'Token pricing' <<< "$P51_CONTENT" && grep -qF 'Provider refusals (whole session)' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 intro covers every hover-table row"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro missing hover rows"; fail=$((fail+1)); }
grep -qF "<details class='gw-intro-d'>" <<< "$P51_CONTENT" && grep -qF '<summary' <<< "$P51_CONTENT" && grep -qF '.gw-intro-d[open]' <<< "$P51_STYLES" && grep -qF 'animation: gw-intro-in' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 intro collapses to title and animates open on click"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro not collapsible/animated"; fail=$((fail+1)); }
assert_eq "$LABEL: p51 leads the dashboard (top slot)" "0,0,24" "$(jq -r '[.panels[]|select(.id==51)][0].gridPos | "\(.x),\(.y),\(.w)"' "$F")"
assert_eq "$LABEL: p47 cards retired" "0" "$(jq '[.panels[]|select(.id==47)]|length' "$F")"
P51_SQL=$(jq -r '[.panels[]|select(.id==51)][0].targets[0].rawSql' "$F")
grep -qF 'least(t.tier, 7)' <<< "$P51_SQL" && grep -qF "'S' AS letter" <<< "$P51_SQL" && grep -qF "'F' AS letter" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 maps tier 1..7+ to S..F"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing tier-to-grade mapping"; fail=$((fail+1)); }
grep -qF "'Claude Opus 5.5'" <<< "$P51_SQL" && grep -qF "'Grok 4.7'" <<< "$P51_SQL" && grep -qF "'DeepSeek V4.1 Flash'" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 normalizes model ids to human-readable names"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing human-name map"; fail=$((fail+1)); }
grep -qF 'User Pushback' <<< "$P51_SQL" && grep -qF 'System Pushback' <<< "$P51_SQL" && grep -qF 'tl-pop' <<< "$P51_SQL" && grep -qF 'Repeat use % (context)' <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 hover popover carries the full decomposition"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 hover decomposition missing"; fail=$((fail+1)); }
grep -qF 'User Pushback' <<< "$P51_CONTENT" && grep -qF 'System Pushback' <<< "$P51_CONTENT" && grep -qF 'User Switched' <<< "$P51_CONTENT" && grep -qF 'User Cancels' <<< "$P51_CONTENT" && grep -qF 'User Switched' <<< "$P51_SQL" && grep -qF 'User Cancels' <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 user/system pushback rows split"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 pushback split missing"; fail=$((fail+1)); }
P51_AR=$(jq -r '[.panels[]|select(.id==51)][0].options.afterRender // ""' "$F")
grep -qF 'var-intro' <<< "$P51_AR" && grep -qF 'locationService.partial' <<< "$P51_AR" && grep -qF 'addEventListener("toggle"' <<< "$P51_AR" && grep -qF 'context.element' <<< "$P51_AR" && ! grep -qF 'const d = element.' <<< "$P51_AR" && { echo "[PASS] $LABEL: p51 intro open state persists across refresh via URL (afterRender, context-scoped)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro state not persistent"; fail=$((fail+1)); }
grep -qF 'tl-i-' <<< "$P51_SQL" && grep -qF 'tl-chip' <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 chips carry provider icon classes"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing icon classes/chips"; fail=$((fail+1)); }
grep -qF 'key_id IN (${api_key:singlequote})' <<< "$P51_SQL" && grep -qF "'\${include_local}'" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p50-family scoping honoured by p51"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing key/local scoping"; fail=$((fail+1)); }
grep -qF 'tl-price' <<< "$P51_SQL" && grep -qF 'pricecolor' <<< "$P51_SQL" && grep -qF 'prc AS' <<< "$P51_SQL" && grep -qF "concat('avg. $', toString(round(ifNull(prc.price, 0), 2)), ' / 1M')" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 chips carry a color-coded avg price per 1M tokens"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing price badge"; fail=$((fail+1)); }
grep -qF "cost_source != 'unknown'" <<< "$P51_SQL" && grep -qF "if(isNull(prc.price), '', concat('avg. $" <<< "$P51_SQL" && grep -qF "if(isNull(prc.price), 'n/a'" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 price never dilutes on unpriced rows; badge/hover hidden when no priced data"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 price can present wrong (diluted) data"; fail=$((fail+1)); }
grep -qF 'arraySort(groupArrayIf(tuple(chips.risknum, chips.pricenum, chips.chip)' <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 orders each tier by risk then price (best/cheapest first)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing risk/price ordering"; fail=$((fail+1)); }
grep -qF "'bigpickle'" <<< "$P51_SQL" && grep -qF '.tl-i-bigpickle::before' <<< "$P51_STYLES" && grep -qF '.tl-price {' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 Big Pickle icon + price badge styling present"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing bigpickle icon/price CSS"; fail=$((fail+1)); }
grep -qF 'top: 4px; right: 6px' <<< "$P51_STYLES" && grep -qF 'body.theme-light & .tl-i-bigpickle::before' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 price badge top-right; Big Pickle inverted for dark mode"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 price placement / dark-mode icon wrong"; fail=$((fail+1)); }
grep -qF 'Token pricing $/1M (in/out/cache)' <<< "$P51_SQL" && grep -qF 'rate_cache' <<< "$P51_SQL" && grep -qF '<tr class="tl-pop-price"><td>Token pricing' <<< "$P51_SQL" && grep -qF '.tl-pop-price td { border-bottom: 2px solid' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 hover leads with token pricing above a bold separator"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing token pricing row"; fail=$((fail+1)); }
grep -qF 'nprice' <<< "$P51_SQL" && grep -qF 'chips.tiern = letters.tier' <<< "$P51_SQL" && grep -qF '{{{cells}}}' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 viewer-only Normalise-for-price re-buckets tiers via dashboard variable"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing price-normalise switch"; fail=$((fail+1)); }
NPRICE_LABEL=$(jq -r '[.templating.list[]|select(.name=="nprice")][0].label // "missing"' "$F")
NPRICE_TYPE=$(jq -r '[.templating.list[]|select(.name=="nprice")][0].type // "missing"' "$F")
[ "$NPRICE_LABEL" = "Normalise for price" ] && [ "$NPRICE_TYPE" = "custom" ] && { echo "[PASS] $LABEL: p51 normalise is a constant-label URL-persisted Grafana variable (survives refresh)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 normalise variable missing/mislabelled"; fail=$((fail+1)); }
grep -qF 'max(dom_better) OVER (' <<< "$P51_SQL" && grep -qF 'max(dom_better) OVER (' <<< "$P50_SQL" && grep -qF 'dense_rank() OVER (ORDER BY raw ASC)' <<< "$P51_SQL" && grep -qF 'dense_rank() OVER (ORDER BY raw ASC)' <<< "$P50_SQL" && grep -qF ') WHERE cells != ' <<< "$P51_SQL" && { echo "[PASS] $LABEL: tiers monotonic, contiguous (dense_rank) and empty rows dropped"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: missing monotonic/contiguous tier closure"; fail=$((fail+1)); }
grep -qF 'tl-prov' <<< "$P51_SQL" && grep -qF '.tl-prov {' <<< "$P51_STYLES" && grep -qF "'Anthropic'" <<< "$P51_SQL" && { echo "[PASS] $LABEL: p51 chip carries centered thin provider line"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 missing provider line"; fail=$((fail+1)); }

grep -qF 'tl-pop-rate' <<< "$P51_SQL" && grep -qF '.tl-pop-rate td:first-child { opacity: 1; color: #70c1b3; }' <<< "$P51_STYLES" && grep -qF 'body.theme-light & .tl-pop-rate td:last-child { color: #247ba0; }' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 six problem rates are colored apart from the context rows (both themes)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 problem-rate rows not visually separated"; fail=$((fail+1)); }
grep -qF 'window.__gwTierPopBound' <<< "$P51_AR" && grep -qF 'safeRect' <<< "$P51_AR" && grep -qF 'max-height: calc(100vh - 24px)' <<< "$P51_STYLES" && ! grep -qF '.tl-chip:last-child .tl-pop' <<< "$P51_STYLES" && { echo "[PASS] $LABEL: p51 popover is clamped inside every clipping ancestor (no edge overflow)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 popover can still be clipped at panel edges"; fail=$((fail+1)); }

grep -qF 'six</b> measured problem rates' <<< "$P51_CONTENT" && grep -qF '/ all follow-up turns' <<< "$P51_CONTENT" && grep -qF '/ turns followed by any model' <<< "$P51_CONTENT" && grep -qF '/ all streams' <<< "$P51_CONTENT" && grep -qF '/ all sessions' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 intro defines all six problem rates with their denominators"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro does not define the six rates"; fail=$((fail+1)); }
grep -qF '100 or more turns' <<< "$P51_CONTENT" && grep -qF 'empirical Bayes' <<< "$P51_CONTENT" && grep -qF 'pairwise dominance' <<< "$P51_CONTENT" && { echo "[PASS] $LABEL: p51 intro states the rank gate, shrinkage and tier rule"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: p51 intro missing gate/shrinkage/tier rule"; fail=$((fail+1)); }
grep -qF 'round(100 * qc.fric_n' <<< "$P51_SQL" && grep -qF 'round(100 * m.fric_n' <<< "$P50_SQL" && { echo "[PASS] $LABEL: friction is per 100 requests in p50/p51 (matches the /100 label)"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: friction scale does not match its /100 label"; fail=$((fail+1)); }

# Datasource-path regression: execute the Grafana-interpolated rawSql against
# ClickHouse exactly as the datasource would (vars + $__timeFilter substituted).
# Catches quoting/interpolation bugs that sql_render + lint alone miss.
CH_URL="${CH_URL:-http://${CLICKHOUSE_HOST:-localhost}:${CLICKHOUSE_PORT:-8123}}"
source "$REPO_ROOT/res/scripts/lib-ch.sh" || exit 1
GF_TMP="$(mktemp)"
GF_OUT="$(mktemp)"
P50_ROWS="$(mktemp)"
for pid in 40 50 51; do
    jq -r --argjson p "$pid" '[.panels[]|select(.id==$p)][0].targets[0].rawSql' "$F" > "$GF_TMP"
    sed -i -e "s/\${api_key:singlequote}/'default'/g" -e "s/\${include_local}/no/g" -e "s/\${nprice:singlequote}/'0'/g" -e "s/\$__timeFilter(last_ts)/last_ts >= now() - INTERVAL 90 DAY/g" -e "s/\$__timeFilter(timestamp)/timestamp >= now() - INTERVAL 90 DAY/g" "$GF_TMP"
    GF_RC=0
    ch_exec_file "$GF_TMP" 120 > "$GF_OUT" || GF_RC=$?
    assert_eq "$LABEL: p$pid Grafana-interpolated rawSql executes (datasource path)" "0" "$GF_RC"
    [ "$pid" = 50 ] && cp "$GF_OUT" "$P50_ROWS"
done
rm -f "$GF_TMP" "$GF_OUT"

# Tier regression: a wide CI must never buy a top tier. If a model's mean risk
# sits above another ranked model's whole CI, it must land in a worse tier.
grep -qF 'countIf(p_beaten >= 0.99' <<< "$P50_SQL" && grep -qF 'a.nrisk - b.nrisk' <<< "$P51_SQL" && grep -qF 'a.nse * a.nse + b.nse * b.nse' <<< "$P51_SQL" && grep -qF 'Expected rank (normal approx.)' <<< "$P51_SQL" && { echo "[PASS] $LABEL: tiers separate on posterior dominance and hover shows expected rank"; pass=$((pass+1)); } || { echo "[FAIL] $LABEL: tier predicate/expected rank missing"; fail=$((fail+1)); }
TIER_BAD=$(awk -F'\t' '$4>0 { n++; r[n]=$2+0; t[n]=$4+0 } END { bad=0; for(i=1;i<=n;i++) for(j=1;j<=n;j++) if (r[i] > r[j] && t[i] < t[j]) bad++; print bad+0 }' "$P50_ROWS")
assert_eq "$LABEL: live tiers are monotonic in risk (no inversion regression)" "0" "$TIER_BAD"
rm -f "$P50_ROWS"

# Regression: unpriced ranked models (e.g. free/local) must keep risk as the
# price-normalised value instead of nulling the ranking arrays (all-key 6mo).
P51_GF_TMP="$(mktemp)"
P51_GF_OUT="$(mktemp)"
jq -r --argjson p 51 '[.panels[]|select(.id==$p)][0].targets[0].rawSql' "$F" > "$P51_GF_TMP"
sed -i -e "s/\${api_key:singlequote}/'unknown'/g" -e "s/\${include_local}/yes/g" -e "s/\${nprice:singlequote}/'0'/g" -e "s/\$__timeFilter(last_ts)/last_ts >= now() - INTERVAL 6 MONTH/g" -e "s/\$__timeFilter(timestamp)/timestamp >= now() - INTERVAL 6 MONTH/g" "$P51_GF_TMP"
P51_GF_RC=0
ch_exec_file "$P51_GF_TMP" 120 > "$P51_GF_OUT" || P51_GF_RC=$?
assert_eq "$LABEL: p51 executes with unpriced ranked models (all-key 6mo)" "0" "$P51_GF_RC"
if grep -qF 'Deepseek-v4-flash-free' "$P51_GF_OUT"; then
    echo "[PASS] $LABEL: p51 keeps unpriced ranked models in the tier list"
    pass=$((pass+1))
else
    echo "[FAIL] $LABEL: p51 dropped unpriced ranked models"
    fail=$((fail+1))
fi
rm -f "$P51_GF_TMP" "$P51_GF_OUT"

# Cross-dashboard invariant: shared api_key + model templating identical
check_templating_sync

summary "test_dashboard_experience.sh"
