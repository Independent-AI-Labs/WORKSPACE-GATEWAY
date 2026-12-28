#!/bin/bash
set -euo pipefail

# Guards the gateway maintenance systemd units (rendered from
# res/systemd/templates/). Regressions this catches:
#  - the cruncher unit carried NoNewPrivileges/PrivateTmp, which strip the
#    host-exec shell guard's file capability, so every nightly run exited 3
#    and request_signals never advanced;
#  - the units did not set PODMAN_PATH, so scripts resolved the unsanctioned
#    /usr/local/bin/podman wrapper (permission denied).

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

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

count_in() {
    local needle="$1"
    local file="$2"
    local n
    n=$(grep -c "$needle" "$file") || { n="0"; }
    printf '%s' "$n"
}

has_in() {
    local needle="$1"
    local file="$2"
    local n
    n=$(count_in "$needle" "$file")
    if [ "$n" -ge 1 ]; then printf 'true'; else printf 'false'; fi
}

file_exists() {
    if [ -f "$1" ]; then printf '1'; else printf '0'; fi
}

summary() {
    echo ""
    echo "test_systemd_units.sh: $pass passed, $fail failed"
    if [ "$fail" -gt 0 ]; then
        exit 1
    fi
}

TEMPLATES="$REPO_ROOT/res/systemd/templates"
for unit in gateway-usefulness-crunch gateway-ch-backup gateway-model-attribution-check gateway-compose-healthcheck; do
    f="$TEMPLATES/$unit.service.j2"
    assert_eq "$unit.service.j2 exists" "1" "$(file_exists "$f")"
    assert_eq "$unit.service.j2 has no NoNewPrivileges directive" "0" "$(count_in '^NoNewPrivileges=' "$f")"
    assert_eq "$unit.service.j2 has no PrivateTmp directive" "0" "$(count_in '^PrivateTmp=' "$f")"
    assert_eq "$unit.service.j2 loads .env (CH credentials)" "true" "$(has_in 'EnvironmentFile={{ project_root }}/\.env' "$f")"
    assert_eq "$unit.service.j2 sets PODMAN_PATH from the template var" "true" "$(has_in 'Environment=PODMAN_PATH={{ podman_path }}' "$f")"
    assert_eq "$unit.service.j2 is Type=oneshot" "true" "$(has_in 'Type=oneshot' "$f")"
done
# The backup script must consume PODMAN_PATH (not a bare `podman`).
assert_eq "gateway-ch-backup.sh honours PODMAN_PATH" "true" \
    "$(has_in 'PODMAN="${PODMAN:-${PODMAN_PATH:-podman}}"' "$REPO_ROOT/res/scripts/lifecycle/gateway-ch-backup.sh")"

# Destination and retention are required configuration (REQ-SECURITY-HARDENING
# FR-4.5/FR-4.6): the job reads the one destination from .env and carries no
# built-in path.
BACKUP_SH="$REPO_ROOT/res/scripts/lifecycle/gateway-ch-backup.sh"
assert_eq "gateway-ch-backup.sh requires GW_BACKUP_DIR" "true" \
    "$(has_in 'GW_BACKUP_DIR:?GW_BACKUP_DIR not set' "$BACKUP_SH")"
assert_eq "gateway-ch-backup.sh requires GW_BACKUP_KEEP" "true" \
    "$(has_in 'GW_BACKUP_KEEP:?GW_BACKUP_KEEP not set' "$BACKUP_SH")"
for key in GW_BACKUP_KEEP_WEEKLY GW_BACKUP_KEEP_MONTHLY GW_BACKUP_LOCAL_KEEP; do
    assert_eq "gateway-ch-backup.sh requires $key" "true" \
        "$(has_in "$key:?$key not set" "$BACKUP_SH")"
    assert_eq ".env.example declares $key" "1" \
        "$(count_in "^$key=" "$REPO_ROOT/.env.example")"
done
assert_eq "gateway-ch-backup.sh has no built-in destination path" "0" \
    "$(count_in 'GW_BACKUP_DIR:-' "$BACKUP_SH")"
