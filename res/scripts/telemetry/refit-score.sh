#!/bin/bash
set -euo pipefail
# refit-score.sh - weekly score-v2 data refresh (AUDIT-SCORING-2026-11-29
# governance): converge purpose tags, rebuild the fact table. The learned
# retention fit is RETIRED (session-length artifact; repeat-use is habit,
# not quality); the headline quality risk is computed in SQL from the
# EB-shrunk behavioral factors, so no fit step runs here.
# Env must be loaded (systemd EnvironmentFile / Makefile LOAD_ENV).
_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
# Converge purpose tags first (idempotent): new utility/benchmark rows
# predate their backfill markers' tagging, and the score must never see
# them. Moderation is source-tagged but the backfill is a cheap no-op.
bash "$SCRIPT_DIR/../backfill/utility-purpose.sh" --apply
bash "$SCRIPT_DIR/../backfill/benchmark-purpose.sh" --apply
bash "$SCRIPT_DIR/build-session-facts.sh"