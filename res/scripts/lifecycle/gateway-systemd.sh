#!/bin/bash
# WORKSPACE-GATEWAY compose stack systemd provisioning.
#
# Replaces res/ansible/compose.yml. Ansible wraps every task (facts, modules)
# in an inline shell string, which the WORKSPACE-CI inline-shell guard blocks,
# so provisioning runs as this single isolated script with direct commands.
#
# Usage: gateway-systemd.sh {deploy|start|stop|restart|status|undeploy|timers|render}
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
PROJECT_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd -P)"
if [ ! -f "$PROJECT_ROOT/res/docker/docker-compose.yml" ] && [ -f "$PWD/res/docker/docker-compose.yml" ]; then
    PROJECT_ROOT="$(pwd -P)"
fi
[ -f "$PROJECT_ROOT/res/docker/docker-compose.yml" ] \
    || { printf 'ERROR: cannot locate repo root (invoked as %s, cwd %s)\n' "$_SELF" "$PWD" >&2; exit 1; }
TEMPLATE_DIR="$PROJECT_ROOT/res/systemd/templates"
COMPOSE_FILE="$PROJECT_ROOT/res/docker/docker-compose.yml"
VENV_COMPOSE="$PROJECT_ROOT/.venv/bin/podman-compose"
CI_PODMAN="/opt/workspace-ci/.boot-linux/bin/podman"
SYSTEMD_DIR="${SYSTEMD_DIR:-$HOME/.config/systemd/user}"
PROBE_LOG="${PROBE_LOG:-/var/tmp/workspace-gateway-probes.log}"
GATEWAY_UNIT="gateway-compose.service"

MAINTENANCE_UNITS=(
    gateway-usefulness-crunch.service
    gateway-usefulness-crunch.timer
    gateway-ch-backup.service
    gateway-ch-backup.timer
    gateway-model-attribution-check.service
    gateway-model-attribution-check.timer
    gateway-compose-healthcheck.service
    gateway-compose-healthcheck.timer
    gateway-score-refit.service
    gateway-score-refit.timer
    gateway-provider-sync.service
    gateway-provider-sync.timer
)
MAINTENANCE_TIMERS=(
    gateway-usefulness-crunch.timer
    gateway-ch-backup.timer
    gateway-model-attribution-check.timer
    gateway-compose-healthcheck.timer
    gateway-score-refit.timer
    gateway-provider-sync.timer
)

log() { printf '[gateway-systemd] %s\n' "$*" >&2; }
die() { printf '[gateway-systemd] ERROR: %s\n' "$*" >&2; exit 1; }

PODMAN_PATH=""
PODMAN_BIN_DIR=""
COMPOSE_CMD=""

detect_runtime() {
    [ -e "$CI_PODMAN" ] || die "podman not found at $CI_PODMAN"
    [ -e "$VENV_COMPOSE" ] || die "Run make install in WORKSPACE-GATEWAY first (missing $VENV_COMPOSE)"
    PODMAN_PATH="$(realpath "$CI_PODMAN")"
    PODMAN_BIN_DIR="$(dirname "$PODMAN_PATH")"
    COMPOSE_CMD="$VENV_COMPOSE"
}

#Render one template; prints "changed" when the destination was rewritten.
#Only the template tokens the templates use are supported; any leftover `{{`
#fails loudly so a new template variable cannot ship unrendered.
render_unit() {
    local name="$1" src="$TEMPLATE_DIR/$1.j2" dest="$SYSTEMD_DIR/$1"
    [ -f "$src" ] || die "template missing: $src"
    local text compose_dir
    text="$(<"$src")"
    compose_dir="$(dirname "$COMPOSE_CMD")"
    text="${text//"{{ compose_cmd | dirname }}"/$compose_dir}"
    text="${text//"{{ project_root }}"/$PROJECT_ROOT}"
    text="${text//"{{ podman_path }}"/$PODMAN_PATH}"
    text="${text//"{{ podman_bin_dir }}"/$PODMAN_BIN_DIR}"
    text="${text//"{{ compose_cmd }}"/$COMPOSE_CMD}"
    text="${text//"{{ compose_file }}"/$COMPOSE_FILE}"
    case "$text" in
        *"{{"*|*"{%"*) die "unrendered template token left in $name" ;;
    esac
    local tmp="$dest.tmp.$$"
    #Keep the template's own final-newline state (byte-identical to Ansible).
    if [ -z "$(tail -c1 "$src")" ]; then
        printf '%s\n' "$text" > "$tmp"
    else
        printf '%s' "$text" > "$tmp"
    fi
    chmod 0644 "$tmp"
    if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
        rm -f "$tmp"
        return 0
    fi
    mv -f "$tmp" "$dest"
    log "rendered $dest"
    printf 'changed\n'
}

