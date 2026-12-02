#!/bin/bash
set -euo pipefail
# fit-score-model.sh - uv wrapper for the retention-score fit (numpy/scipy
# are fit-time deps, not project deps). Env must be loaded (Makefile LOAD_ENV).
_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
export PATH="$HOME/WORKSPACE-VM/.boot-linux/bin:$HOME/.local/bin:$PATH"
exec uv run --with numpy --with scipy env python "$SCRIPT_DIR/fit-score-model.py"