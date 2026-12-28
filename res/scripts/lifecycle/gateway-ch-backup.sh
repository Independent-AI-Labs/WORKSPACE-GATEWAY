#!/bin/bash
set -euo pipefail

# Nightly ClickHouse backup (REQ-SECURITY-HARDENING FR-4.5/FR-4.6, systemd unit
# res/systemd/templates/gateway-ch-backup.{service,timer}.j2).
#   0. prove GW_BACKUP_DIR is a distinct writable mount; take the lock
#   1. archive + rotate what is already on the container-local `backups` disk
#   2. check free space, then run the native BACKUP
#   3. copy out under a temporary name, verify file count + bytes, rename
#   4. rotate local archives again, then prune GW_BACKUP_DIR
# A local archive is only deleted once its copy is verified. pre-recalc-*
# archives are copied out too and never pruned from GW_BACKUP_DIR.
#
# Env (required; from .env via systemd EnvironmentFile):
#   CH_OPS_PASSWORD         ClickHouse ops credential.
#   GW_BACKUP_DIR           destination root (a mount distinct from /).
#   GW_BACKUP_KEEP          newest daily archives kept in GW_BACKUP_DIR.
#   GW_BACKUP_KEEP_WEEKLY   weekly archives kept (newest of each ISO week).
#   GW_BACKUP_KEEP_MONTHLY  monthly archives kept (newest of each month).
#   GW_BACKUP_LOCAL_KEEP    newest gw-* archives kept on the ClickHouse volume.

CONTAINER="${CLICKHOUSE_CONTAINER:-gw-clickhouse}"
PODMAN="${PODMAN:-${PODMAN_PATH:-podman}}"

fail() { echo "[ch-backup] ERROR: $*" >&2; exit 1; }

: "${CH_OPS_PASSWORD:?CH_OPS_PASSWORD not set (systemd EnvironmentFile=.env)}"
: "${GW_BACKUP_DIR:?GW_BACKUP_DIR not set (systemd EnvironmentFile=.env)}"
: "${GW_BACKUP_KEEP:?GW_BACKUP_KEEP not set (systemd EnvironmentFile=.env)}"
: "${GW_BACKUP_KEEP_WEEKLY:?GW_BACKUP_KEEP_WEEKLY not set (systemd EnvironmentFile=.env)}"
: "${GW_BACKUP_KEEP_MONTHLY:?GW_BACKUP_KEEP_MONTHLY not set (systemd EnvironmentFile=.env)}"
: "${GW_BACKUP_LOCAL_KEEP:?GW_BACKUP_LOCAL_KEEP not set (systemd EnvironmentFile=.env)}"
CH_OPS_USER="${CH_OPS_USER:-ops_admin}"
CH_DATA="/var/lib/clickhouse"
LOCAL_DIR="${CH_DATA}/backups"

require_count() {
    local name="$1" min="$2" value="${!1}"
    case "$value" in
        ''|*[!0-9]*) fail "${name} must be an integer, got '${value}'" ;;
    esac
    if [ "$value" -lt "$min" ]; then
        fail "${name} must be >= ${min}, got ${value}"
    fi
}
require_count GW_BACKUP_KEEP 1
require_count GW_BACKUP_KEEP_WEEKLY 0
require_count GW_BACKUP_KEEP_MONTHLY 0
require_count GW_BACKUP_LOCAL_KEEP 1

_SELF="${BASH_SOURCE[0]}"
case "$_SELF" in
    /proc/*) _SELF="${SHG_SCRIPT_PATH:-$_SELF}" ;;
esac
REPO_ROOT="$(cd "$(dirname "$_SELF")/../../.." && pwd)"
# /proc/fd execution (test runners) leaves SHG_SCRIPT_PATH unset; use the
# caller's working directory when it is the repo root.
if [ ! -f "$REPO_ROOT/res/scripts/lib-sql.sh" ] && [ -f "$PWD/res/scripts/lib-sql.sh" ]; then
    REPO_ROOT="$PWD"
fi
export REPO_ROOT
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-sql.sh" || exit 1
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-backup-retention.sh" || exit 1

DATE="$(date +%F)"
NAME="gw-${DATE}"

chq() {
    printf '%s\n' "$1" | "$PODMAN" exec -i "$CONTAINER" clickhouse-client \
        --user "$CH_OPS_USER" --password "$CH_OPS_PASSWORD" --multiquery
}

in_ch() { "$PODMAN" exec "$CONTAINER" "$@"; }

# The container ships BusyBox: no `find -printf`, no `df --output`.
# Archive names on the container-local disk / in GW_BACKUP_DIR matching a glob.
local_names() {
    in_ch find "$LOCAL_DIR" -mindepth 1 -maxdepth 1 -type d -name "$1" | sed 's|.*/||'
}
remote_names() {
    find "$GW_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name "$1" -printf '%f\n'
}

