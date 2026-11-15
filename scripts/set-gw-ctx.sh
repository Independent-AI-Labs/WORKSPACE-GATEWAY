#!/bin/bash
# Raise the advertised context window to 384K for the DeepSeek V4.1 Flash 1017
# and Claude passthrough models, on both sides of the gateway:
#
#   1. Gateway provider YAML: `context_limit_ceiling`, the source of truth the
#      provider-sync catalog clamps against. Leaving it at 256000 is why a
#      client-side override kept reverting to the default limit.
#   2. OpenCode config: `limit.context` via `oc --set-ctx ... --persist`.
#
# Idempotent. Usage:
#   scripts/set-gw-ctx.sh [SIZE]
#   CTX=384000 scripts/set-gw-ctx.sh
set -euo pipefail

CTX="${1:-${CTX:-384000}}"
if [[ ! "$CTX" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: context size must be a positive integer, got '${CTX}'" >&2
    exit 1
fi

# Resolve the repo root without trusting $PWD: hooks may run this script
# through a /proc/self/fd path, so follow the symlink first.
_script_path="$(readlink -f "${BASH_SOURCE[0]}")" || _script_path=""
REPO_ROOT=""
if [[ -n "$_script_path" ]]; then
    REPO_ROOT="$(cd "$(dirname "$_script_path")/.." && pwd)" || REPO_ROOT=""
fi
if [[ -z "$REPO_ROOT" || ! -d "${REPO_ROOT}/conf/providers" ]]; then
    REPO_ROOT="$(git -C "${PWD}" rev-parse --show-toplevel)" || REPO_ROOT="${PWD}"
fi
if [[ ! -d "${REPO_ROOT}/conf/providers" ]]; then
    echo "ERROR: cannot locate conf/providers from ${REPO_ROOT}" >&2
    exit 1
fi
GATEWAY="${GATEWAY:-http://localhost:9080}"

# Providers whose sync ceiling must allow the requested context.
CEILING_PROVIDERS=(
    workspace-gw-opencode-go-api-key
    workspace-gw-opencode-go-virtual-key
    workspace-gw-opencode-zen-api-key
    workspace-gw-alibaba-token-plan-passthrough
    workspace-gw-alibaba-token-plan-cn-passthrough
    workspace-gw-anthropic-coding-plan-passthrough
)

# Models to pin in the OpenCode config.
TARGETS=(
    "workspace-gw-opencode-go-api-key/deepseek-v4.1-flash"
    "workspace-gw-opencode-go-virtual-key/deepseek-v4.1-flash"
    "workspace-gw-opencode-zen-api-key/deepseek-v4.1-flash"
    "workspace-gw-alibaba-token-plan-passthrough/deepseek-v4.1-flash-1017"
    "workspace-gw-alibaba-token-plan-cn-passthrough/deepseek-v4.1-flash-1017"
    "workspace-gw-anthropic-coding-plan-passthrough/claude-opus-5-5"
    "workspace-gw-anthropic-coding-plan-passthrough/claude-fable-5-2"
)

for name in "${CEILING_PROVIDERS[@]}"; do
    file="${REPO_ROOT}/conf/providers/${name}.yaml"
    if [[ ! -f "$file" ]]; then
        echo "WARN: provider file missing: ${file}" >&2
        continue
    fi
    sed -i -E "s/^context_limit_ceiling: [0-9]+/context_limit_ceiling: ${CTX}/" "$file"
done
echo "Provider ceilings set to ${CTX}."

# Reload the live catalog so a later `make setup-providers` sees 384K.
if sync_out="$(curl -sS -f --max-time 30 -X POST "${GATEWAY}/gateway/providers/sync")"; then
    echo "Gateway provider catalog synced: ${sync_out}"
else
    echo "WARN: gateway provider sync failed; is the stack up at ${GATEWAY}?" >&2
fi

OC_BIN="${OC_BIN:-}"
if [[ -z "$OC_BIN" ]]; then
    OC_BIN="$(command -v oc)" || {
        echo "ERROR: oc not found on PATH; set OC_BIN=/path/to/oc" >&2
        exit 1
    }
fi
if [[ ! -x "$OC_BIN" ]]; then
    echo "ERROR: oc is not executable at ${OC_BIN}" >&2
    exit 1
fi

for spec in "${TARGETS[@]}"; do
    # --persist writes the override into the opencode config. Point
    # OPENCODE_BINARY at /bin/true so oc stops after persisting instead of
    # launching an interactive session.
    OPENCODE_BINARY=/bin/true "$OC_BIN" --set-ctx "$spec" "$CTX" --persist
done

echo "Set ${CTX}-token context for ${#TARGETS[@]} model(s) in ${#CEILING_PROVIDERS[@]} provider(s)."