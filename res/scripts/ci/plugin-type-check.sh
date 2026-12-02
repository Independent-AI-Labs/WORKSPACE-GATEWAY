#!/bin/bash
set -euo pipefail
# plugin-type-check.sh - type-check the gateway-owned OpenCode plugin.
# Prefers the pinned Bun runtime; falls back to node + the vendored tsc when
# Bun is absent (CI hosts without the workspace-booted Bun).
_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
DIR="$REPO_ROOT/res/opencode-plugin"
BUN="${BUN:-}"
if [ -z "$BUN" ] && [ -n "${HOME:-}" ]; then
    BUN="$HOME/.bun/bin/bun"
fi
if [ -n "$BUN" ] && [ -x "$BUN" ]; then
    "$BUN" --cwd "$DIR" ./node_modules/typescript/bin/tsc --noEmit
elif command -v node 2>&1 | grep -q '/'; then
    node "$DIR/node_modules/typescript/bin/tsc" --noEmit -p "$DIR/tsconfig.json"
else
    echo "ERROR: neither Bun ($BUN) nor node available for the plugin type check" >&2
    exit 1
fi