# "<files> <bytes>" of one archive.
local_stats() { in_ch find "${LOCAL_DIR}/$1" -type f -exec stat -c %s {} + | backup_sum_sizes; }
dir_stats() { find "$1" -type f -printf '%s\n' | backup_sum_sizes; }

# ClickHouse writes the .backup manifest last, so its presence marks a
# finished archive. Unlike system.backups this survives a server restart.
local_complete() {
    local found
    found="$(in_ch find "${LOCAL_DIR}/$1" -maxdepth 1 -type f -name .backup)" \
        || fail "cannot inspect local archive $1"
    [ -n "$found" ]
}

# True when GW_BACKUP_DIR holds a copy with the same file count and bytes.
copy_verified() {
    local name="$1" src dst
    [ -f "${GW_BACKUP_DIR}/${name}/.backup" ] || return 1
    src="$(local_stats "$name")" || fail "cannot measure local archive ${name}"
    dst="$(dir_stats "${GW_BACKUP_DIR}/${name}")" || fail "cannot measure copy of ${name}"
    [ "$src" = "$dst" ]
}

# Copy one finished archive out. An existing copy is replaced only after the
# new one is complete and verified.
copy_out() {
    local name="$1" partial="${GW_BACKUP_DIR}/.partial-$1" dest="${GW_BACKUP_DIR}/$1"
    local src dst avail
    src="$(local_stats "$name")" || fail "cannot measure local archive ${name}"
    rm -rf "${partial:?}"
    avail="$(df -P -k "$GW_BACKUP_DIR" | backup_df_avail)" \
        || fail "cannot read free space in ${GW_BACKUP_DIR}"
    if [ "$avail" -lt "${src#* }" ]; then
        fail "not enough space in ${GW_BACKUP_DIR} for ${name}: need ${src#* } bytes, have ${avail}"
    fi
    "$PODMAN" cp "${CONTAINER}:${LOCAL_DIR}/${name}" "$partial" || fail "copy of ${name} failed"
    dst="$(dir_stats "$partial")" || fail "cannot measure copy of ${name}"
    if [ "$src" != "$dst" ]; then
        fail "copy of ${name} does not match (files bytes: source ${src}, copy ${dst}); source kept"
    fi
    rm -rf "${dest:?}"
    mv "$partial" "$dest" || fail "cannot rename ${partial}"
    echo "[ch-backup] wrote ${dest} (files bytes: ${dst})"
}

ensure_copied() {
    if ! copy_verified "$1"; then
        copy_out "$1"
    fi
}

local_remove() {
    in_ch rm -rf "${LOCAL_DIR}/${1:?}" || fail "cannot remove local archive $1"
    echo "[ch-backup] pruned local $1"
}

# Keep the newest GW_BACKUP_LOCAL_KEEP gw-* archives; archive then drop the
# rest, plus every finished pre-recalc-* archive.
rotate_local() {
    local listed name
    local -a dated=() recalc=()
    listed="$(local_names 'gw-*')" || fail "cannot list local archives"
    mapfile -t dated < <(printf '%s\n' "$listed" | backup_dated_names | sort -r)
    listed="$(local_names 'pre-recalc-*')" || fail "cannot list local pre-recalc archives"
    if [ -n "$listed" ]; then
        mapfile -t recalc <<< "$listed"
    fi
    for name in "${dated[@]:$GW_BACKUP_LOCAL_KEEP}" "${recalc[@]}"; do
        if ! local_complete "$name"; then
            echo "[ch-backup] WARN: ${name} is unfinished; left in place" >&2
            continue
        fi
        ensure_copied "$name"
        local_remove "$name"
    done
}