ensure_systemd_dir() { mkdir -p "$SYSTEMD_DIR"; chmod 0755 "$SYSTEMD_DIR"; }

ensure_dataops_network() {
    local rc=0
    "$PODMAN_PATH" network exists dataops_default >> "$PROBE_LOG" 2>&1 || rc=$?
    case "$rc" in
        0) ;;
        1) log "creating external network dataops_default"
           "$PODMAN_PATH" network create dataops_default >> "$PROBE_LOG" 2>&1 ;;
        *) die "podman network exists failed rc=$rc (see $PROBE_LOG)" ;;
    esac
}

refresh_gateway_unit() {
    ensure_systemd_dir
    local changed
    changed="$(render_unit "$GATEWAY_UNIT")"
    if [ -n "$changed" ]; then systemctl --user daemon-reload; fi
    printf '%s' "$changed"
}

deploy_maintenance() {
    ensure_systemd_dir
    local unit changed="" out
    for unit in "${MAINTENANCE_UNITS[@]}"; do
        out="$(render_unit "$unit")"
        if [ -n "$out" ]; then changed="yes"; fi
    done
    if [ -n "$changed" ]; then systemctl --user daemon-reload; fi
    systemctl --user enable --now "${MAINTENANCE_TIMERS[@]}"
}

unit_active() {
    local rc=0
    systemctl --user is-active "$GATEWAY_UNIT" >> "$PROBE_LOG" 2>&1 || rc=$?
    case "$rc" in
        0|3) return "$rc" ;;
        *) die "systemctl is-active $GATEWAY_UNIT failed rc=$rc (see $PROBE_LOG)" ;;
    esac
}

#OpenBao in-container health (8201 is unpublished, REQ-SECURITY-HARDENING
#FR-5). Prints the HTTP code; empty when the container cannot be exec'd yet.
openbao_health_code() {
    local rc=0 code
    code="$("$PODMAN_PATH" exec gw-openbao curl -sS -o /tmp/openbao-health.body -w '%{http_code}' \
        --max-time 3 http://127.0.0.1:8200/v1/sys/health 2>>"$PROBE_LOG")" || rc=$?
    case "$rc" in
        0|7|28|125|255) printf '%s' "$code" ;;
        *) die "openbao health probe failed rc=$rc (see $PROBE_LOG)" ;;
    esac
}

cmd_deploy() {
    detect_runtime
    ensure_dataops_network
    ensure_systemd_dir
    loginctl enable-linger "$(id -un)" >> "$PROBE_LOG" 2>&1
    local changed
    changed="$(render_unit "$GATEWAY_UNIT")"
    systemctl --user daemon-reload
    systemctl --user enable "$GATEWAY_UNIT"
    if [ -n "$changed" ]; then
        systemctl --user restart "$GATEWAY_UNIT"
    else
        systemctl --user start "$GATEWAY_UNIT"
    fi
    deploy_maintenance
}

