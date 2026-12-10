#!/bin/bash
set -euo pipefail

# opencode-provider-login.sh
# Generic thin client for setting up an OpenCode provider from WORKSPACE-GATEWAY.
#
# Fetches the provider block from the gateway's provider-sync service, performs
# provider-specific authentication, writes the provider into the user's
# OpenCode config and auth files, and registers the gateway auth plugin for
# OAuth providers so browser/device flows appear in the OpenCode /connect UI.
#
# Usage:
#   bash res/scripts/access/opencode-provider-login.sh --provider-id workspace-gw-kimi-device-oauth
#   make setup-providers   # installs ALL providers (see --all below)
#
# Options:
#   --provider-id ID       Provider ID (required unless --all).
#   --all                  Install every provider from /gateway/providers
#                          (config blocks only; auth skipped unless --require-auth).
#   --require-auth         Prompt for keys / run OAuth instead of skipping auth.
#   --gateway URL        Gateway base URL (default: http://localhost:9080).
#   --session ID          OAuth session label (default: opencode-<timestamp>).
#   --config-file PATH    OpenCode config path (default: $OPENCODE_CONFIG_DIR/opencode.jsonc).
#   --auth-file PATH      OpenCode auth path (default: ~/.local/share/opencode/auth.json).
#   --user-agent UA       User-Agent sent on all requests (default: workspace-gateway-login/0.1).
#   --no-browser          Do not open the browser for OAuth.
#   --no-clipboard        Do not copy OAuth values to the system clipboard.
#   --no-prompt           Do not prompt for API keys (fail if needed).
#   --device-timeout SEC  OAuth polling timeout in seconds (default: 900).
#   --help                Show this help.
#
# Auth plugin: for OAuth providers this run registers the gateway-owned
# OpenCode auth plugin (res/opencode-plugin/workspace-gateway-auth.ts) in the
# config "plugin" array, idempotently and per provider.

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
  /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
#When invoked through a /proc file descriptor the derived root is bogus;
#make always runs recipes from the repo root, so use cwd instead.
if [ ! -f "$REPO_ROOT/res/scripts/access/opencode-provider-login.sh" ]; then
  REPO_ROOT="$(pwd)"
fi
if [ ! -f "$REPO_ROOT/res/scripts/access/opencode-provider-login.sh" ]; then
  echo "ERROR: cannot locate repo root (invoked as $_SELF, cwd $(pwd))" >&2
  exit 1
fi

GATEWAY="http://localhost:9080"
PROVIDER_ID=""
ALL=0
REQUIRE_AUTH=0
FORWARD_ARGS=()
SESSION="opencode-$(date +%s)"
# Canonical OpenCode config: one opencode.jsonc per config dir. OpenCode
# deep-merges every config.json/opencode.json/opencode.jsonc in the config
# directory (packages/opencode/src/config/config.ts loadGlobal), so a stale
# sibling unions its providers/models into the generated file. The
# login script only ever writes opencode.jsonc and refuses to run when a
# conflicting sibling exists (see the single-file guard below).
OPENCODE_CONFIG_DIR_RESOLVED="${OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}"
CONFIG_FILE="${OPENCODE_CONFIG_DIR_RESOLVED}/opencode.jsonc"
CONFIG_FILE_EXPLICIT=0
AUTH_FILE="${HOME}/.local/share/opencode/auth.json"
USER_AGENT="workspace-gateway-login/0.1"
NO_BROWSER=0
NO_CLIPBOARD=0
NO_PROMPT=0
DEVICE_TIMEOUT=900

usage() {
  sed -n '2,29p' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --provider-id)    PROVIDER_ID="$2"; shift 2 ;;
    --all)            ALL=1; shift ;;
    --require-auth)   REQUIRE_AUTH=1; FORWARD_ARGS+=("--require-auth"); shift ;;
    --gateway)        GATEWAY="$2"; FORWARD_ARGS+=("--gateway" "$2"); shift 2 ;;
    --session)        SESSION="$2"; shift 2 ;;
    --config-file)    CONFIG_FILE="$2"; CONFIG_FILE_EXPLICIT=1; FORWARD_ARGS+=("--config-file" "$2"); shift 2 ;;
    --auth-file)      AUTH_FILE="$2"; FORWARD_ARGS+=("--auth-file" "$2"); shift 2 ;;
    --user-agent)     USER_AGENT="$2"; FORWARD_ARGS+=("--user-agent" "$2"); shift 2 ;;
    --no-browser)     NO_BROWSER=1; FORWARD_ARGS+=("--no-browser"); shift ;;
    --no-clipboard)   NO_CLIPBOARD=1; FORWARD_ARGS+=("--no-clipboard"); shift ;;
    --no-prompt)      NO_PROMPT=1; shift ;;
    --device-timeout) DEVICE_TIMEOUT="$2"; FORWARD_ARGS+=("--device-timeout" "$2"); shift 2 ;;
    --help)           usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ "$ALL" -eq 0 ] && [ -z "$PROVIDER_ID" ]; then
  echo "ERROR: --provider-id is required (or use --all)" >&2
  usage >&2
  exit 1
