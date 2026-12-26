#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
if [[ ! -f "$REPO_ROOT/res/scripts/access/opencode2-provider-login.sh" ]]; then
    REPO_ROOT="$(pwd)"
fi
if [[ ! -f "$REPO_ROOT/res/scripts/access/opencode2-provider-login.sh" ]]; then
    echo "ERROR: cannot locate repo root" >&2
    exit 1
fi

GATEWAY="${WORKSPACE_GATEWAY_URL:-http://localhost:9080}"
OC2_HOME_ARG=""
OC2_HOME="${OC2_HOME:-${HOME}/.opencode2}"
PROVIDER_ID=""
ALL=0
REQUIRE_AUTH=0
NO_PROMPT=0
NO_BROWSER=0
SYNC=0
CONFIG_FILE=""
CONFIG_FILE_EXPLICIT=0
AUTH_FILE=""
SESSION="oc2-$(date +%s)"
DEVICE_TIMEOUT=900

value_or_die() {
    if [[ $# -lt 2 ]]; then
        echo "ERROR: $1 requires a value" >&2
        exit 2
    fi
}

usage() {
    printf '%s\n' \
        "Usage: opencode2-provider-login.sh (--provider-id ID | --all) [options]" \
        "  --provider-id ID       Configure one gateway provider" \
        "  --all                  Configure all providers from /gateway/providers" \
        "  --gateway URL          Gateway base URL (default: ${WORKSPACE_GATEWAY_URL:-http://localhost:9080})" \
        "  --oc2-home PATH        OC2 root (default: OC2_HOME or ~/.opencode2)" \
        "  --sync                 POST /gateway/providers/sync before setup" \
        "  --require-auth         Prompt for keys / run device OAuth" \
        "  --no-prompt            Fail if an API or virtual key is required" \
        "  --session ID           OAuth session label" \
        "  --config-file PATH     OC2 config path (default: OC2_HOME/config/opencode/opencode.jsonc)" \
        "  --auth-file PATH       OC2 auth path (default: OC2_HOME/data/opencode/auth.json)" \
        "  --no-browser           Do not open the browser for device OAuth" \
        "  --device-timeout SEC   OAuth polling timeout in seconds (default: 900)"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --provider-id) value_or_die "$@"; PROVIDER_ID="$2"; shift 2 ;;
        --all) ALL=1; shift ;;
        --gateway) value_or_die "$@"; GATEWAY="$2"; shift 2 ;;
        --oc2-home) value_or_die "$@"; OC2_HOME_ARG="$2"; shift 2 ;;
        --require-auth) REQUIRE_AUTH=1; shift ;;
        --no-prompt) NO_PROMPT=1; shift ;;
        --no-browser) NO_BROWSER=1; shift ;;
        --sync) SYNC=1; shift ;;
        --session) value_or_die "$@"; SESSION="$2"; shift 2 ;;
        --config-file) value_or_die "$@"; CONFIG_FILE="$2"; CONFIG_FILE_EXPLICIT=1; shift 2 ;;
        --auth-file) value_or_die "$@"; AUTH_FILE="$2"; shift 2 ;;
        --device-timeout) value_or_die "$@"; DEVICE_TIMEOUT="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$ALL" -eq 0 && -z "$PROVIDER_ID" ]]; then
    echo "ERROR: --provider-id is required (or use --all)" >&2
    usage >&2
    exit 2
fi
if [[ "$ALL" -eq 1 && -n "$PROVIDER_ID" ]]; then
    echo "ERROR: --all and --provider-id are mutually exclusive" >&2
    exit 2
fi
if [[ -n "$OC2_HOME_ARG" ]]; then
    OC2_HOME="$OC2_HOME_ARG"
fi
OC2_HOME="$(readlink -m "$OC2_HOME")"
if [[ -z "$CONFIG_FILE" ]]; then
    CONFIG_FILE="${OC2_HOME}/config/opencode/opencode.jsonc"