assert_eq "gateway-ch-backup.sh has no built-in retention count" "0" \
    "$(count_in 'GW_BACKUP_KEEP:-' "$BACKUP_SH")"
assert_eq "gateway-ch-backup.sh refuses a root-filesystem destination" "true" \
    "$(has_in 'mount the backup destination first' "$BACKUP_SH")"
assert_eq "gateway-ch-backup.sh checks the ancestor mount before mkdir" "true" \
    "$(has_in 'PROBE_SRC' "$BACKUP_SH")"

# Body scans must never freeze the host (AUDIT-PROVISIONING-2026-11-29):
# idle CPU + I/O priority and spill files off the encrypted root.
CRUNCH_UNIT="$TEMPLATES/gateway-usefulness-crunch.service.j2"
assert_eq "crunch unit runs at Nice=19" "true" "$(has_in 'Nice=19' "$CRUNCH_UNIT")"
assert_eq "crunch unit uses idle I/O scheduling" "true" "$(has_in 'IOSchedulingClass=idle' "$CRUNCH_UNIT")"
assert_eq "crunch unit spills to ws-fast tmp" "true" "$(has_in 'Environment=TMPDIR=/mnt/ws-fast/tmp' "$CRUNCH_UNIT")"
assert_eq "crunch unit rebuilds session facts nightly (tier list stays current)" "true" "$(has_in 'ExecStartPost={{ project_root }}/res/scripts/telemetry/build-session-facts.sh' "$CRUNCH_UNIT")"
FACTS_BIN="$REPO_ROOT/res/scripts/telemetry/build-session-facts.sh"
if [ -x "$FACTS_BIN" ]; then
    FACTS_X="true"
else
    FACTS_X="false"
fi
assert_eq "build-session-facts.sh is executable (systemd ExecStartPost needs x bit)" "true" "$FACTS_X"
assert_eq "healthcheck timer cadence is 5 minutes" "true" \
    "$(has_in 'OnCalendar=\*:0/5' "$TEMPLATES/gateway-compose-healthcheck.timer.j2")"

for timer in gateway-usefulness-crunch gateway-ch-backup gateway-model-attribution-check gateway-compose-healthcheck gateway-score-refit gateway-provider-sync; do
    f="$TEMPLATES/$timer.timer.j2"
    assert_eq "$timer.timer.j2 exists" "1" "$(file_exists "$f")"
    assert_eq "$timer.timer.j2 has OnCalendar" "true" "$(has_in 'OnCalendar=' "$f")"
    assert_eq "$timer.timer.j2 binds its service" "true" "$(has_in "Unit=$timer.service" "$f")"
done

# Score v2 weekly refit (AUDIT-SCORING-2026-11-29 governance): rebuild facts
# + fit weights. No podman involved (CH HTTP + uv), so no PODMAN_PATH.
REFIT_UNIT="$TEMPLATES/gateway-score-refit.service.j2"
assert_eq "score-refit service template exists" "1" "$(file_exists "$REFIT_UNIT")"
assert_eq "score-refit runs the refit wrapper" "true" "$(has_in 'res/scripts/telemetry/refit-score.sh' "$REFIT_UNIT")"
assert_eq "score-refit loads .env" "true" "$(has_in 'EnvironmentFile={{ project_root }}/\.env' "$REFIT_UNIT")"
assert_eq "score-refit is Type=oneshot" "true" "$(has_in 'Type=oneshot' "$REFIT_UNIT")"
assert_eq "score-refit has no NoNewPrivileges directive" "0" "$(count_in '^NoNewPrivileges=' "$REFIT_UNIT")"
assert_eq "score-refit has no PrivateTmp directive" "0" "$(count_in '^PrivateTmp=' "$REFIT_UNIT")"
assert_eq "score-refit runs at Nice=19" "true" "$(has_in 'Nice=19' "$REFIT_UNIT")"
assert_eq "score-refit uses idle I/O scheduling" "true" "$(has_in 'IOSchedulingClass=idle' "$REFIT_UNIT")"
assert_eq "score-refit spills to ws-fast tmp" "true" "$(has_in 'Environment=TMPDIR=/mnt/ws-fast/tmp' "$REFIT_UNIT")"
assert_eq "score-refit timer is weekly" "true" \
    "$(has_in 'OnCalendar=Sun \*-\*-\* 03:00:00' "$TEMPLATES/gateway-score-refit.timer.j2")"