fi

GATEWAY="${GATEWAY%/}"

if ! [[ "$GATEWAY" =~ ^https?:// ]]; then
  echo "ERROR: --gateway must be an http(s) URL (got: $GATEWAY)" >&2
  exit 1
fi

if ! [[ "$DEVICE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$DEVICE_TIMEOUT" -le 0 ]; then
  echo "ERROR: --device-timeout must be a positive integer (got: $DEVICE_TIMEOUT)" >&2
  exit 1
fi

for dep in curl jq; do
  if ! command -v "$dep" 1>&2; then
    echo "ERROR: required tool not found: $dep" >&2
    exit 1
  fi
done

# --- Single-file guard ---
# A stale sibling makes OpenCode's deep merge duplicate providers/models. Fail
# closed instead of writing a second config that will be merged at runtime.
if [ "$CONFIG_FILE_EXPLICIT" -eq 0 ]; then
  for _sibling in config.json opencode.json; do
    _sibling_path="$(dirname "$CONFIG_FILE")/$_sibling"
    if [ -s "$_sibling_path" ]; then
      echo "ERROR: conflicting OpenCode config exists: $_sibling_path" >&2
      echo "OpenCode merges it with $CONFIG_FILE, duplicating providers/models." >&2
      echo "Remove the stale file, then re-run:" >&2
      echo "  rm -f \"$_sibling_path\"" >&2
      exit 1
    fi
  done
fi

# --- --all: install every provider, one recursive run each ---
if [ "$ALL" -eq 1 ]; then
  PROVIDER_LIST=$(curl -sS -A "$USER_AGENT" --connect-timeout 5 --max-time 15 \
    "${GATEWAY}/gateway/providers" | jq -r 'if type == "array" then .[].id else empty end')
  if [ -z "$PROVIDER_LIST" ]; then
    echo "ERROR: no providers returned by ${GATEWAY}/gateway/providers" >&2
    exit 1
  fi
  FAILURES=0
  for _pid in $PROVIDER_LIST; do
    echo ""
    echo "=== Installing provider: ${_pid} ==="
    if ! bash "$0" --provider-id "$_pid" ${FORWARD_ARGS[@]+"${FORWARD_ARGS[@]}"}; then
      echo "WARN: install failed for ${_pid}; continuing with remaining providers" >&2
      FAILURES=$((FAILURES + 1))
    fi
  done
  echo ""
  if [ "$FAILURES" -gt 0 ]; then
    echo "Done with ${FAILURES} failure(s)."
    exit 1
  fi
  echo "All providers installed."
  exit 0
fi

TMPDIR=""
cleanup() {
  if [ -n "$TMPDIR" ] && [ -d "$TMPDIR" ]; then
    rm -rf "$TMPDIR"
  fi
}
trap cleanup EXIT
TMPDIR="$(mktemp -d)"
chmod 755 "$TMPDIR"

curl_json() {
  local url="$1"
  shift
  curl -sS -A "$USER_AGENT" --connect-timeout 5 --max-time 15 "$url" "$@"
}

# Shared helpers (JSONC stripping, auth-plugin registration).
source "$REPO_ROOT/res/scripts/access/opencode-client-lib.sh" || exit 1

read_config_json() {
  local path="$1"
  if [ ! -f "$path" ]; then
    echo '{"provider":{}}'
    return 0
  fi
  local raw
  raw=$(cat "$path")
  # If plain JSON, jq will parse it; if JSONC, strip comments first.
  if _valid_json=$(jq -e . <<< "$raw"); then
    echo "$raw"
  else
    strip_jsonc_comments "$raw"
  fi
}

prompt_for_key() {
  local prompt="$1"
  local key
  read -rsp "$prompt" key >&2
  echo "" >&2
  echo "$key"
}

copy_to_clipboard() {
  local value="$1"
  local clipboard
  if clipboard=$(command -v wl-copy); then
    printf '%s' "$value" | timeout 3 "$clipboard"
  elif clipboard=$(command -v xclip); then
    printf '%s' "$value" | timeout 3 "$clipboard" -selection clipboard
  elif clipboard=$(command -v xsel); then
    printf '%s' "$value" | timeout 3 "$clipboard" --clipboard --input
  elif clipboard=$(command -v pbcopy); then
    printf '%s' "$value" | timeout 3 "$clipboard"
  elif clipboard=$(command -v clip.exe); then
    printf '%s' "$value" | timeout 3 "$clipboard"
  else
    return 1
  fi
}

# --- Fetch provider config from gateway ---
echo "=== OpenCode Provider Login ==="
echo "  Provider:       $PROVIDER_ID"
echo "  Gateway:        $GATEWAY"
echo "  Session:        $SESSION"
echo "  Config:         $CONFIG_FILE"
echo "  Auth file:      $AUTH_FILE"
echo ""

OPENCODE_RESP=$(curl_json "${GATEWAY}/gateway/providers/${PROVIDER_ID}/opencode" -H "Accept: application/json")
if ! _provider=$(echo "$OPENCODE_RESP" | jq -e '.provider'); then
  echo "ERROR: gateway returned an invalid provider response:" >&2
  echo "$OPENCODE_RESP" | jq . >&2
  exit 1
fi

AUTH_TYPE=$(echo "$OPENCODE_RESP" | jq -r '.auth_type // "none"')
AUTH_ROUTE=$(echo "$OPENCODE_RESP" | jq -r '.auth_route // empty')
PROVIDER_NAME=$(echo "$OPENCODE_RESP" | jq -r '.provider.name // empty')

# Select the headless device method explicitly from auth_method metadata;
# never infer the flow from auth_type alone. Only needed when running auth.
if [ "$AUTH_TYPE" = "oauth" ] && [ "$REQUIRE_AUTH" -eq 1 ]; then
  DEVICE_METHOD_ROUTE=$(echo "$OPENCODE_RESP" | jq -r \
    '[.auth_methods // [] | .[] | select(.flow == "device_authorization")][0].route // empty')
  if [ -n "$DEVICE_METHOD_ROUTE" ]; then
    AUTH_ROUTE="$DEVICE_METHOD_ROUTE"
  else
    NON_DEVICE_METHODS=$(echo "$OPENCODE_RESP" | jq -r \
      '[.auth_methods // [] | .[] | select(.flow != "device_authorization")] | length')
    if [ -z "$AUTH_ROUTE" ] || [ "$NON_DEVICE_METHODS" -gt 0 ]; then
      echo "ERROR: provider offers no headless device method; use the gateway OpenCode auth plugin for browser flows" >&2
      exit 1
    fi
  fi
fi

echo "Provider: $PROVIDER_NAME"
echo "Auth type: $AUTH_TYPE"
echo ""

ACCESS_TOKEN=""
USER_KEY=""

# --- Provider-specific authentication (skipped by default; --require-auth to run) ---
if [ "$AUTH_TYPE" = "oauth" ]; then
  if [ "$REQUIRE_AUTH" -ne 1 ]; then
    echo "Skipping OAuth for ${PROVIDER_ID} (config-only install)."
    echo "  Authenticate later: bash ${REPO_ROOT}/res/scripts/access/opencode-provider-login.sh --provider-id ${PROVIDER_ID} --require-auth"
    echo ""
  elif [ -z "$AUTH_ROUTE" ]; then
    echo "ERROR: provider response missing auth_route for OAuth provider" >&2
    exit 1
  else

  echo "Starting OAuth device flow..."
  DEVICE_RESP=$(curl_json -X POST "${GATEWAY}${AUTH_ROUTE}/device?session=${SESSION}" -H "Accept: application/json") || {
    echo "ERROR: device flow request failed" >&2
    exit 1
  }

  USER_CODE=$(echo "$DEVICE_RESP" | jq -r '.user_code // empty')
  DEVICE_CODE=$(echo "$DEVICE_RESP" | jq -r '.device_code // empty')
  VERIFICATION_URI_COMPLETE=$(echo "$DEVICE_RESP" | jq -r '.verification_uri_complete // empty')
  INTERVAL=$(echo "$DEVICE_RESP" | jq -r '.interval // 5')
  EXPIRES_IN=$(echo "$DEVICE_RESP" | jq -r '.expires_in // 900')

  if [ -z "$USER_CODE" ] || [ -z "$DEVICE_CODE" ]; then
    echo "ERROR: gateway returned an invalid device response:" >&2
    echo "$DEVICE_RESP" | jq . >&2
    exit 1
  fi

  echo "User code: $USER_CODE"
  echo "Verification URL: $VERIFICATION_URI_COMPLETE"
  if [ "$NO_CLIPBOARD" -eq 1 ]; then
    echo "Clipboard disabled; copy the code manually."
  elif copy_to_clipboard "$USER_CODE"; then
    echo "User code copied to clipboard."
  elif copy_to_clipboard "$VERIFICATION_URI_COMPLETE"; then
    echo "Verification URL copied to clipboard."
  else
    echo "Clipboard utility unavailable; copy the code manually."
  fi
  echo ""

  if [ "$NO_BROWSER" -eq 0 ]; then
    if command -v xdg-open 1>&2; then
      if ! xdg-open "$VERIFICATION_URI_COMPLETE" 1>&2; then
        echo "WARN: xdg-open failed, continuing" >&2
      fi
    elif command -v gnome-open 1>&2; then
      if ! gnome-open "$VERIFICATION_URI_COMPLETE" 1>&2; then
        echo "WARN: gnome-open failed, continuing" >&2
      fi
    elif command -v kde-open 1>&2; then
      if ! kde-open "$VERIFICATION_URI_COMPLETE" 1>&2; then
        echo "WARN: kde-open failed, continuing" >&2
      fi
    elif command -v open 1>&2; then
      if ! open "$VERIFICATION_URI_COMPLETE" 1>&2; then
        echo "WARN: open failed, continuing" >&2
      fi
    fi
  fi

  echo "Polling for authorization..."
  POLL_INTERVAL=$INTERVAL
  START_TIME=$(date +%s)
  DEADLINE=$((START_TIME + DEVICE_TIMEOUT))

  while true; do
    NOW=$(date +%s)
    if [ "$NOW" -ge "$DEADLINE" ]; then
      echo "ERROR: device code expired locally after ${DEVICE_TIMEOUT}s" >&2
      exit 1
    fi

    POLL_RESP=$(curl_json -X POST "${GATEWAY}${AUTH_ROUTE}/device/poll" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json" \
      -d "{\"device_code\":\"${DEVICE_CODE}\"}") || {
      echo "ERROR: poll request failed" >&2
      exit 1
    }

    ACCESS_TOKEN=$(echo "$POLL_RESP" | jq -r '.access_token // empty')
    if [ -n "$ACCESS_TOKEN" ]; then
      break
    fi

    ERROR_CODE=$(echo "$POLL_RESP" | jq -r '.error_code // .error // empty')
    case "$ERROR_CODE" in
      authorization_pending)
        echo "  waiting for authorization..."
        ;;
      slow_down)
        echo "  gateway asked to slow down; adding 5s..."
        POLL_INTERVAL=$((POLL_INTERVAL + 5))
        ;;
      expired_token)
        echo "ERROR: device code expired" >&2
        exit 1
        ;;
      access_denied)
        echo "ERROR: authorization denied" >&2
        exit 1
        ;;
      "")
        echo "ERROR: unexpected poll response:" >&2
        echo "$POLL_RESP" | jq . >&2
        exit 1
        ;;
      *)
        echo "ERROR: poll failed: $ERROR_CODE" >&2
        echo "$POLL_RESP" | jq . >&2
        exit 1
        ;;
    esac

    sleep "$POLL_INTERVAL"
  done

  echo ""
  echo "OAuth authorization complete."
  echo ""
  fi