cmd_start() {
    detect_runtime
    ensure_dataops_network
    deploy_maintenance
    local active=0
    unit_active || active=$?
    local refreshed
    refreshed="$(refresh_gateway_unit)"
    [ -z "$refreshed" ] || log "gateway unit refreshed"
    if [ "$active" -ne 0 ]; then
        log "starting $GATEWAY_UNIT"
        systemctl --user start "$GATEWAY_UNIT"
        return 0
    fi
    local code
    code="$(openbao_health_code)"
    case "$code" in
        ""|200|429|501|503) log "$GATEWAY_UNIT already active (openbao=${code:-pending})" ;;
        *) log "openbao unhealthy ($code); restarting $GATEWAY_UNIT"
           systemctl --user enable "$GATEWAY_UNIT"
           systemctl --user restart "$GATEWAY_UNIT" ;;
    esac
}

cmd_restart() {
    detect_runtime
    ensure_dataops_network
    deploy_maintenance
    local refreshed
    refreshed="$(refresh_gateway_unit)"
    [ -z "$refreshed" ] || log "gateway unit refreshed"
    log "restarting $GATEWAY_UNIT"
    systemctl --user enable "$GATEWAY_UNIT"
    systemctl --user restart "$GATEWAY_UNIT"
}

#Tolerates a never-installed unit (mirrors the old "Could not find" guard).
stop_unit_if_present() {
    local unit="$1" load
    load="$(systemctl --user show -p LoadState --value "$unit")"
    if [ "$load" = "not-found" ]; then
        log "$unit not installed; nothing to stop"
        return 0
    fi
    systemctl --user stop "$unit"
}

cmd_stop() {
    detect_runtime
    stop_unit_if_present "$GATEWAY_UNIT"
}

cmd_status() {
    detect_runtime
    local state rc=0
    state="$(systemctl --user is-active "$GATEWAY_UNIT")" || rc=$?
    case "$rc" in 0|3) ;; *) die "systemctl is-active failed rc=$rc" ;; esac
    printf 'Gateway status:\n  Unit       : %s\n  Containers :\n' "${state:-not installed}"
    "$PODMAN_PATH" ps --filter label=io.podman.compose.project=workspace-gateway-dev \
        --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    printf '  Logs       : journalctl --user -u %s -f\n' "$GATEWAY_UNIT"
}

cmd_undeploy() {
    detect_runtime
    local unit load
    load="$(systemctl --user show -p LoadState --value "$GATEWAY_UNIT")"
    if [ "$load" != "not-found" ]; then
        systemctl --user disable --now "$GATEWAY_UNIT"
    fi
    rm -f "${SYSTEMD_DIR:?}/$GATEWAY_UNIT"
    for unit in "${MAINTENANCE_TIMERS[@]}"; do
        load="$(systemctl --user show -p LoadState --value "$unit")"
        if [ "$load" != "not-found" ]; then
            systemctl --user disable --now "$unit"
        fi
    done
    for unit in "${MAINTENANCE_UNITS[@]}"; do
        rm -f "${SYSTEMD_DIR:?}/$unit"
    done
    systemctl --user daemon-reload
    log "Gateway compose undeployed."
}

cmd_timers() {
    detect_runtime
    # Crunch spill directory on ws-fast (unit TMPDIR, AUDIT-PROVISIONING
    # 2026-11-29 item 8): off the encrypted root.
    mkdir -p /mnt/ws-fast/tmp
    deploy_maintenance
}

#Render every unit into SYSTEMD_DIR without touching systemd (tests, diffs).
cmd_render() {
    detect_runtime
    ensure_systemd_dir
    local unit out
    for unit in "$GATEWAY_UNIT" "${MAINTENANCE_UNITS[@]}"; do
        out="$(render_unit "$unit")"
        [ -z "$out" ] || log "$unit changed"
    done
}

main() {
    local action="${1:-}"
    case "$action" in
        deploy)   cmd_deploy ;;
        start)    cmd_start ;;
        stop)     cmd_stop ;;
        restart)  cmd_restart ;;
        status)   cmd_status ;;
        undeploy) cmd_undeploy ;;
        timers)   cmd_timers ;;
        render)   cmd_render ;;
        *) die "usage: gateway-systemd.sh {deploy|start|stop|restart|status|undeploy|timers|render}" ;;
    esac
}

main "$@"