assert_eq "refit wrapper rebuilds facts before fitting" "true" \
    "$(has_in 'build-session-facts.sh' "$REPO_ROOT/res/scripts/telemetry/refit-score.sh")"
assert_eq "provisioning registers the score-refit unit" "true" \
    "$(has_in 'gateway-score-refit.service' "$REPO_ROOT/res/scripts/lifecycle/gateway-systemd.sh")"
assert_eq "provisioning enables the score-refit timer" "true" \
    "$(has_in 'gateway-score-refit.timer' "$REPO_ROOT/res/scripts/lifecycle/gateway-systemd.sh")"

# Provider-sync forward-fill guard (SPEC-COST-CALC): hourly pricing refresh +
# unpriced-traffic detection so billed cost never lapses to unknown without logging.
PSYNC_UNIT="$TEMPLATES/gateway-provider-sync.service.j2"
assert_eq "provider-sync service template exists" "1" "$(file_exists "$PSYNC_UNIT")"
assert_eq "provider-sync runs the sync+guard wrapper" "true" "$(has_in 'res/scripts/telemetry/sync-providers.sh' "$PSYNC_UNIT")"
assert_eq "provider-sync loads .env" "true" "$(has_in 'EnvironmentFile={{ project_root }}/\.env' "$PSYNC_UNIT")"
assert_eq "provider-sync timer is hourly" "true" \
    "$(has_in 'OnCalendar=hourly' "$TEMPLATES/gateway-provider-sync.timer.j2")"
assert_eq "provisioning registers the provider-sync unit" "true" \
    "$(has_in 'gateway-provider-sync.service' "$REPO_ROOT/res/scripts/lifecycle/gateway-systemd.sh")"
assert_eq "provisioning enables the provider-sync timer" "true" \
    "$(has_in 'gateway-provider-sync.timer' "$REPO_ROOT/res/scripts/lifecycle/gateway-systemd.sh")"
assert_eq "Makefile exposes gw-refit-score" "true" "$(has_in '^gw-refit-score:' "$REPO_ROOT/Makefile")"

# Deployment automation must render + enable the maintenance units (NFR-1.6).
# Provisioning is a guard-compliant isolated script (no Ansible: it wraps
# every task in an inline shell string that the inline-shell guard blocks).
PROVISION="$REPO_ROOT/res/scripts/lifecycle/gateway-systemd.sh"
assert_eq "gateway-systemd.sh exists" "1" "$(file_exists "$PROVISION")"
assert_eq "provisioning renders maintenance templates" "true" "$(has_in 'TEMPLATE_DIR/$1.j2' "$PROVISION")"
assert_eq "provisioning fails on unrendered template tokens" "true" "$(has_in 'unrendered template token left' "$PROVISION")"
assert_eq "provisioning enables maintenance timers" "true" "$(has_in 'enable --now "${MAINTENANCE_TIMERS\[@\]}"' "$PROVISION")"
assert_eq "provisioning restart action present" "true" "$(has_in 'restart)  cmd_restart' "$PROVISION")"
assert_eq "compose.yml playbook removed" "0" "$(file_exists "$REPO_ROOT/res/ansible/compose.yml")"

# The manual install target must go through the same rendering path.
MAKEFILE="$REPO_ROOT/Makefile"
assert_eq "Makefile deploys maintenance timers via gateway-systemd.sh" "true" "$(has_in 'GW_SYSTEMD) timers' "$MAKEFILE")"
assert_eq "Makefile no longer drives compose via ansible" "false" "$(has_in 'ANSIBLE_COMPOSE' "$MAKEFILE")"
assert_eq "Makefile exposes gw-install-timers" "true" "$(has_in '^gw-install-timers:' "$MAKEFILE")"
assert_eq "Makefile exposes gw-sync-providers" "true" "$(has_in '^gw-sync-providers:' "$MAKEFILE")"
assert_eq "Makefile exposes gw-verify-pricing" "true" "$(has_in '^gw-verify-pricing:' "$MAKEFILE")"
assert_eq "Makefile exposes gw-backup (runs the backup script)" "true" \
    "$(has_in '^gw-backup:.*' "$MAKEFILE")"