fi
if [[ -z "$AUTH_FILE" ]]; then
    AUTH_FILE="${OC2_HOME}/data/opencode/auth.json"
fi
AUTH_FILE="$(readlink -m "$AUTH_FILE")"

GATEWAY="${GATEWAY%/}"
if ! [[ "$GATEWAY" =~ ^https?:// ]]; then
    echo "ERROR: --gateway must be an http(s) URL (got: $GATEWAY)" >&2
    exit 1
fi
if ! [[ "$DEVICE_TIMEOUT" =~ ^[0-9]+$ ]] || [[ "$DEVICE_TIMEOUT" -le 0 ]]; then
    echo "ERROR: --device-timeout must be a positive integer (got: $DEVICE_TIMEOUT)" >&2
    exit 1
fi

for dep in node curl jq; do
    if ! dep_path="$(command -v "$dep")"; then
        echo "ERROR: required tool not found: $dep" >&2
        exit 1
    fi
done

for v1 in "$HOME/.config/opencode" "$HOME/.local/share/opencode" "$HOME/.local/state/opencode" "$HOME/.cache/opencode"; do
    v1_real="$(readlink -m "$v1")"
    if [[ "$AUTH_FILE" == "$v1_real" || "$AUTH_FILE" == "$v1_real"/* ]]; then
        echo "ERROR: OC2 auth file must not target V1 path ${v1_real}: ${AUTH_FILE}" >&2
        exit 1
    fi
done
if [[ "$AUTH_FILE" != "$OC2_HOME" && "$AUTH_FILE" != "$OC2_HOME"/* ]]; then
    echo "ERROR: OC2 auth file must stay under OC2_HOME ${OC2_HOME}: ${AUTH_FILE}" >&2
    exit 1
fi

NODE_BIN="$(command -v node)"

curl_json() {
    local url="$1"
    shift
    curl -sS --connect-timeout 5 --max-time 15 "$url" "$@"
}

prompt_for_key() {
    local prompt="$1"
    local key
    read -rsp "$prompt" key >&2
    printf '\n' >&2
    printf '%s' "$key"
}

write_auth_record() {
    local id="$1"
    local record="$2"
    mkdir -p "$(dirname "$AUTH_FILE")"
    chmod 700 "$(dirname "$AUTH_FILE")"
    local existing='{}'
    if [[ -f "$AUTH_FILE" ]]; then
        existing="$(cat "$AUTH_FILE")"
        local checked
        if ! checked="$(jq -e . <<< "$existing")"; then
            echo "ERROR: auth file is not valid JSON: $AUTH_FILE" >&2
            return 1
        fi
    fi
    local temp
    temp="$(mktemp "$(dirname "$AUTH_FILE")/.auth.XXXXXX")"
    if ! jq --arg id "$id" --argjson record "$record" '.[$id] = $record' <<< "$existing" > "$temp"; then
        rm -f "$temp"
        echo "ERROR: failed to merge auth entry for ${id} into $AUTH_FILE" >&2
        return 1
    fi
    if [[ ! -s "$temp" ]]; then
        rm -f "$temp"
        echo "ERROR: failed to write auth entry for ${id}" >&2
        return 1
    fi
    mv "$temp" "$AUTH_FILE"
    chmod 600 "$AUTH_FILE"
}

run_device_auth() {
    local provider="$1"
    local method_id="$2"
    local route="$3"
    if [[ -z "$route" ]]; then
        echo "ERROR: provider ${provider} method ${method_id} has no device route" >&2
        return 1
    fi
    echo "Starting OAuth device flow for ${provider} (${method_id}) via ${route}"
    local device_resp
    if ! device_resp="$(curl_json -X POST "${GATEWAY}${route}/device?session=${SESSION}" -H "Accept: application/json")"; then
        echo "ERROR: device flow request failed for ${provider} via ${route}/device" >&2
        return 1
    fi
    local user_code device_code verification_uri interval expires_in
    user_code="$(jq -r '.user_code // empty' <<< "$device_resp")"
    device_code="$(jq -r '.device_code // empty' <<< "$device_resp")"
    verification_uri="$(jq -r '.verification_uri_complete // .verification_uri // empty' <<< "$device_resp")"
    interval="$(jq -r '.interval // 5' <<< "$device_resp")"
    expires_in="$(jq -r '.expires_in // 900' <<< "$device_resp")"
    if [[ -z "$user_code" || -z "$device_code" ]]; then
        echo "ERROR: invalid device response for ${provider} method ${method_id} via ${route}/device" >&2
        return 1
    fi
    if ! [[ "$interval" =~ ^[0-9]+$ ]]; then
        interval=5
    fi
    if ! [[ "$expires_in" =~ ^[0-9]+$ ]]; then
        expires_in=900
    fi
    printf 'User code: %s\nVerification URL: %s\n' "$user_code" "$verification_uri"
    if [[ "$NO_BROWSER" -eq 0 && -n "$verification_uri" ]]; then
        if command -v xdg-open 1>&2; then
            if ! xdg-open "$verification_uri" 1>&2; then
                echo "WARN: xdg-open failed; open the URL above by hand" >&2
            fi
        elif command -v open 1>&2; then
            if ! open "$verification_uri" 1>&2; then
                echo "WARN: open failed; open the URL above by hand" >&2
            fi
        fi
    fi
    local poll_interval="$interval"
    local start_time now deadline poll_resp access refresh poll_error
    start_time="$(date +%s)"
    deadline=$((start_time + DEVICE_TIMEOUT))
    while true; do
        now="$(date +%s)"
        if [[ "$now" -ge "$deadline" ]]; then
            echo "ERROR: device code expired locally after ${DEVICE_TIMEOUT}s for ${provider} method ${method_id}" >&2
            return 1
        fi
        if ! poll_resp="$(curl_json -X POST "${GATEWAY}${route}/device/poll" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json" \
            -d "$(jq -n --arg code "$device_code" '{device_code:$code}')")"; then
            echo "ERROR: poll request failed for ${provider} method ${method_id} via ${route}/device/poll" >&2
            return 1
        fi
        access="$(jq -r '.access_token // empty' <<< "$poll_resp")"
        if [[ -n "$access" ]]; then
            refresh="$(jq -r '.refresh_token // empty' <<< "$poll_resp")"
            expires_in="$(jq -r '.expires_in // 3600' <<< "$poll_resp")"
            if ! [[ "$expires_in" =~ ^[0-9]+$ ]]; then
                expires_in=3600
            fi
            local expires_ms record
            expires_ms="$(jq -n --argjson exp "$expires_in" '((now * 1000) | floor) + ($exp * 1000)')"
            record="$(jq -n --arg methodID "$method_id" --arg access "$access" --arg refresh "$refresh" --argjson expires "$expires_ms" '{type:"oauth", methodID:$methodID, access:$access, refresh:$refresh, expires:$expires}')"
            write_auth_record "$provider" "$record"
            return 0
        fi
        poll_error="$(jq -r '.error_code // .error // empty' <<< "$poll_resp")"
        case "$poll_error" in
            authorization_pending)
                echo "  waiting for authorization..." ;;
            slow_down)
                echo "  gateway requested slow_down; adding 5s"
                poll_interval=$((poll_interval + 5)) ;;
            expired_token)
                echo "ERROR: device code expired for ${provider} method ${method_id} via ${route}/device/poll" >&2
                return 1 ;;
            access_denied|authorization_denied)
                echo "ERROR: authorization denied for ${provider} method ${method_id} via ${route}/device/poll" >&2
                return 1 ;;
            "")
                echo "ERROR: unexpected poll response for ${provider} method ${method_id} via ${route}/device/poll" >&2
                return 1 ;;
            *)
                echo "ERROR: poll failed for ${provider} method ${method_id} via ${route}/device/poll: ${poll_error}" >&2
                return 1 ;;
        esac
        sleep "$poll_interval"
    done
}

process_provider_auth() {
    local provider="$1"
    local detail
    if ! detail="$(curl_json "${GATEWAY}/gateway/providers/${provider}/opencode" -H "Accept: application/json")"; then
        echo "ERROR: failed to fetch metadata for ${provider}" >&2
        return 1
    fi
    local checked
    if ! checked="$(jq -e '.provider and .oc2 and (.oc2.config_version == 2)' <<< "$detail")"; then
        echo "ERROR: invalid provider metadata for ${provider}" >&2
        return 1
    fi
    local auth_type device_method_id device_method_route client_oauth_count
    auth_type="$(jq -r '.auth_type // "none"' <<< "$detail")"
    device_method_id="$(jq -r '[.auth_methods // [] | .[] | select(.flow == "device_authorization")][0].id // empty' <<< "$detail")"
    device_method_route="$(jq -r '[.auth_methods // [] | .[] | select(.flow == "device_authorization")][0].route // empty' <<< "$detail")"
    client_oauth_count="$(jq -r '[.auth_methods // [] | .[] | select(.flow == "client_oauth")] | length' <<< "$detail")"
    case "$auth_type" in
        api_key|virtual_key)
            if [[ "$NO_PROMPT" -eq 1 ]]; then
                echo "ERROR: provider ${provider} requires a key but --no-prompt is set" >&2
                return 1
            fi
            local name key record
            name="$(jq -r '.provider.name // .provider_id // empty' <<< "$detail")"
            key="$(prompt_for_key "Enter API key for ${name}: ")"
            if [[ -z "$key" ]]; then
                echo "ERROR: API key is required for ${provider}" >&2
                return 1
            fi
            record="$(jq -n --arg key "$key" '{type:"api", key:$key}')"
            write_auth_record "$provider" "$record"
            ;;
        oauth)
            if [[ -n "$device_method_id" && -n "$device_method_route" ]]; then
                run_device_auth "$provider" "$device_method_id" "$device_method_route"
            else
                echo "INFO: provider ${provider} has no headless device method; run: oc2 auth login"
            fi
            ;;
        none|passthrough)
            if [[ "$client_oauth_count" -gt 0 ]]; then
                echo "INFO: provider ${provider} uses client_oauth; run: oc2 auth login"
            else
                echo "No authentication required for ${provider}."
            fi
            ;;
        *)
            echo "ERROR: provider ${provider} has unsupported auth_type: ${auth_type}" >&2
            return 1
            ;;
    esac
}

GEN_CMD=("$NODE_BIN" "${REPO_ROOT}/res/scripts/access/oc2-provider-config.mjs" --gateway "$GATEWAY" --oc2-home "$OC2_HOME")
if [[ "$ALL" -eq 1 ]]; then
    GEN_CMD+=(--all)
else
    GEN_CMD+=(--provider-id "$PROVIDER_ID")
fi
if [[ "$SYNC" -eq 1 ]]; then
    GEN_CMD+=(--sync)
fi
if [[ "$CONFIG_FILE_EXPLICIT" -eq 1 ]]; then
    GEN_CMD+=(--config-file "$CONFIG_FILE")
fi

GEN_OUTPUT=""
if ! GEN_OUTPUT="$("${GEN_CMD[@]}")"; then
    echo "ERROR: OC2 config generation failed" >&2
    exit 1
fi
printf '%s\n' "$GEN_OUTPUT"
PROVIDER_IDS="$(jq -r '.providers[]' <<< "$GEN_OUTPUT")"

if [[ "$REQUIRE_AUTH" -eq 1 ]]; then
    for provider in $PROVIDER_IDS; do
        process_provider_auth "$provider"
    done
else
    echo "Config-only setup complete. Run with --require-auth to configure credentials."
fi

echo ""
echo "=== OC2 setup complete ==="
echo "  Config: ${CONFIG_FILE}"
echo "  Auth:   ${AUTH_FILE}"