elif [ "$AUTH_TYPE" = "api_key" ] || [ "$AUTH_TYPE" = "virtual_key" ]; then
  if [ "$REQUIRE_AUTH" -ne 1 ]; then
    echo "Skipping API key for ${PROVIDER_ID} (config-only install)."
    echo "  Add key later: bash ${REPO_ROOT}/res/scripts/access/opencode-provider-login.sh --provider-id ${PROVIDER_ID} --require-auth"
    echo ""
  elif [ "$NO_PROMPT" -eq 1 ]; then
    echo "ERROR: provider requires an API key but --no-prompt is set" >&2
    exit 1
  else
    USER_KEY=$(prompt_for_key "Enter API key for ${PROVIDER_NAME}: ")
    if [ -z "$USER_KEY" ]; then
      echo "ERROR: API key is required" >&2
      exit 1
    fi
  fi

elif [ "$AUTH_TYPE" = "none" ] || [ "$AUTH_TYPE" = "passthrough" ]; then
  echo "No authentication required for this provider."
  echo ""
else
  echo "ERROR: unsupported auth_type: $AUTH_TYPE" >&2
  exit 1
fi

# --- Merge provider block into OpenCode config ---
mkdir -p "$(dirname "$CONFIG_FILE")"
mkdir -p "$(dirname "$AUTH_FILE")"