# Refuse to start a backup the ClickHouse volume cannot hold: newest archive
# size + 20%.
check_local_space() {
    local listed newest stats need avail
    listed="$(remote_names 'gw-*')" || fail "cannot list ${GW_BACKUP_DIR}"
    newest="$(printf '%s\n' "$listed" | backup_retained 1 0 0)"
    if [ -z "$newest" ]; then
        echo "[ch-backup] no earlier archive; skipping the space estimate"
        return 0
    fi
    stats="$(dir_stats "${GW_BACKUP_DIR}/${newest}")" || fail "cannot measure ${newest}"
    need=$(( ${stats#* } * 12 / 10 ))
    avail="$(in_ch df -P -k "$CH_DATA" | backup_df_avail)" \
        || fail "cannot read free space on the ClickHouse volume"
    if [ "$avail" -lt "$need" ]; then
        fail "not enough space on the ClickHouse volume: need ${need} bytes, have ${avail}"
    fi
}

# --- 0. Preflight: destination must be a separate, writable mount ---
ROOT_SRC="$(findmnt -no SOURCE /)"
# Resolve the mount of the nearest existing ancestor BEFORE creating anything:
# an unprovisioned destination must fail with a clear message, not a raw
# mkdir permission error (AUDIT-PROVISIONING-2026-11-29 item 1).
PROBE="$GW_BACKUP_DIR"
while [ ! -e "$PROBE" ] && [ "$PROBE" != "/" ]; do
    PROBE="$(dirname "$PROBE")"
done
PROBE_SRC="$(findmnt -no SOURCE --target "$PROBE")"
if [ -z "$PROBE_SRC" ]; then
    fail "cannot resolve the filesystem for GW_BACKUP_DIR=${GW_BACKUP_DIR}"
fi
if [ "$PROBE_SRC" = "$ROOT_SRC" ]; then
    fail "GW_BACKUP_DIR=${GW_BACKUP_DIR} is on the root filesystem (${ROOT_SRC}); mount the backup destination first (RUNBOOK-SECRETS)"
fi
mkdir -p "$GW_BACKUP_DIR" || fail "cannot create GW_BACKUP_DIR=${GW_BACKUP_DIR}"
DEST_SRC="$(findmnt -no SOURCE --target "$GW_BACKUP_DIR")"
if [ -z "$DEST_SRC" ]; then
    fail "cannot resolve the filesystem for GW_BACKUP_DIR=${GW_BACKUP_DIR}"
fi
if [ "$DEST_SRC" = "$ROOT_SRC" ]; then
    fail "GW_BACKUP_DIR=${GW_BACKUP_DIR} is on the root filesystem (${ROOT_SRC}); backups must land on a separate mount"
fi
if ! touch "${GW_BACKUP_DIR}/.gw-write-test"; then
    fail "GW_BACKUP_DIR=${GW_BACKUP_DIR} is not writable by $(id -un)"
fi
rm -f "${GW_BACKUP_DIR}/.gw-write-test"
exec 9> "${GW_BACKUP_DIR}/.gw-backup.lock"
flock -n 9 || fail "another backup run holds ${GW_BACKUP_DIR}/.gw-backup.lock"

# --- 1. Free the ClickHouse volume before adding to it ---
rotate_local

# --- 2. Create the backup in the container (idempotent) ---
# system.backups is a non-persistent view: an empty status only means this
# server process has not run the backup, so the manifest decides.
STATUS="$(chq "$(sql_render ops/gateway-ch-backup/status.sql NAME="$NAME")")" \
    || fail "cannot read backup status from ClickHouse"
if [ "$STATUS" = "CREATING_BACKUP" ]; then
    fail "${NAME} is still being created"
fi
EXISTING="$(local_names "$NAME")" || fail "cannot list local archives"
if [ -n "$EXISTING" ]; then
    if { [ -n "$STATUS" ] && [ "$STATUS" != "BACKUP_CREATED" ]; } || ! local_complete "$NAME"; then
        local_remove "$NAME"
        EXISTING=""
    fi
fi
if [ -n "$EXISTING" ]; then
    echo "[ch-backup] ${NAME} already exists; copy-out only"
else
    check_local_space
    echo "[ch-backup] creating ${NAME}"
    chq "$(sql_render ops/gateway-ch-backup/backup.sql NAME="$NAME")"
    local_complete "$NAME" || fail "${NAME} has no .backup manifest after BACKUP"
fi

# --- 3. Copy the finished archive out of the container ---
ensure_copied "$NAME"

# --- 4. Retention ---
rotate_local
REMOTE="$(remote_names 'gw-*')" || fail "cannot list ${GW_BACKUP_DIR}"
DATED="$(printf '%s\n' "$REMOTE" | backup_dated_names)"
RETAINED="$(printf '%s\n' "$DATED" | backup_retained \
    "$GW_BACKUP_KEEP" "$GW_BACKUP_KEEP_WEEKLY" "$GW_BACKUP_KEEP_MONTHLY")"
if ! grep -qxF "$NAME" <<< "$RETAINED"; then
    fail "retention would drop ${NAME}; nothing pruned"
fi
while IFS= read -r OLD; do
    if ! grep -qxF "$OLD" <<< "$RETAINED"; then
        rm -rf "${GW_BACKUP_DIR:?}/${OLD:?}"
        echo "[ch-backup] pruned ${GW_BACKUP_DIR}/${OLD}"
    fi
done <<< "$DATED"
echo "[ch-backup] done"
