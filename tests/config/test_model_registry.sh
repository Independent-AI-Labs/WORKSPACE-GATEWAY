#!/bin/bash
set -euo pipefail

# tests/config/test_model_registry.sh
# Guards the canonical model registry (conf/model-registry.yaml) and the
# single-writer / single-normalizer architecture:
#
#   1. Functional: model_registry.canonical() maps every known alias
#      variant to its canonical models.dev-style id (runs in container
#      LuaJIT, no stack required).
#   2. Drift: generated artifacts (model_registry.lua, vector.toml
#      GENERATED block) are in sync with the YAML (gen --check).
#   3. Single-writer: pricing:* dict keys are written ONLY by
#      provider_sync_catalog.lua; cost_calc.lua has no models.dev fetch.
#   4. Single-normalizer: canonicalization logic lives ONLY in
#      model_registry.lua; no other plugin lowercases/strip-slashes model
#      names; vector.toml normalization exists only inside the GENERATED
#      block.

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=yaml_helpers.sh
source "$SCRIPT_DIR/yaml_helpers.sh" || exit 1
IMAGE="apache/apisix:3.18.0-debian"

pass=0
fail=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- expected: [$expected], actual: [$actual]"
        fail=$((fail + 1))
    fi
}

summary() {
    echo ""
    echo "test_model_registry.sh: $pass passed, $fail failed"
    if [ "$fail" -gt 0 ]; then
        exit 1
    fi
}

