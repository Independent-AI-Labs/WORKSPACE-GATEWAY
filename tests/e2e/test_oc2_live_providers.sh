#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=../../res/scripts/lib-sql.sh
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1

WORKSPACE_ROOT="$REPO_ROOT"
while [[ "$WORKSPACE_ROOT" != "/" && ! -f "$WORKSPACE_ROOT/pyproject.toml" ]]; do
    WORKSPACE_ROOT="$(dirname "$WORKSPACE_ROOT")"
done
if [[ ! -f "$WORKSPACE_ROOT/pyproject.toml" ]]; then
    echo "[FAIL] workspace root with pyproject.toml not found" >&2
    exit 1
fi

if [ -f "$REPO_ROOT/.env" ]; then
    set -a
    source "$REPO_ROOT/.env" || exit 1
    set +a
fi

if [ "${1:-}" != "--live" ] && [ -z "${RUN_OC2_LIVE_TESTS:-}" ]; then
    echo "[SKIP] not live: pass --live or set RUN_OC2_LIVE_TESTS=1"
    exit 0
fi

GATEWAY_URL="${WORKSPACE_GATEWAY_URL:-http://localhost:9080}"
ANTHROPIC_ID="workspace-gw-anthropic-coding-plan-passthrough"
OPENCODE_ID="workspace-gw-opencode-go-api-key"
ALIBABA_ID="workspace-gw-alibaba-token-plan-passthrough"
ANTHROPIC_MODEL="claude-haiku-4-5-20251001"
OPENCODE_MODEL="minimax-m3"
ALIBABA_MODEL="qwen3.8-max"

V1_HOME="$HOME"
V1_AUTH="${V1_OPENCODE_AUTH:-$V1_HOME/.local/share/opencode/auth.json}"
V1_CONFIG="${V1_HOME}/.config/opencode/opencode.jsonc"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/oc2-live-e2e-XXXXXX")"
cleanup() {
    if [[ "${KEEP_OC2_LIVE_TMP:-0}" == "1" ]]; then
        echo "[INFO] kept temp dir: $TMP_ROOT"
    else
        rm -rf "$TMP_ROOT"
    fi
}
trap cleanup EXIT

for tool in jq curl sqlite3 openssl grep sed tail timeout sha256sum cut; do
    if ! command -v "$tool" > "$TMP_ROOT/tool-check.txt" 2>&1; then
        echo "[FAIL] required tool missing: $tool" >&2
        exit 1
    fi
done
NODE_BIN="$WORKSPACE_ROOT/.boot-linux/bin/node"
if [[ ! -x "$NODE_BIN" ]]; then
    echo "[FAIL] node binary not executable: $NODE_BIN" >&2
    exit 1
fi
V2_BIN="$("$NODE_BIN" "$WORKSPACE_ROOT/workspace/opencode2/runtime/resolve-binary.mjs")"
if [[ ! -x "$V2_BIN" ]]; then
    echo "[FAIL] OpenCode 2 binary not executable: $V2_BIN" >&2
    exit 1
fi
if [[ ! -r "$V1_AUTH" ]]; then
    echo "[FAIL] V1 auth file not readable: $V1_AUTH" >&2
    exit 1
fi

pass=0
fail=0
check() {
    local desc="$1"
    local result="$2"
    if [[ "$result" == "0" ]]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc"
        fail=$((fail + 1))
    fi
}

V1_OTHER_HASH_BEFORE=""
V1_CONFIG_HASH_BEFORE=""
if jq -e --arg o "$OPENCODE_ID" --arg l "$ALIBABA_ID" '{($o): .[$o], ($l): .[$l]}' "$V1_AUTH" > "$TMP_ROOT/v1-other.json"; then
    V1_OTHER_HASH_BEFORE="$(sha256sum "$TMP_ROOT/v1-other.json" | cut -d' ' -f1)"
fi
if [[ -f "$V1_CONFIG" ]]; then
    V1_CONFIG_HASH_BEFORE="$(sha256sum "$V1_CONFIG" | cut -d' ' -f1)"
fi

if ! jq -e --arg a "$ANTHROPIC_ID" --arg o "$OPENCODE_ID" --arg l "$ALIBABA_ID" '
  (.[$a] | .type == "oauth" and (.access | type == "string") and (.access | length > 0)
    and (.refresh | type == "string") and (.refresh | length > 0))
  and (.[$o] | (.type == "api" or .type == "key") and (.key | type == "string") and (.key | length > 0))
  and (.[$l] | (.type == "api" or .type == "key") and (.key | type == "string") and (.key | length > 0))
