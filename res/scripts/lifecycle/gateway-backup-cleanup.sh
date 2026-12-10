#!/bin/bash
set -euo pipefail

# Operator cleanup of container-local ClickHouse backups on ws-fast.
# Removes backup archives older than N days (default 3) from the ClickHouse
# volume's backups dir. Counts archives/files and reports total size.
#
# These archives are uid 100100 (container user); run with sudo:
#   sudo res/scripts/lifecycle/gateway-backup-cleanup.sh --dry-run
#   sudo res/scripts/lifecycle/gateway-backup-cleanup.sh
#
# Flags:
#   --dry-run     preview only; list targets, counts and total size, delete nothing
#   --days N      retention window in days (default 3); archives older than N days go
#   --dir PATH    backups dir (default: ws-fast docker_clickhouse-data volume)
#   --help        this help

DAYS=3
DRY_RUN=0
BACKUP_DIR="/mnt/ws-fast/containers/storage/volumes/docker_clickhouse-data/_data/backups"

usage() {
    cat <<'EOF'
Usage: gateway-backup-cleanup.sh [--dry-run] [--days N] [--dir PATH]

  --dry-run   preview only; list targets, counts and total size, delete nothing
  --days N    retention window in days (default 3); archives older than N days go
  --dir PATH  backups dir (default: ws-fast docker_clickhouse-data volume)
  --help      this help

Run with sudo (archives are owned by the container user, uid 100100).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --days) DAYS="${2:?--days needs a value}"; shift 2 ;;
        --dir) BACKUP_DIR="${2:?--dir needs a value}"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "unknown flag: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$DAYS" in
    ''|*[!0-9]*) echo "--days must be a positive integer, got '${DAYS}'" >&2; exit 2 ;;
esac
if [ "$DAYS" -lt 1 ]; then
    echo "--days must be >= 1, got ${DAYS}" >&2; exit 2
fi

if [ ! -d "$BACKUP_DIR" ]; then
    echo "backups dir absent: ${BACKUP_DIR}" >&2
    exit 1
fi

# "older than N days" => find -mtime +(N-1) (age > N*24h).
CUTOFF=$((DAYS - 1))

mapfile -d '' TARGETS < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
        \( -name 'gw-*' -o -name 'pre-recalc-*' \) \
        -mtime +"$CUTOFF" -print0
)

echo "backups dir: ${BACKUP_DIR}"
echo "retention:   keep newest ${DAYS} day(s); remove older"
if [ "$DRY_RUN" -eq 1 ]; then
    MODE="dry-run"
else
    MODE="LIVE"
fi
echo "mode:        ${MODE}"

if [ "${EUID}" -ne 0 ]; then
    echo "WARNING: not root; archives are uid 100100. Counts/sizes will be" >&2
    echo "         incomplete and deletion will fail. Re-run with sudo." >&2
fi

if [ "${#TARGETS[@]}" -eq 0 ]; then
    echo "nothing to clean (0 archives older than ${DAYS} days)"
    exit 0
fi

mapfile -d '' FILES < <(find "${TARGETS[@]}" -type f -print0)
FILE_COUNT="${#FILES[@]}"

BYTES=0
for dir in "${TARGETS[@]}"; do
    read -r b _ < <(du -sb -- "$dir")
    BYTES=$((BYTES + b))
done
mapfile -t DU_TOTAL < <(du -sch -- "${TARGETS[@]}")
HUMAN="${DU_TOTAL[-1]%%$'\t'*}"

echo
echo "archives to remove: ${#TARGETS[@]}"
echo "files to remove:    ${FILE_COUNT}"
echo "total size:         ${HUMAN} (${BYTES} bytes)"
echo
for dir in "${TARGETS[@]}"; do
    read -r sz _ < <(du -sh -- "$dir")
    printf '  %s  %10s  %s\n' \
        "$(date -r "$dir" '+%Y-%m-%d %H:%M')" "$sz" "$(basename "$dir")"
done

if [ "$DRY_RUN" -eq 1 ]; then
    echo
    echo "[dry-run] no changes made"
    exit 0
fi

echo
for dir in "${TARGETS[@]}"; do
    rm -rf -- "${dir:?}"
    echo "removed $(basename "$dir")"
done
echo "done: freed ${HUMAN} (${BYTES} bytes), ${FILE_COUNT} files across ${#TARGETS[@]} archives"
