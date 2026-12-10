#!/bin/bash
# WORKSPACE-GATEWAY post-start apply, status and sanity.
#
# Replaces res/ansible/dev.yml. Ansible wraps every task in an inline shell
# string, which the WORKSPACE-CI inline-shell guard blocks, so the lifecycle
# runs as this isolated script with direct commands only.
#
# Usage: gateway-apply.sh {start|status|sanity}
#   start  - render apisix.yaml, health waits, seed routes, ClickHouse
#            init/grants/migrations, model sync
#   status - container list + endpoint health
#   sanity - one request through the local llamafile relay
# Expects .env already loaded (Makefile LOAD_ENV).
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
REPO_ROOT="$PROJECT_ROOT"
# shellcheck source=../lib-ch.sh
source "$PROJECT_ROOT/res/scripts/lib-ch.sh" || exit 1

COMPOSE_FILE="$PROJECT_ROOT/res/docker/docker-compose.yml"
VENV_BIN="$PROJECT_ROOT/.venv/bin"
CI_BOOT_BIN="${CI_BOOT_BIN:-/opt/workspace-ci/.boot-linux/bin}"
PODMAN="$CI_BOOT_BIN/podman"
APISIX_CONTAINER=gw-apisix
CLICKHOUSE_CONTAINER=gw-clickhouse
RUN_DIR="$HOME/.cache/gateway-apply"
RUN_LOG="$RUN_DIR/dev-$(date +%s).log"
REQUIRED_PLUGINS=(key-resolver key-meta provider-oauth provider-sync redact thinking-display sse-usage)

export PATH="$CI_BOOT_BIN:$VENV_BIN:$PATH"
export SHG_SCRIPT_PATH="$PODMAN"

log() { printf '[gateway-apply] %s\n' "$*" >&2; }
die() { printf '[gateway-apply] ERROR: %s\n' "$*" >&2; exit 1; }

preflight() {
    mkdir -p "$RUN_DIR"
    chmod 0700 "$RUN_DIR"
    [ -x "$PODMAN" ] || die "podman not found at $PODMAN"
    [ -x "$VENV_BIN/podman-compose" ] || die "missing $VENV_BIN/podman-compose; install it with make install"
    [ -n "${ADMIN_KEY:-}" ] || die "ADMIN_KEY must be set (add to .env, see .env.example)"
    log "run log: $RUN_LOG"
}

#Retry a probe function until it succeeds. wait_for <label> <tries> <delay> <fn> [args]
wait_for() {
    local label="$1" tries="$2" delay="$3" i
    shift 3
    for ((i = 1; i <= tries; i++)); do
        if "$@"; then
            log "ready: $label"
            return 0
        fi
        sleep "$delay"
    done
    die "timed out waiting for $label (see $RUN_LOG)"
}

#HTTP status of a host URL. Connection errors (curl 7/28) and exec errors
#are logged and reported as status 000 so the caller's retry loop decides.
host_code() {
    local code rc=0
    code="$(curl -sS -o "$RUN_DIR/last-body" -w '%{http_code}' --max-time 5 "$1" 2>>"$RUN_LOG")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'curl rc=%s for %s\n' "$rc" "$1" >>"$RUN_LOG"
        code="000"
    fi
    printf '%s' "$code"
}

#HTTP status of a URL probed inside the APISIX container.
apisix_code() {
    local code rc=0
    code="$("$PODMAN" exec "$APISIX_CONTAINER" curl -sS -o /tmp/gw-apply.body -w '%{http_code}' \
        --max-time 5 "$@" 2>>"$RUN_LOG")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'apisix exec curl rc=%s\n' "$rc" >>"$RUN_LOG"
        code="000"
    fi
    printf '%s' "$code"
}

code_in() {
    local code="$1" ok
    shift
    for ok in "$@"; do [ "$code" = "$ok" ] && return 0; done
    return 1
}