# ---------- 1. functional canonical() tests ----------
LUA_OUTPUT=$("$PODMAN_BIN" run --rm \
    -v "$REPO_ROOT/plugins/custom:/plugins/custom:ro" \
    --entrypoint /usr/local/openresty/luajit/bin/luajit \
    "$IMAGE" \
    -e '
package.path = "/plugins/custom/?.lua;" .. package.path
local r = require("model_registry")
local pass, fail = 0, 0
local function check(desc, expected, actual)
    if expected == actual then pass = pass + 1; print("[PASS] " .. desc)
    else fail = fail + 1; print("[FAIL] " .. desc .. " -- expected: " .. tostring(expected) .. ", actual: " .. tostring(actual)) end
end

-- exact alias hits (lowercased full string)
check("frank/GLM-5.2 -> glm-5.2", "glm-5.2", r.canonical("frank/GLM-5.2"))
check("accounts/fireworks/models/glm-5p2 -> glm-5.2", "glm-5.2", r.canonical("accounts/fireworks/models/glm-5p2"))
check("Accounts/Fireworks/Models/GLM-5P2 -> glm-5.2", "glm-5.2", r.canonical("Accounts/Fireworks/Models/GLM-5P2"))
check("glm-5p2 -> glm-5.2", "glm-5.2", r.canonical("glm-5p2"))
check("z-ai/glm-5.2 -> glm-5.2", "glm-5.2", r.canonical("z-ai/glm-5.2"))
check("z-ai/glm-5.3 -> glm-5.3", "glm-5.3", r.canonical("z-ai/glm-5.3"))
check("zai.glm-5 -> glm-5 (dot-form bedrock id)", "glm-5", r.canonical("zai.glm-5"))
check("glm-5.3 stays glm-5.3", "glm-5.3", r.canonical("glm-5.3"))
check("glm-5p1 -> glm-5.1", "glm-5.1", r.canonical("glm-5p1"))
check("kimi-for-coding -> kimi-k2.7-code", "kimi-k2.7-code", r.canonical("kimi-for-coding"))
check("k3 -> kimi-k3", "kimi-k3", r.canonical("k3"))
check("moonshotai/kimi-k3 -> kimi-k3", "kimi-k3", r.canonical("moonshotai/kimi-k3"))
check("moonshotai/kimi-k2.7-code -> kimi-k2.7-code", "kimi-k2.7-code", r.canonical("moonshotai/kimi-k2.7-code"))
check("deepseek-flash -> deepseek-v4.1-flash", "deepseek-v4.1-flash", r.canonical("deepseek-flash"))
check("deepseek-v4.1-flash stays", "deepseek-v4.1-flash", r.canonical("deepseek-v4.1-flash"))
check("/zip/MiniCPM5-1B-Q8_0.gguf -> minicpm5-1b-q8_0.gguf", "minicpm5-1b-q8_0.gguf", r.canonical("/zip/MiniCPM5-1B-Q8_0.gguf"))

-- canonical ids are stable
check("glm-5.2 stays glm-5.2", "glm-5.2", r.canonical("glm-5.2"))
check("GLM-5.2 -> glm-5.2", "glm-5.2", r.canonical("GLM-5.2"))
check("kimi-k2.7-code stays", "kimi-k2.7-code", r.canonical("kimi-k2.7-code"))
check("kimi-k3 stays", "kimi-k3", r.canonical("kimi-k3"))

-- last-segment alias hit (unknown provider prefix + known alias)
check("someprovider/kimi-for-coding -> kimi-k2.7-code", "kimi-k2.7-code", r.canonical("someprovider/kimi-for-coding"))
check("vercel/zai/glm-5.2 -> glm-5.2 (seg hit)", "glm-5.2", r.canonical("vercel/zai/glm-5.2"))

-- unknown models pass through as lowercase last segment
check("unknown-model passes through", "unknown-model", r.canonical("unknown-model"))
check("upstream/Model-X -> model-x", "model-x", r.canonical("upstream/Model-X"))
check("gw-integration-seed-model passes through", "gw-integration-seed-model", r.canonical("gw-integration-seed-model"))

-- edge cases
check("empty -> empty", "", r.canonical(""))
check("nil -> empty", "", r.canonical(nil))
check("is_canonical(glm-5.2)", true, r.is_canonical("glm-5.2"))
check("is_canonical(glm-5p2) is false", false, r.is_canonical("glm-5p2"))

io.stderr:write(string.format("LUA_RESULTS:%d,%d\n", pass, fail))
' 2>&1)

echo "$LUA_OUTPUT" | grep -E '^\[(PASS|FAIL)\]'

LUA_RESULTS=$(echo "$LUA_OUTPUT" | grep 'LUA_RESULTS:' | sed 's/.*LUA_RESULTS://')
LUA_PASS=$(echo "$LUA_RESULTS" | cut -d, -f1)
LUA_FAIL=$(echo "$LUA_RESULTS" | cut -d, -f2)
pass=$((pass + ${LUA_PASS:-0}))
fail=$((fail + ${LUA_FAIL:-0}))

# ---------- 2. codegen drift check ----------
if GEN_OUT=$(bash "$REPO_ROOT/res/scripts/telemetry/gen-model-registry.sh" --check 2>&1); then
    echo "[PASS] generated artifacts in sync with conf/model-registry.yaml"
    pass=$((pass + 1))
else
    echo "[FAIL] generated artifacts out of sync -- run res/scripts/telemetry/gen-model-registry.sh"
    echo "$GEN_OUT"
    fail=$((fail + 1))
fi

# ---------- 3. single-writer guards ----------
PRICING_WRITERS=$(grep -rln 'dict:set("pricing:"' "$REPO_ROOT/plugins/custom/" | tr '\n' ' ')
assert_eq "only provider_sync_pricing.lua writes pricing:* keys" \
    "$REPO_ROOT/plugins/custom/provider_sync_pricing.lua " "$PRICING_WRITERS"

MODELS_DEV_FETCHES=$(grep -rl 'models.dev/api.json' "$REPO_ROOT/plugins/custom/" | tr '\n' ' ')
assert_eq "only provider_sync_catalog.lua references models.dev" \
    "$REPO_ROOT/plugins/custom/provider_sync_catalog.lua " "$MODELS_DEV_FETCHES"

# ---------- 4. single-normalizer guards ----------
NORMALIZE_DEFS=$(grep -rln 'function.*normalize_key\|function.*canonical' "$REPO_ROOT/plugins/custom/" | tr '\n' ' ')
assert_eq "canonicalization defined only in model_registry.lua" \
    "$REPO_ROOT/plugins/custom/model_registry.lua " "$NORMALIZE_DEFS"

COST_CALC_NORMALIZE_RC=0
COST_CALC_NORMALIZE=$(grep -c 'normalize_key' "$REPO_ROOT/plugins/custom/cost_calc.lua" ) || { COST_CALC_NORMALIZE_RC=$?; COST_CALC_NORMALIZE="0"; }
assert_eq "cost_calc.lua has no normalize_key" "0" "$COST_CALC_NORMALIZE"

SSE_USAGE_NORMALIZE_RC=0
SSE_USAGE_NORMALIZE=$(grep -c 'normalize_key' "$REPO_ROOT/plugins/custom/sse-usage.lua" ) || { SSE_USAGE_NORMALIZE_RC=$?; SSE_USAGE_NORMALIZE="0"; }
assert_eq "sse-usage.lua has no normalize_key" "0" "$SSE_USAGE_NORMALIZE"

# Aborted-before-message_start streams must take the model captured in
# access() (ctx.sse_req_model), not ngx.req.get_body_data() which is nil
# once the body spools to a temp file.
SSE_USAGE_REQMODEL_RC=0
SSE_USAGE_REQMODEL=$(grep -c 'ctx.sse_model or ctx.sse_req_model' "$REPO_ROOT/plugins/custom/sse-usage.lua" ) || { SSE_USAGE_REQMODEL_RC=$?; SSE_USAGE_REQMODEL="0"; }
assert_eq "sse-usage.lua log attributes from the captured request model" "1" "$SSE_USAGE_REQMODEL"
SSE_USAGE_RAWBODY_RC=0
SSE_USAGE_RAWBODY=$(grep -c 'ngx.req.get_body_data' "$REPO_ROOT/plugins/custom/sse-usage.lua" ) || { SSE_USAGE_RAWBODY_RC=$?; SSE_USAGE_RAWBODY="0"; }
assert_eq "sse-usage.lua log no longer reads the raw body for model" "0" "$SSE_USAGE_RAWBODY"

# vector.toml: the last-slash regex must appear only inside GENERATED block
VECTOR_TOML="$REPO_ROOT/conf/vector.toml"
REGEX_COUNT_RC=0
REGEX_COUNT=$(grep -c 'parse_regex(model_lower' "$VECTOR_TOML" ) || { REGEX_COUNT_RC=$?; REGEX_COUNT="0"; }
assert_eq "vector.toml model regex exactly once (generated block)" "1" "$REGEX_COUNT"
OLD_VRL_RC=0
OLD_VRL=$(grep -c 'parse_regex(model_norm' "$VECTOR_TOML" ) || { OLD_VRL_RC=$?; OLD_VRL="0"; }
assert_eq "vector.toml has no hand-written model_norm remap" "0" "$OLD_VRL"

# ---------- 5. local-model registry sync (include_local toggle source) ----------
SYNC_DRY=$(bash "$REPO_ROOT/res/scripts/telemetry/sync-model-registry.sh" --dry-run)
SYNC_ROWS=$(printf '%s\n' "$SYNC_DRY" | grep -c $'\t')
SYNC_LOCAL=$(printf '%s\n' "$SYNC_DRY" | grep -c "minicpm5-2b-fp8-q8_0.gguf	1	llamafile")
assert_eq "sync dry-run emits one row per registry model" \
    "$(grep -c '^  [a-z0-9._-]*:' "$REPO_ROOT/conf/model-registry.yaml" )" "$SYNC_ROWS"
assert_eq "sync marks the llamafile model local" "1" "$SYNC_LOCAL"
SYNC_NOT_LOCAL_RC=0
SYNC_NOT_LOCAL=$(printf '%s\n' "$SYNC_DRY" | grep -c "glm-5.3	1	" ) || { SYNC_NOT_LOCAL_RC=$?; SYNC_NOT_LOCAL="0"; }
assert_eq "vendor models are not local" "0" "$SYNC_NOT_LOCAL"

summary