' "$V1_AUTH" > "$TMP_ROOT/v1-auth-check.json"; then
    echo "[FAIL] V1 auth missing required provider credentials" >&2
    exit 1
fi

gateway_probe="$TMP_ROOT/gateway-probe.json"
probe_rc=0
probe_code="$(curl -sS -o "$gateway_probe" -w "%{http_code}" --max-time 10 \
    "$GATEWAY_URL/gateway/providers" 2> "$TMP_ROOT/gateway-probe.err")" || { probe_rc=$?; probe_code="000"; }
if [[ "$probe_rc" -ne 0 || "$probe_code" != "200" ]]; then
    echo "[FAIL] gateway not ready at $GATEWAY_URL (HTTP $probe_code)" >&2
    exit 1
fi

OC2_HOME="$TMP_ROOT/oc2"
CONFIG_FILE="$OC2_HOME/config/opencode/opencode.jsonc"
AUTH_FILE="$OC2_HOME/data/opencode/auth.json"
USER_HOME="$TMP_ROOT/userhome"
WORK_DIR="$TMP_ROOT/work"
mkdir -p "$OC2_HOME/config/opencode" "$OC2_HOME/data/opencode" "$OC2_HOME/cache" \
    "$OC2_HOME/state" "$OC2_HOME/run" "$USER_HOME" "$WORK_DIR"
chmod 700 "$OC2_HOME"

install_rc=0
OC2_HOME="$OC2_HOME" bash "$REPO_ROOT/res/scripts/access/install-oc2-gateway-auth" install \
    > "$TMP_ROOT/install.log" 2>&1 || install_rc=$?
if [[ "$install_rc" -ne 0 ]]; then
    echo "[FAIL] OC2 gateway auth plugin install failed" >&2
    sed -n '1,120p' "$TMP_ROOT/install.log" >&2
    exit 1
fi

for provider_id in "$ANTHROPIC_ID" "$OPENCODE_ID" "$ALIBABA_ID"; do
    gen_rc=0
    "$NODE_BIN" "$REPO_ROOT/res/scripts/access/oc2-provider-config.mjs" \
        --provider-id "$provider_id" --gateway "$GATEWAY_URL" --oc2-home "$OC2_HOME" \
        > "$TMP_ROOT/gen-${provider_id}.json" 2> "$TMP_ROOT/gen-${provider_id}.err" || gen_rc=$?
    if [[ "$gen_rc" -ne 0 ]]; then
        echo "[FAIL] OC2 config generation failed for $provider_id" >&2
        sed -n '1,120p' "$TMP_ROOT/gen-${provider_id}.err" >&2
        exit 1
    fi
done

config_ok=1
if jq -e --arg a "$ANTHROPIC_ID" --arg o "$OPENCODE_ID" --arg l "$ALIBABA_ID" '
  (.provider | has($a) and has($o) and has($l))
  and (.plugins | type == "array" and length == 1)
  and (.plugins[0].options.provider == $a)
' "$CONFIG_FILE" > "$TMP_ROOT/config-check.json"; then
    config_ok=0
fi
check "OC2 config: one plugin for Anthropic, none for API-key providers" "$config_ok"

jq --arg a "$ANTHROPIC_ID" --arg o "$OPENCODE_ID" --arg l "$ALIBABA_ID" '{
  ($a): (.[$a] | .access = "oc2-live-e2e-invalid-access" | .expires = 1),
  ($o): .[$o],
  ($l): .[$l]
}' "$V1_AUTH" > "$AUTH_FILE"
chmod 600 "$AUTH_FILE"

export OC2_HOME
export HOME="$USER_HOME"
export XDG_CONFIG_HOME="$OC2_HOME/config"
export XDG_DATA_HOME="$OC2_HOME/data"
export XDG_STATE_HOME="$OC2_HOME/state"
export XDG_CACHE_HOME="$OC2_HOME/cache"
export XDG_RUNTIME_DIR="$OC2_HOME/run"
export OPENCODE_CONFIG_DIR="$OC2_HOME/config/opencode"
export OPENCODE_DISABLE_AUTOUPDATE=1
export OPENCODE_PASSWORD="$(openssl rand -hex 24)"

