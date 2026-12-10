#!/usr/bin/env bash
set -euo pipefail

# Keep Python-backed podman-compose invocation in script context. The workspace
# shell guard intentionally rejects interpreter-like commands embedded in make
# recipe text.
_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# /proc/fd execution (test runners) leaves SHG_SCRIPT_PATH unset; use
# to the caller's working directory when it is the repo root.
if [ ! -f "$REPO_ROOT/res/docker/docker-compose.yml" ] && [ -f "$PWD/res/docker/docker-compose.yml" ]; then
    REPO_ROOT="$PWD"
fi
COMPOSE_FILE="${COMPOSE_FILE:-$REPO_ROOT/res/docker/docker-compose.yml}"
COMPOSE_BIN="${COMPOSE_BIN:-$REPO_ROOT/.venv/bin/podman-compose}"
PODMAN_PATH="${PODMAN_PATH:?PODMAN_PATH must be set to the absolute podman binary path (the Makefile exports it)}"
# Load .env, then pin the dev project explicitly so the compose file under
# res/docker (directory name "docker") can never claim the generic `docker`
# project namespace. See RUNBOOK-DEV-PROD-SEPARATION.
if [ -f "$REPO_ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    if ! source "$REPO_ROOT/.env"; then
        echo "ERROR: failed to load $REPO_ROOT/.env" >&2
        exit 1
    fi
    set +a
fi
COMPOSE_PROJECT="${COMPOSE_PROJECT_NAME:-workspace-gateway-dev}"

usage() {
    printf 'Usage: %s {build|down|restart-service SERVICE|stop-service SERVICE|recreate-service SERVICE|reload-plugins [--force]|logs [SERVICE]|migrate-up|migrate-status|migrate-force VERSION|exec SERVICE -- CMD [ARGS...]}\n' "$0" >&2
}

if [ ! -x "$COMPOSE_BIN" ]; then
    echo "ERROR: podman-compose not executable: $COMPOSE_BIN" >&2
    exit 1
fi
if [ ! -f "$COMPOSE_FILE" ]; then
    echo "ERROR: compose file not found: $COMPOSE_FILE" >&2
    exit 1
fi

compose() {
    "$COMPOSE_BIN" --podman-path "$PODMAN_PATH" -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "$@"
}

case "${1:-}" in
    build)
        compose build
        ;;
    down)
        shift
        for arg in "$@"; do
            case "$arg" in
                -v|--volumes|-av|-va|--rmi-all)
                    echo "ERROR: refusing 'down' with volume/image removal: $arg (named volumes hold persistent Gateway data)" >&2
                    exit 1
                    ;;
            esac
        done
        compose down "$@"
        ;;
    restart-service)
        service="${2:-}"
        case "$service" in
            apisix|grafana|clickhouse|vector|openbao|prometheus|etcd) ;;
            *) echo "ERROR: invalid service: $service" >&2; usage; exit 2 ;;
        esac
        if [ "$service" = "apisix" ]; then
            PODMAN_PATH="$PODMAN_PATH" bash "$SCRIPT_DIR/drain-apisix.sh"
        fi
        # -a: drain-apisix.sh just stopped the container; podman ps without
        # -a lists only running containers, so the lookup would come up empty
        # and the service would never be started again.
        container_id="$("$PODMAN_PATH" ps -aq \
            --filter label=io.podman.compose.project="$COMPOSE_PROJECT" \
            --filter label=io.podman.compose.service="$service")"
        if [ -z "$container_id" ]; then
            echo "ERROR: running gateway container not found for service: $service" >&2
            exit 1
        fi
        timeout 60 "$PODMAN_PATH" restart --time 30 "$container_id"
        ;;
    stop-service)
        # Stop ONE service (e.g. for an offline data migration). Start it
        # again with recreate-service or restart-service.
        service="${2:-}"
        case "$service" in
            grafana|clickhouse|vector|openbao|prometheus|etcd) ;;
            *) echo "ERROR: stop-service supports grafana|clickhouse|vector|openbao|prometheus|etcd" >&2; usage; exit 2 ;;
        esac
        compose stop "$service"
        ;;
    recreate-service)
        # Recreate ONE service from the current compose file. Use this (not
        # gw-restart) to apply compose-level changes such as new networks:
        # `podman restart` cannot change a container's network attachments.
        # apisix is excluded: systemd owns it in the foreground.
        service="${2:-}"
        case "$service" in
            grafana|clickhouse|vector|openbao|prometheus|etcd) ;;
            *) echo "ERROR: recreate-service supports grafana|clickhouse|vector|openbao|prometheus|etcd (apisix is systemd-foreground; use gw-restart)" >&2; usage; exit 2 ;;
        esac
        # --no-deps is mandatory (same reason as gateway-compose-up.sh):
        # without it podman-compose reconciles/recreates dependents (apisix
        # drain = 300s) and can tear the project pod down.
        compose up -d --no-deps --force-recreate "$service"
        ;;
    reload-plugins)
        # Apply changed custom Lua plugins to a running APISIX without a
        # container restart. Plugin mounts are read-only bind mounts, but the
        # running Lua VM keeps the code loaded at start; `apisix reload`
        # re-reads it. Skip when no plugin file is newer than the container
        # start (pass --force to reload regardless).
        force=0
        [ "${2:-}" = "--force" ] && force=1
        container_id="$("$PODMAN_PATH" ps -q \
            --filter label=io.podman.compose.project="$COMPOSE_PROJECT" \
            --filter label=io.podman.compose.service=apisix)"
        if [ -z "$container_id" ]; then
            echo "apisix not running; nothing to reload"
            exit 0
        fi
        started="$("$PODMAN_PATH" inspect -f '{{.State.StartedAt}}' "$container_id")"
        # Podman returns RFC3339 with partial-second precision; trim to whole
        # seconds so `date -d` parses consistently across podman versions.
        started_whole="${started%%.*}"
        started_epoch="$(date -d "$started_whole" +%s)"
        newest=0
        for plugin_file in "$REPO_ROOT"/plugins/custom/*.lua; do
            plugin_mtime="$(stat -c %Y "$plugin_file")"
            [ "$plugin_mtime" -gt "$newest" ] && newest="$plugin_mtime"
        done
        if [ "$force" -eq 0 ] && [ "$newest" -le "$started_epoch" ]; then
            echo "apisix plugins already current (no plugin file newer than container start)"
            exit 0
        fi
        echo "Reloading apisix to pick up plugin changes..."
        "$PODMAN_PATH" exec "$container_id" apisix reload
        echo "apisix plugins reloaded"
        ;;
    exec)
        # In-container ops through the reviewed wrapper (debug ports are
        # unpublished; this is the sanctioned exec channel).
        service="${2:-}"
        [ "${3:-}" = "--" ] || { echo "ERROR: expected '--' before command" >&2; usage; exit 2; }
        shift 3
        case "$service" in
            apisix|grafana|clickhouse|vector|openbao|prometheus|etcd|migrate) ;;
            *) echo "ERROR: invalid service: $service" >&2; usage; exit 2 ;;
        esac
        container_id="$("$PODMAN_PATH" ps -q \
            --filter label=io.podman.compose.project="$COMPOSE_PROJECT" \
            --filter label=io.podman.compose.service="$service")"
        if [ -z "$container_id" ]; then
            echo "ERROR: running gateway container not found for service: $service" >&2
            exit 1
        fi
        exec "$PODMAN_PATH" exec -i "$container_id" "$@"
        ;;
    logs)
        if [ -n "${2:-}" ]; then
            compose logs --tail=200 "$2"
        else
            compose logs --tail=200
        fi
        ;;
    # --no-deps is mandatory: without it the migration runner reconciles the
    # migrate service's depends_on (clickhouse) and recreates/removes the
    # project's dependent containers, tearing down an already-running stack.
    # See docs/audits/AUDIT-GATEWAY-STACK-TEARDOWN-2026-10-03.md.
    migrate-up)
        compose --profile migration run --rm --no-deps migrate up
        ;;
    migrate-status)
        compose --profile migration run --rm --no-deps migrate version
        ;;
    migrate-force)
        version="${2:-}"
        if ! [[ "$version" =~ ^[0-9]+$ ]]; then
            echo "ERROR: migrate-force requires a numeric version (see migrate-status)" >&2
            usage
            exit 2
        fi
        compose --profile migration run --rm --no-deps migrate force "$version"
        ;;
    *)
        usage
        exit 2
        ;;
esac
