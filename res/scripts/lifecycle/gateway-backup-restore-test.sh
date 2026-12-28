#!/bin/bash
set -euo pipefail

# Restore drill: loads one GW_BACKUP_DIR archive into a throwaway ClickHouse
# container and checks every restored table (REQ-SECURITY-HARDENING FR-4.5).
# The archive is mounted read-only, the container has no network, and the live
# gw-clickhouse container and its volume are never referenced. The container
# and its scratch directory are removed on exit.
#
# Usage: gateway-backup-restore-test.sh [gw-YYYY-MM-DD]   (default: newest)
# Env: GW_BACKUP_DIR (required), GW_RESTORE_SCRATCH (default /mnt/ws-fast/tmp).

PODMAN="${PODMAN:-${PODMAN_PATH:-podman}}"
SCRATCH_ROOT="${GW_RESTORE_SCRATCH:-/mnt/ws-fast/tmp}"
DB="llm_gateway"

fail() { echo "[restore-test] ERROR: $*" >&2; exit 1; }

: "${GW_BACKUP_DIR:?GW_BACKUP_DIR not set (run via make gw-backup-restore-test)}"

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
if [ ! -f "$REPO_ROOT/res/scripts/lib-sql.sh" ] && [ -f "$PWD/res/scripts/lib-sql.sh" ]; then
    REPO_ROOT="$PWD"
fi
export REPO_ROOT
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-backup-retention.sh" || exit 1

NAME="${1:-}"
if [ -z "$NAME" ]; then
    NAME="$(find "$GW_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'gw-*' -printf '%f\n' \
        | backup_retained 1 0 0)"
fi
[[ "$NAME" =~ ^(gw|pre-recalc)-[0-9-]+$ ]] || fail "no valid archive name: '${NAME}'"
ARCHIVE="${GW_BACKUP_DIR}/${NAME}"
[ -f "${ARCHIVE}/.backup" ] || fail "${ARCHIVE} has no .backup manifest"

# Same pinned image as the live service.
IMAGE="$(awk '$1 == "image:" && $2 ~ /^clickhouse\/clickhouse-server@/ { print $2; exit }' \
    "$REPO_ROOT/res/docker/docker-compose.yml")"
[ -n "$IMAGE" ] || fail "cannot read the ClickHouse image from docker-compose.yml"

STATS="$(find "$ARCHIVE" -type f -printf '%s\n' | backup_sum_sizes)"
NEED=$(( ${STATS#* } * 12 / 10 ))
AVAIL="$(df -P -k "$SCRATCH_ROOT" | backup_df_avail)" || fail "cannot read free space in ${SCRATCH_ROOT}"
if [ "$AVAIL" -lt "$NEED" ]; then
    fail "not enough space in ${SCRATCH_ROOT}: need ${NEED} bytes, have ${AVAIL}"
fi

SCRATCH="$(mktemp -d "${SCRATCH_ROOT}/gw-restore-test.XXXXXX")"
CONTAINER="$(basename "$SCRATCH")"
cleanup() {
    local rc=$?
    if ! "$PODMAN" rm -f -i "$CONTAINER" >&2; then
        echo "[restore-test] ERROR: remove container ${CONTAINER} by hand" >&2
        rc=1
    fi
    if ! rm -rf "${SCRATCH:?}"; then
        echo "[restore-test] ERROR: remove ${SCRATCH} by hand" >&2
        rc=1
    fi
    exit "$rc"
}
trap cleanup EXIT

echo "[restore-test] restoring ${NAME} (files bytes: ${STATS}) in ${CONTAINER}"
# Container root is the calling user under rootless podman: it owns the scratch
# directory and can read the 0700 archive, so the image entrypoint (which drops
# to uid 101) is bypassed.
"$PODMAN" run -d --name "$CONTAINER" --pull=never --network none --user 0:0 \
    --cpus 8 --memory 16g \
    -v "${SCRATCH}:/var/lib/clickhouse" \
    -v "${ARCHIVE}:/var/lib/clickhouse/backups/${NAME}:ro" \
    -v "${REPO_ROOT}/conf/clickhouse-storage-tiering.xml:/etc/clickhouse-server/config.d/storage-tiering.xml:ro" \
    --entrypoint clickhouse-server "$IMAGE" \
    --config-file=/etc/clickhouse-server/config.xml

chq() { printf '%s\n' "$1" | "$PODMAN" exec -i "$CONTAINER" clickhouse-client; }

READY=0
for _ in $(seq 1 30); do
    if "$PODMAN" exec "$CONTAINER" wget -O - http://127.0.0.1:8123/ping; then
        READY=1
        break
    fi
    sleep 2
done
if [ "$READY" -ne 1 ]; then
    "$PODMAN" logs "$CONTAINER" >&2
    fail "scratch ClickHouse did not start"
fi

RESULT="$(chq "$(sql_render ops/gateway-backup-restore-test/restore.sql DB="$DB" NAME="$NAME")")" \
    || fail "RESTORE failed"
grep -q 'RESTORED' <<< "$RESULT" || fail "RESTORE did not report RESTORED: ${RESULT}"

# Every table definition in the archive must exist after the restore.
EXPECTED="$(find "${ARCHIVE}/metadata/${DB}" -type f -name '*.sql' -printf '%f\n' | sed 's/\.sql$//' | sort)"
[ -n "$EXPECTED" ] || fail "archive lists no tables"
TABLES="$(chq "$(sql_render ops/gateway-backup-restore-test/tables.sql DB="$DB")")" || fail "cannot list restored tables"
ACTUAL="$(cut -f1 <<< "$TABLES" | sort)"
[ "$EXPECTED" = "$ACTUAL" ] || fail "restored tables differ from the archive: expected [${EXPECTED}], got [${ACTUAL}]"

while IFS=$'\t' read -r table engine rows; do
    if [[ "$engine" == *MergeTree ]]; then
        CHECK="$(chq "$(sql_render ops/gateway-backup-restore-test/check.sql DB="$DB" TABLE="$table")")" \
            || fail "integrity check of ${table} failed to run"
        [ "$CHECK" = "1" ] || fail "integrity check of ${table} returned: ${CHECK}"
    fi
    case "$table" in
        request_log|usage_log)
            [[ "$rows" =~ ^[1-9][0-9]*$ ]] || fail "${table} restored empty" ;;
    esac
    printf '[restore-test] ok  %-26s %s rows\n' "$table" "$rows"
done <<< "$TABLES"
echo "[restore-test] PASS ${NAME}"