run_v2() {
    local label="$1"
    local provider="$2"
    local model="$3"
    local out="$TMP_ROOT/${label}.out"
    local err="$TMP_ROOT/${label}.err"
    local rc=0
    (
        cd "$WORK_DIR"
        timeout 180 "$V2_BIN" run --standalone -m "${provider}/${model}" 'Reply with the single word: ok'
    ) > "$out" 2> "$err" || rc=$?
    if [[ "$rc" -eq 0 ]] && grep -Eqi '(^|[^[:alnum:]_])ok([^[:alnum:]_]|$)' "$out"; then
        return 0
    fi
    echo "[DEBUG] ${label} rc=$rc" >&2
    sed -n '1,80p' "$out" >&2
    tail -40 "$err" >&2
    return 1
}

sync_v1_anthropic() {
    local shards=("$OC2_HOME"/data/opencode/shard-*.db)
    local shard="${shards[0]:-}"
    if [[ -z "$shard" || ! -f "$shard" ]]; then
        return 1
    fi
    local value
    value="$(sql_render sqlite/tests/oc2-live-providers/credential-value.sql "NAME=${ANTHROPIC_ID}" | sqlite3 "$shard")"
    if [[ -z "$value" ]]; then
        return 1
    fi
    if ! jq -e '.type == "oauth" and (.access | type == "string") and (.access | length > 0)
      and (.refresh | type == "string") and (.refresh | length > 0)' <<< "$value" \
        > "$TMP_ROOT/refresh-check.json"; then
        return 1
    fi
    local tmp
    tmp="$(mktemp "${V1_AUTH}.XXXXXX")"
    jq --arg a "$ANTHROPIC_ID" --argjson v "$value" \
        '.[$a] = {type: "oauth", access: $v.access, refresh: $v.refresh, expires: $v.expires}' \
        "$V1_AUTH" > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$V1_AUTH"
}

anthropic_rc=0
run_v2 anthropic "$ANTHROPIC_ID" "$ANTHROPIC_MODEL" || anthropic_rc=$?
sync_rc=0
sync_v1_anthropic || sync_rc=$?
if [[ "$anthropic_rc" -eq 0 && "$sync_rc" -eq 0 ]]; then
    check "Anthropic coding-plan passthrough via OC2 with V1 OAuth refresh" "0"
else
    check "Anthropic coding-plan passthrough via OC2 with V1 OAuth refresh" "1"
fi

opencode_rc=0
run_v2 opencode-go "$OPENCODE_ID" "$OPENCODE_MODEL" || opencode_rc=$?
check "OpenCode Go API-key passthrough via OC2" "$opencode_rc"

alibaba_rc=0
run_v2 alibaba "$ALIBABA_ID" "$ALIBABA_MODEL" || alibaba_rc=$?
check "Alibaba Token Plan passthrough via OC2" "$alibaba_rc"

isolation_ok=0
if jq -e --arg o "$OPENCODE_ID" --arg l "$ALIBABA_ID" '{($o): .[$o], ($l): .[$l]}' "$V1_AUTH" > "$TMP_ROOT/v1-other-after.json"; then
    V1_OTHER_HASH_AFTER="$(sha256sum "$TMP_ROOT/v1-other-after.json" | cut -d' ' -f1)"
    if [[ -z "$V1_OTHER_HASH_BEFORE" || "$V1_OTHER_HASH_BEFORE" == "$V1_OTHER_HASH_AFTER" ]]; then
        if [[ -z "$V1_CONFIG_HASH_BEFORE" ]]; then
            isolation_ok=0
        else
            V1_CONFIG_HASH_AFTER="$(sha256sum "$V1_CONFIG" | cut -d' ' -f1)"
            if [[ "$V1_CONFIG_HASH_BEFORE" == "$V1_CONFIG_HASH_AFTER" ]]; then
                isolation_ok=0
            else
                isolation_ok=1
            fi
        fi
    else
        isolation_ok=1
    fi
else
    isolation_ok=1
fi
check "OC2 setup leaves V1 config and non-Anthropic V1 credentials unchanged" "$isolation_ok"

echo ""
echo "OC2 live provider E2E tests: $pass passed, $fail failed"
if [[ "$fail" -gt 0 ]]; then
    exit 1
fi
