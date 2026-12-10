#!/bin/bash
set -euo pipefail

# issue-key.sh
# Issues a new virtual gateway key and stores it in OpenBao.
#
# Usage:
#   make issue-key
#   make issue-key KEY_ID=my-key TENANT_ID=acme USER_ID=alice
#   bash res/scripts/access/issue-key.sh [--key-id ID] [--tenant ID] [--user ID] [--upstream-key KEY]
#
# Options:
#   --key-id ID               Key identifier (default: vgw-<random hex>)
#   --tenant ID               Tenant ID (default: default)
#   --user ID                 User ID (default: agent)
#   --upstream-key KEY        Upstream API key (default: empty = use OPENCODE_API_KEY env)
#   --pool NAME               Named upstream key pool (auto-rotation; takes precedence over --upstream-key)
#   --rate-limit-rpm N        Per-key request RPM (default: 100)
#   --rate-limit-window S     RPM time window in seconds (default: 60)
#   --token-budget N          Per-key token budget per window (default: 0 = unlimited)
#   --cost-budget N           Per-key cost budget in cents per window (default: 0 = unlimited)
#   --budget-window S         Budget time window in seconds (default: 86400 = 24h)
#   --budget-type TYPE        Budget type: tokens or cost (default: tokens)

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"

if [ -f "$ENV_FILE" ]; then
  set -a
  source "$ENV_FILE" || exit 1
  set +a
fi

: "${OPENBAO_TOKEN:?OPENBAO_TOKEN not set (source repo .env)}"
OPENBAO_ADDR="${OPENBAO_ADDR:-http://127.0.0.1:8200}"
OPENBAO_CONTAINER="${OPENBAO_CONTAINER:-gw-openbao}"

# Port 8200 is not published; reach OpenBao via podman exec (RUNBOOK-KEYS).
bao() {
    podman exec -i "$OPENBAO_CONTAINER" curl -sS -f "$@"
}

KEY_ID=""
TENANT_ID="default"
USER_ID="agent"
UPSTREAM_KEY=""
UPSTREAM_POOL=""
RATE_LIMIT_RPM=""
RATE_LIMIT_WINDOW=""
TOKEN_BUDGET=""
COST_BUDGET=""
BUDGET_WINDOW=""
BUDGET_TYPE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --key-id)              KEY_ID="$2"; shift 2 ;;
    --tenant)              TENANT_ID="$2"; shift 2 ;;
    --user)                USER_ID="$2"; shift 2 ;;
    --upstream-key)        UPSTREAM_KEY="$2"; shift 2 ;;
    --pool)                UPSTREAM_POOL="$2"; shift 2 ;;
    --rate-limit-rpm)      RATE_LIMIT_RPM="$2"; shift 2 ;;
    --rate-limit-window)   RATE_LIMIT_WINDOW="$2"; shift 2 ;;
    --token-budget)        TOKEN_BUDGET="$2"; shift 2 ;;
    --cost-budget)         COST_BUDGET="$2"; shift 2 ;;
    --budget-window)       BUDGET_WINDOW="$2"; shift 2 ;;
    --budget-type)         BUDGET_TYPE="$2"; shift 2 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$KEY_ID" ]; then
  if RAND_HEX=$(openssl rand -hex 16); then
    :
  else
    echo "WARN: openssl rand failed, using /dev/urandom" >&2
    RAND_HEX=$(head -c 16 /dev/urandom | xxd -p)
  fi
  KEY_ID="vgw-${RAND_HEX}"
fi

CREATED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

RATE_LIMIT_RPM="${RATE_LIMIT_RPM:-100}"
RATE_LIMIT_WINDOW="${RATE_LIMIT_WINDOW:-60}"
TOKEN_BUDGET="${TOKEN_BUDGET:-0}"
COST_BUDGET="${COST_BUDGET:-0}"
BUDGET_WINDOW="${BUDGET_WINDOW:-86400}"
BUDGET_TYPE="${BUDGET_TYPE:-tokens}"

JSON_PAYLOAD=$(jq -nc \
  --arg virtual_key "$KEY_ID" \
  --arg upstream_key "$UPSTREAM_KEY" \
  --arg upstream_pool "$UPSTREAM_POOL" \
  --arg tenant_id "$TENANT_ID" \
  --arg user_id "$USER_ID" \
  --arg created_at "$CREATED_AT" \
  --arg budget_type "$BUDGET_TYPE" \
  --argjson rate_limit_rpm "$RATE_LIMIT_RPM" \
  --argjson rate_limit_window "$RATE_LIMIT_WINDOW" \
  --argjson token_budget "$TOKEN_BUDGET" \
  --argjson cost_budget "$COST_BUDGET" \
  --argjson budget_window "$BUDGET_WINDOW" \
  '{data:{virtual_key:$virtual_key,upstream_key:$upstream_key,upstream_pool:$upstream_pool,tenant_id:$tenant_id,user_id:$user_id,active:true,created_at:$created_at,rate_limit_rpm:$rate_limit_rpm,rate_limit_window:$rate_limit_window,token_budget:$token_budget,cost_budget:$cost_budget,budget_window:$budget_window,budget_type:$budget_type}}')

echo "=== Issuing new gateway key ==="
echo "  Key ID:   $KEY_ID"
echo "  Tenant:   $TENANT_ID"
echo "  User:     $USER_ID"
echo "  OpenBao:  $OPENBAO_ADDR"

if ! bao -X POST \
  -H "X-Vault-Token: ${OPENBAO_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$JSON_PAYLOAD" \
  "${OPENBAO_ADDR}/v1/secret/data/gateway/keys/${KEY_ID}"; then
  echo "ERROR: OpenBao write failed" >&2
  exit 1
fi

echo ""
echo "=== Key issued successfully ==="
echo "  Use this key in Authorization header: Bearer ${KEY_ID}"
echo ""
echo "  To use with opencode, set:"
echo "    provider.options.apiKey = \"${KEY_ID}\""