probe_openbao() {
    "$PODMAN" exec gw-openbao curl -fsS --max-time 5 http://127.0.0.1:8200/v1/sys/health \
        >>"$RUN_LOG" 2>&1
}
probe_apisix() { code_in "$(host_code http://localhost:9080/)" 200 404; }
probe_etcd() {
    # The etcd image is distroless (no sh); pass root creds via etcdctl's
    # ETCDCTL_USER env (inherited by `exec -e NAME`), never argv.
    ETCDCTL_USER="root:${ETCD_ROOT_PASSWORD:-}" "$PODMAN" exec -e ETCDCTL_USER gw-etcd \
        etcdctl endpoint health >>"$RUN_LOG" 2>&1
}
probe_admin() {
    code_in "$(apisix_code -H "X-API-KEY: $ADMIN_KEY" http://127.0.0.1:9180/apisix/admin/routes)" 200
}
probe_clickhouse() { code_in "$(host_code http://localhost:8123/ping)" 200; }
probe_vector() { code_in "$(host_code http://localhost:8080/ingest)" 200 301 302 404 405; }
probe_metrics() { code_in "$(apisix_code http://127.0.0.1:9100/apisix/prometheus/metrics)" 200; }
probe_prometheus() {
    "$PODMAN" exec gw-prometheus wget -qO- --timeout=5 http://127.0.0.1:9090/-/healthy \
        >>"$RUN_LOG" 2>&1
}
probe_grafana() { code_in "$(host_code http://localhost:3030/api/health)" 200; }

#Loaded plugin list must be a JSON array containing every required plugin.
probe_plugins() {
    local list="$RUN_DIR/plugins.json" missing
    "$PODMAN" exec "$APISIX_CONTAINER" curl -sS --max-time 5 -H "X-API-KEY: $ADMIN_KEY" \
        http://127.0.0.1:9180/apisix/admin/plugins/list > "$list" 2>>"$RUN_LOG" || return 1
    jq -e 'type == "array"' "$list" >>"$RUN_LOG" 2>&1 || return 1
    missing="$(jq -r --args '$ARGS.positional - . | join(",")' "$list" "${REQUIRED_PLUGINS[@]}")"
    if [ -n "$missing" ]; then
        log "missing APISIX plugins: $missing"
        return 1
    fi
}

#Same output as the former Ansible template task: the only template token is
#the llamafile upstream, with jinja `default(..., true)` semantics. Renders to
#a temp file for seeding only: the committed conf/apisix.yaml must stay the
#default render (tests/config/test_apisix_yaml_render.sh drift guard).
RENDERED_ROUTES=""
render_apisix_yaml() {
    local src="$PROJECT_ROOT/conf/apisix.yaml.j2"
    local host="${LLAMAFILE_UPSTREAM_HOST:-host.docker.internal}"
    local port="${LLAMAFILE_UPSTREAM_PORT:-8765}"
    local text
    text="$(<"$src")"
    text="${text//"{{ LLAMAFILE_UPSTREAM_HOST | default('host.docker.internal', true) }}"/$host}"
    text="${text//"{{ LLAMAFILE_UPSTREAM_PORT | default('8765', true) }}"/$port}"
    case "$text" in
        *"{{"*|*"{%"*) die "unrendered template token left in apisix.yaml.j2" ;;
    esac
    RENDERED_ROUTES="$(mktemp "${TMPDIR:-/tmp}/gateway-routes-XXXXXX.yaml")"
    printf '%s\n' "$text" > "$RENDERED_ROUTES"
    log "rendered routes for seeding (host=$host port=$port)"
}

seed_routes() {
    local keyfile
    keyfile="$(mktemp "${TMPDIR:-/tmp}/gateway-admin-key-XXXXXX")"
    chmod 0600 "$keyfile"
    printf '%s\n' "$ADMIN_KEY" > "$keyfile"
    local rc=0
    (cd "$PROJECT_ROOT" && "$PROJECT_ROOT/res/scripts/lifecycle/seed-routes.sh" \
        --admin-key-file "$keyfile" --apisix-yaml "$RENDERED_ROUTES") \
        2>>"$RUN_LOG" || rc=$?
    rm -f "$keyfile" "$RENDERED_ROUTES"
    [ "$rc" -eq 0 ] || die "seed-routes.sh failed rc=$rc (see $RUN_LOG)"
}

