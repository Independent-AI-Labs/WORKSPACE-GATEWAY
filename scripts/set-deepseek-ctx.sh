#!/bin/bash
# Backwards-compatible entry point. Use scripts/set-gw-ctx.sh directly.
set -euo pipefail
_root="$(git -C "${PWD}" rev-parse --show-toplevel)" || _root="${PWD}"
exec "${_root}/scripts/set-gw-ctx.sh" "$@"