CONFIG_JSON=$(read_config_json "$CONFIG_FILE")
PROVIDER_BLOCK=$(echo "$OPENCODE_RESP" | jq '.provider')

# OpenCode hides providers with zero models, so a transient upstream failure
# that empties the gateway catalog would remove the provider from the client.
# Warn instead of writing a vanishing provider.
_zero_models=$(echo "$OPENCODE_RESP" | jq -r '.provider.models | length')
if [ "$_zero_models" -eq 0 ]; then
  echo "WARN: ${PROVIDER_ID} has zero models; OpenCode hides zero-model providers." >&2
  echo "      The gateway catalog likely failed its upstream fetch. Re-run 'make sync-models', then retry." >&2
fi

if ! _valid_config=$(echo "$CONFIG_JSON" | jq -e .); then
  echo "ERROR: config file is not valid JSON/JSONC: $CONFIG_FILE" >&2
  exit 1
fi

# Ensure top-level provider key exists.
CONFIG_JSON=$(echo "$CONFIG_JSON" | jq '.provider = (.provider // {})')

# Replace/insert the provider entry.
MERGED_CONFIG=$(echo "$CONFIG_JSON" | jq --arg id "$PROVIDER_ID" --argjson block "$PROVIDER_BLOCK" \
  '.provider[$id] = $block')