clickhouse_setup() {
    [ -n "${CLICKHOUSE_PASSWORD:-}" ] || die "CLICKHOUSE_PASSWORD must be set (.env)"
    log "ClickHouse init SQL"
    "$PODMAN" exec -i "$CLICKHOUSE_CONTAINER" clickhouse-client \
        --password "$CLICKHOUSE_PASSWORD" --multiquery \
        < "$PROJECT_ROOT/conf/sql/clickhouse-init.sql" >>"$RUN_LOG" 2>&1 \
        || die "ClickHouse init failed (see $RUN_LOG)"
    #Grants MUST run before migrations: the migrate DSN uses `migrator`.
    log "ClickHouse users/grants"
    "$PODMAN" exec "$CLICKHOUSE_CONTAINER" bash /docker-entrypoint-initdb.d/00-provision.sh \
        2>>"$RUN_LOG" || die "ClickHouse provision failed (see $RUN_LOG)"
    log "ClickHouse schema migrations"
    (cd "$PROJECT_ROOT" && "$VENV_BIN/podman-compose" -p workspace-gateway-dev -f "$COMPOSE_FILE" \
        --profile migration run --rm --no-deps migrate up) 2>>"$RUN_LOG" \
        || die "schema migrations failed (see $RUN_LOG)"
}

model_sync() {
    log "provider model sync"
    curl -sS -f --max-time 30 -X POST http://localhost:9080/gateway/providers/sync \
        >>"$RUN_LOG" 2>&1 || die "provider sync failed (see $RUN_LOG)"
}

cmd_start() {
    preflight
    render_apisix_yaml
    wait_for openbao 30 2 probe_openbao
    wait_for apisix 15 2 probe_apisix
    wait_for etcd 15 2 probe_etcd
    wait_for "apisix admin api" 30 2 probe_admin
    wait_for "apisix plugins" 30 2 probe_plugins
    seed_routes
    wait_for clickhouse 15 2 probe_clickhouse
    wait_for vector 15 2 probe_vector
    clickhouse_setup
    wait_for "apisix metrics" 15 2 probe_metrics
    wait_for prometheus 15 2 probe_prometheus
    wait_for grafana 30 3 probe_grafana
    printf '%s\n' \
        "Stack is ready." \
        "  APISIX:             http://localhost:9080" \
        "  Grafana:            http://localhost:3030 (edge: ${GRAFANA_ROOT_URL:-})" \
        "  ClickHouse HTTP:    http://localhost:8123 (authenticated: ops_admin)" \
        "  Debug surfaces (admin API 9180, metrics 9100, vector 8080," \
        "  openbao 8200, etcd 2379, prometheus 9090) are UNPUBLISHED;" \
        "  reach them via podman exec (RUNBOOK-DEPLOYMENT)." >&2
    model_sync
}

updown() { if "$@"; then printf 'UP'; else printf 'DOWN'; fi; }

cmd_status() {
    preflight
    "$PODMAN" ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    local -a rows=(
        "APISIX:           $(updown probe_apisix)"
        "APISIX Admin:     $(updown probe_admin)"
        "APISIX plugins:   $(updown probe_plugins)"
        "etcd:             $(updown probe_etcd)"
        "ClickHouse:       $(updown probe_clickhouse)"
        "APISIX metrics:   $(updown probe_metrics)"
        "Grafana:          $(updown probe_grafana)"
        "Prometheus:       $(updown probe_prometheus)"
    )
    printf '%s\n' "${rows[@]}"
    case "${rows[*]}" in *DOWN*) die "one or more services DOWN" ;; esac
}

cmd_sanity() {
    preflight
    local catalog="$RUN_DIR/sanity-models.json" model code
    curl -sS -f --max-time 30 http://localhost:9080/llamafile/v1/models > "$catalog" 2>>"$RUN_LOG" \
        || die "llamafile /v1/models failed (see $RUN_LOG)"
    model="$(jq -er '.data[0].id' "$catalog")" || die "llamafile catalog has no model"
    local payload rc=0
    payload="$(jq -cn --arg m "$model" '{model:$m,messages:[{role:"user",content:"Say hello"}],stream:false}')"
    code="$(printf '%s' "$payload" | ch_post http://localhost:9080/llamafile/v1/chat/completions \
        -sS -o "$RUN_DIR/sanity-reply.json" -w '%{http_code}' --max-time 60 \
        -H 'content-type: application/json' 2>>"$RUN_LOG")" || rc=$?
    [ "$rc" -eq 0 ] || die "sanity request failed curl rc=$rc (see $RUN_LOG)"
    [ "$code" = "200" ] || die "sanity request returned HTTP $code (model $model)"
    log "Sanity check HTTP status: $code (model $model)"
}

case "${1:-}" in
    start)  cmd_start ;;
    status) cmd_status ;;
    sanity) cmd_sanity ;;
    *) die "usage: gateway-apply.sh {start|status|sanity}" ;;
esac