assert_eq "Makefile gw-backup invokes gateway-ch-backup.sh" "true" \
    "$(has_in 'res/scripts/lifecycle/gateway-ch-backup.sh' "$MAKEFILE")"
assert_eq "Makefile exposes gw-backup-status" "true" "$(has_in '^gw-backup-status:' "$MAKEFILE")"

STATUS_SH="$REPO_ROOT/res/scripts/lifecycle/gateway-backup-status.sh"
assert_eq "gateway-backup-status.sh exists" "1" "$(file_exists "$STATUS_SH")"
assert_eq "gateway-backup-status.sh requires GW_BACKUP_DIR" "true" \
    "$(has_in 'GW_BACKUP_DIR:?GW_BACKUP_DIR not set' "$STATUS_SH")"

# Stack healthcheck supervisor (AUDIT-GATEWAY-STACK-TEARDOWN-2026-10-03): probe
# the dev stack and recover with bounded `make gw-start` attempts. Regressions:
# the recovery action drifting off the sanctioned make target, or the attempt
# budget losing its 3-attempts / 5-minute bound.
HC_SH="$REPO_ROOT/res/scripts/lifecycle/gateway-compose-healthcheck.sh"
assert_eq "gateway-compose-healthcheck.sh exists" "1" "$(file_exists "$HC_SH")"
assert_eq "healthcheck recovers via a bounded make target" "true" \
    "$(has_in 'make -C "${PROJECT_ROOT}" "${action}"' "$HC_SH")"
assert_eq "healthcheck escalates active-but-down units to gw-restart" "true" \
    "$(has_in 'action="gw-restart"' "$HC_SH")"
assert_eq "healthcheck has a longer restart timeout" "true" \
    "$(has_in 'RESTART_TIMEOUT:-240' "$HC_SH")"
assert_eq "healthcheck default is 3 attempts" "true" \
    "$(has_in 'GATEWAY_HEALTHCHECK_ATTEMPTS:-3' "$HC_SH")"
assert_eq "healthcheck default budget is 300s" "true" \
    "$(has_in 'GATEWAY_HEALTHCHECK_BUDGET:-300' "$HC_SH")"
assert_eq "healthcheck targets the dev unit" "true" \
    "$(has_in 'GATEWAY_UNIT:-gateway-compose.service' "$HC_SH")"
# systemd/the host-exec guard execute scripts via /proc/self/fd/N, so the
# script must resolve its own on-disk path or use the unit WorkingDirectory.
# Deriving the repo root from raw BASH_SOURCE made recovery
# run `make -C /proc gw-start` and fail instantly.
assert_eq "healthcheck resolves /proc execution path" "true" \
    "$(has_in 'readlink -f "${_SELF}"' "$HC_SH")"
assert_eq "healthcheck falls back to WorkingDirectory" "true" \
    "$(has_in '[ -f "${PWD}/Makefile" ]' "$HC_SH")"
assert_eq "healthcheck refuses to run without a resolved root" "true" \
    "$(has_in 'cannot resolve the gateway project root' "$HC_SH")"
assert_eq "provisioning registers the healthcheck unit" "true" \
    "$(has_in 'gateway-compose-healthcheck.service' "$PROVISION")"
assert_eq "provisioning enables the healthcheck timer" "true" \
    "$(has_in 'gateway-compose-healthcheck.timer' "$PROVISION")"
assert_eq "Makefile exposes gw-healthcheck" "true" "$(has_in '^gw-healthcheck:' "$MAKEFILE")"
assert_eq "Makefile gw-healthcheck runs the script" "true" \
    "$(has_in 'res/scripts/lifecycle/gateway-compose-healthcheck.sh' "$MAKEFILE")"

summary