if [ -z "$MERGED_CONFIG" ]; then
  echo "ERROR: failed to merge provider into config" >&2
  exit 1
fi

register_auth_plugin

# Pretty-print and write back.
echo "$MERGED_CONFIG" | jq . > "$TMPDIR/config.json"
if [ ! -s "$TMPDIR/config.json" ]; then
  echo "ERROR: failed to write merged config" >&2
  exit 1
fi
mv "$TMPDIR/config.json" "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"

# --- Write auth.json (only when a credential was obtained) ---
if [ -n "$ACCESS_TOKEN" ] || [ -n "$USER_KEY" ]; then
  AUTH_JSON='{}'
  if [ -f "$AUTH_FILE" ]; then
    AUTH_JSON=$(cat "$AUTH_FILE")
    if ! _valid_auth=$(echo "$AUTH_JSON" | jq -e .); then
      echo "ERROR: auth file is not valid JSON: $AUTH_FILE" >&2
      exit 1
    fi
  fi

  if [ "$AUTH_TYPE" = "oauth" ] && [ -n "$ACCESS_TOKEN" ]; then
    AUTH_JSON=$(echo "$AUTH_JSON" | jq --arg id "$PROVIDER_ID" --arg key "$ACCESS_TOKEN" \
      '.[$id] = {type: "api", key: $key}')
  elif [ "$AUTH_TYPE" = "api_key" ] || [ "$AUTH_TYPE" = "virtual_key" ]; then
    AUTH_JSON=$(echo "$AUTH_JSON" | jq --arg id "$PROVIDER_ID" --arg key "$USER_KEY" \
      '.[$id] = {type: "api", key: $key}')
  fi

  echo "$AUTH_JSON" | jq . > "$TMPDIR/auth.json"
  if [ ! -s "$TMPDIR/auth.json" ]; then
    echo "ERROR: failed to write auth file" >&2
    exit 1
  fi
  mv "$TMPDIR/auth.json" "$AUTH_FILE"
  chmod 600 "$AUTH_FILE"
fi

# --- Summary ---
echo ""
echo "=== Login complete ==="
echo "  Provider id:  $PROVIDER_ID"
echo "  Config file:  $CONFIG_FILE"
echo "  Auth file:    $AUTH_FILE"
echo ""
echo "Run a quick chat with:"
echo "  opencode -m ${PROVIDER_ID}/<model-id>"
echo ""
echo "Or start the TUI and select the '${PROVIDER_NAME}' provider."
