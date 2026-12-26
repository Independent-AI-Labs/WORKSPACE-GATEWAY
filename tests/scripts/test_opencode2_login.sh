#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CLIENT_SCRIPT="$REPO_ROOT/res/scripts/access/opencode2-provider-login.sh"

pass=0
fail=0

assert_eq() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- expected: $expected, actual: $actual"
        fail=$((fail + 1))
    fi
}

assert_contains() {
    local desc="$1"
    local needle="$2"
    local haystack="$3"
    if printf '%s' "$haystack" | grep -qF -- "$needle"; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- missing: $needle in: $haystack"
        fail=$((fail + 1))
    fi
}

summary() {
    echo ""
    echo "test_opencode2_login.sh: $pass passed, $fail failed"
    if [ "$fail" -gt 0 ]; then
        exit 1
    fi
}

if [ ! -f "$CLIENT_SCRIPT" ]; then
    echo "[FAIL] OC2 client script not found: $CLIENT_SCRIPT"
    exit 1
fi

HELP_RC=0
HELP_OUTPUT=$(bash "$CLIENT_SCRIPT" --help 2>&1) || HELP_RC=$?
assert_eq "help exits 0" "0" "$HELP_RC"
assert_contains "help shows usage" "Usage:" "$HELP_OUTPUT"
assert_contains "help mentions --all" "--all" "$HELP_OUTPUT"
assert_contains "help mentions --sync" "--sync" "$HELP_OUTPUT"
assert_contains "help mentions --require-auth" "--require-auth" "$HELP_OUTPUT"

MISSING_RC=0
MISSING_OUTPUT=$(bash "$CLIENT_SCRIPT" --gateway http://localhost:9080 2>&1) || MISSING_RC=$?
assert_contains "missing provider-id errors" "ERROR: --provider-id is required" "$MISSING_OUTPUT"

INVALID_RC=0
INVALID_OUTPUT=$(bash "$CLIENT_SCRIPT" --provider-id test --gateway ftp://bad 2>&1) || INVALID_RC=$?
assert_contains "invalid gateway errors" "ERROR: --gateway must be an http(s) URL" "$INVALID_OUTPUT"

if ! command -v uv 1>&2; then
    echo "[SKIP] uv not available; skipping OC2 shell flow tests"
    pass=$((pass + 1))
    summary
fi

TMPDIR="$(mktemp -d)"
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ]; then
        if ! kill "$SERVER_PID" 1>&2; then
            echo "[INFO] simulated gateway already exited" >&2
        fi
    fi
    rm -rf "$TMPDIR"
}
trap cleanup EXIT

PORT_FILE="$TMPDIR/port"
LOG_FILE="$TMPDIR/server.log"
uv run --no-sync python "$SCRIPT_DIR/mock_provider_server.py" "$PORT_FILE" "$LOG_FILE" >>"$LOG_FILE" 2>&1 &
SERVER_PID=$!

for _ in $(seq 1 30); do
    if [ -f "$PORT_FILE" ] && [ -s "$PORT_FILE" ]; then
        break
    fi
    sleep 0.1
done
if [ ! -f "$PORT_FILE" ] || [ ! -s "$PORT_FILE" ]; then
    echo "[FAIL] simulated gateway did not start"
    exit 1
fi
PORT="$(cat "$PORT_FILE")"
GATEWAY="http://127.0.0.1:$PORT"

make_oc2_home() {
    local home="$1"
    mkdir -p "$home/config/opencode/plugins/gateway-auth"
    printf 'export default {}\n' > "$home/config/opencode/plugins/gateway-auth/index.js"
}

OC2_HOME="$TMPDIR/oc2"
make_oc2_home "$OC2_HOME"
CONFIG_FILE="$OC2_HOME/config/opencode/opencode.jsonc"
AUTH_FILE="$OC2_HOME/data/opencode/auth.json"

# Config-only API-key provider: no auth file, V2 config written.
CONFIG_ONLY_RC=0
CONFIG_ONLY_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" 2>&1) || CONFIG_ONLY_RC=$?
assert_eq "config-only install exits 0" "0" "$CONFIG_ONLY_RC"
assert_contains "config-only reports config completion" "Config-only setup complete" "$CONFIG_ONLY_OUTPUT"
assert_eq "config-only writes provider name" "Test API Key" "$(jq -r '.provider."test-api-key".name // "__missing__"' "$CONFIG_FILE")"
assert_eq "API-key provider gets no plugin entry" "0" "$(jq -r '.plugins | length' "$CONFIG_FILE")"
if [ -f "$AUTH_FILE" ]; then
    echo "[FAIL] config-only should not create auth file"
    fail=$((fail + 1))
else
    echo "[PASS] config-only leaves auth file absent"
    pass=$((pass + 1))
fi

# --sync calls the gateway sync endpoint.
SYNC_RC=0
SYNC_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --sync 2>&1) || SYNC_RC=$?
assert_eq "sync setup exits 0" "0" "$SYNC_RC"
assert_contains "sync setup called gateway sync" "POST /gateway/providers/sync" "$(cat "$LOG_FILE")"

# --no-prompt API-key auth fails closed.
NO_PROMPT_RC=0
NO_PROMPT_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --require-auth \
    --no-prompt 2>&1) || NO_PROMPT_RC=$?
if [ "$NO_PROMPT_RC" -eq 0 ]; then
    echo "[FAIL] --no-prompt API key should fail"
    fail=$((fail + 1))
else
    assert_contains "no-prompt reports required key" "requires a key but --no-prompt is set" "$NO_PROMPT_OUTPUT"
fi

# API-key auth writes an OC2 auth entry with mode 600.
API_RC=0
API_OUTPUT=$(printf 'test-oc2-key\n' | timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --require-auth 2>&1) || API_RC=$?
assert_eq "api-key auth exits 0" "0" "$API_RC"
assert_eq "api-key auth type" "api" "$(jq -r '."test-api-key".type // "__missing__"' "$AUTH_FILE")"
assert_eq "api-key auth key" "test-oc2-key" "$(jq -r '."test-api-key".key // "__missing__"' "$AUTH_FILE")"
assert_eq "api-key auth file mode" "600" "$(stat -c '%a' "$AUTH_FILE")"

# Device OAuth writes the V2 oauth credential record.
OAUTH_RC=0
OAUTH_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-oauth \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --require-auth \
    --no-browser \
    --device-timeout 5 2>&1) || OAUTH_RC=$?
assert_eq "device oauth exits 0" "0" "$OAUTH_RC"
assert_eq "device oauth credential type" "oauth" "$(jq -r '."test-oauth".type // "__missing__"' "$AUTH_FILE")"
assert_eq "device oauth methodID" "test-headless" "$(jq -r '."test-oauth".methodID // "__missing__"' "$AUTH_FILE")"
assert_eq "device oauth access token" "test-access-token" "$(jq -r '."test-oauth".access // "__missing__"' "$AUTH_FILE")"
assert_eq "device oauth expires is numeric" "number" "$(jq -r '."test-oauth".expires | type' "$AUTH_FILE")"

# Browser-only OAuth defers to native OC2 auth and writes no credential.
BROWSER_RC=0
BROWSER_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-browser-only \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --require-auth \
    --no-browser 2>&1) || BROWSER_RC=$?
assert_eq "browser-only exits 0" "0" "$BROWSER_RC"
assert_contains "browser-only reports native next step" "oc2 auth login" "$BROWSER_OUTPUT"
assert_eq "browser-only writes no auth entry" "null" "$(jq -r '."test-browser-only" // null' "$AUTH_FILE")"

# Route-less client_oauth writes config/plugin and no credential.
CLIENT_RC=0
CLIENT_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-client-oauth \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --require-auth 2>&1) || CLIENT_RC=$?
assert_eq "client_oauth exits 0" "0" "$CLIENT_RC"
assert_contains "client_oauth reports native next step" "client_oauth" "$CLIENT_OUTPUT"
assert_eq "client_oauth writes no auth entry" "null" "$(jq -r '."test-client-oauth" // null' "$AUTH_FILE")"
assert_eq "client_oauth writes installed plugin path" "$OC2_HOME/config/opencode/plugins/gateway-auth" "$(jq -r '.plugins[] | select(.options.provider == "test-client-oauth") | .package' "$CONFIG_FILE")"
assert_eq "client_oauth plugin option provider" "test-client-oauth" "$(jq -r '.plugins[] | select(.options.provider == "test-client-oauth") | .options.provider' "$CONFIG_FILE")"
assert_eq "client_oauth plugin gateway from metadata" "http://gateway" "$(jq -r '.plugins[] | select(.options.provider == "test-client-oauth") | .options.gateway' "$CONFIG_FILE")"

# --all installs every discovered provider.
ALL_HOME="$TMPDIR/oc2-all"
make_oc2_home "$ALL_HOME"
ALL_RC=0
ALL_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --all \
    --gateway "$GATEWAY" \
    --oc2-home "$ALL_HOME" 2>&1) || ALL_RC=$?
assert_eq "--all exits 0" "0" "$ALL_RC"
assert_eq "--all installs four providers" "4" "$(jq -r '.provider | keys | length' "$ALL_HOME/config/opencode/opencode.jsonc")"
assert_eq "--all writes plugin entries only for providers with auth methods" "test-client-oauth,test-grok-client-oauth,test-oauth" "$(jq -r '[.plugins[].options.provider] | sort | join(",")' "$ALL_HOME/config/opencode/opencode.jsonc")"

# Non-empty sibling config is rejected unless explicit config path is given.
SIB_HOME="$TMPDIR/oc2-sibling"
make_oc2_home "$SIB_HOME"
mkdir -p "$SIB_HOME/config/opencode"
printf '{"provider":{"stale":{}}}\n' > "$SIB_HOME/config/opencode/opencode.json"
SIB_RC=0
SIB_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$SIB_HOME" 2>&1) || SIB_RC=$?
if [ "$SIB_RC" -eq 0 ]; then
    echo "[FAIL] sibling conflict should fail"
    fail=$((fail + 1))
else
    assert_contains "sibling conflict reports guard" "non-empty sibling config" "$SIB_OUTPUT"
fi
if [ -f "$SIB_HOME/config/opencode/opencode.jsonc" ]; then
    echo "[FAIL] sibling conflict must not write config"
    fail=$((fail + 1))
else
    echo "[PASS] sibling conflict leaves config absent"
    pass=$((pass + 1))
fi
EXPLICIT_RC=0
EXPLICIT_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$SIB_HOME" \
    --config-file "$SIB_HOME/config/opencode/opencode.jsonc" 2>&1) || EXPLICIT_RC=$?
assert_eq "explicit config path bypasses sibling guard" "0" "$EXPLICIT_RC"

# Explicit auth-file outside OC2_HOME is rejected.
V1_RC=0
V1_OUTPUT=$(timeout 30 bash "$CLIENT_SCRIPT" \
    --provider-id test-api-key \
    --gateway "$GATEWAY" \
    --oc2-home "$OC2_HOME" \
    --auth-file "$HOME/.local/share/opencode/auth.json" 2>&1) || V1_RC=$?
if [ "$V1_RC" -eq 0 ]; then
    echo "[FAIL] V1 auth path should fail"
    fail=$((fail + 1))
else
    assert_contains "V1 auth path rejected" "must not target V1 path" "$V1_OUTPUT"
fi

summary
