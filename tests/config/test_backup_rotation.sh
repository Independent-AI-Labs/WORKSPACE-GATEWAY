#!/bin/bash
set -euo pipefail

# Behaviour tests for backup rotation (REQ-SECURITY-HARDENING FR-4.5/FR-4.6).
# Runs gateway-ch-backup.sh against temp directories with fake podman/findmnt/df
# commands; no container or real archive is touched.

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BACKUP_SH="$REPO_ROOT/res/scripts/lifecycle/gateway-ch-backup.sh"
# shellcheck source=/dev/null
source "$REPO_ROOT/res/scripts/lib-backup-retention.sh" || exit 1

pass=0
fail=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- expected: $expected, actual: $actual"
        fail=$((fail + 1))
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export FAKE_CH="$TMP/ch"
REMOTE="$TMP/remote"
LOCAL="$FAKE_CH/backups"
mkdir -p "$TMP/bin"

cat > "$TMP/bin/fake-podman" <<'EOF'
#!/bin/bash
set -euo pipefail
cmd="$1"; shift
if [ "$cmd" = "cp" ]; then
    src="${1#*:}"
    cp -r "${src/#\/var\/lib\/clickhouse/$FAKE_CH}" "$2"
    if [ -n "${FAKE_TRUNCATE:-}" ]; then : > "$2/data"; fi
    exit 0
fi
if [ "$1" = "-i" ]; then shift; fi
shift
if [ "$1" = "clickhouse-client" ]; then
    query="$(cat)"
    if [[ "$query" =~ Disk\(\'backups\',\ \'([^\']+)\' ]]; then
        mkdir -p "$FAKE_CH/backups/${BASH_REMATCH[1]}"
        printf 'payload' > "$FAKE_CH/backups/${BASH_REMATCH[1]}/data"
        printf 'manifest' > "$FAKE_CH/backups/${BASH_REMATCH[1]}/.backup"
    fi
    exit 0
fi
args=()
for a in "$@"; do
    # The real container has BusyBox find/df, which reject these.
    case "$a" in
        -printf|--output*|-B1) echo "unrecognized: $a" >&2; exit 1 ;;
    esac
done
for a in "$@"; do args+=("${a/#\/var\/lib\/clickhouse/$FAKE_CH}"); done
exec "${args[@]}"
EOF
cat > "$TMP/bin/findmnt" <<'EOF'
#!/bin/bash
if [ "${*: -1}" = "/" ]; then echo /dev/fakeroot; else echo /dev/fakebackup; fi
EOF
cat > "$TMP/bin/df" <<'EOF'
#!/bin/bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
avail=1000000
if [ "${*: -1}" = "$FAKE_CH" ]; then avail="${FAKE_CH_AVAIL:-1000000}"; fi
echo "/dev/fake 2000000 0 $avail 1% /fake"
EOF
chmod +x "$TMP/bin/fake-podman" "$TMP/bin/findmnt" "$TMP/bin/df"

archive() {
    mkdir -p "$1"
    printf 'payload' > "$1/data"
    printf 'manifest' > "$1/.backup"
}
names() { find "$1" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | paste -sd' '; }
reset() { rm -rf "$FAKE_CH" "$REMOTE"; mkdir -p "$LOCAL" "$REMOTE"; }
run_backup() {
    RC=0
    OUT="$(cd "$REPO_ROOT" && env "$@" PATH="$TMP/bin:$PATH" PODMAN="$TMP/bin/fake-podman" \
        CH_OPS_PASSWORD=x GW_BACKUP_DIR="$REMOTE" GW_BACKUP_KEEP=2 \
        GW_BACKUP_KEEP_WEEKLY=0 GW_BACKUP_KEEP_MONTHLY=0 GW_BACKUP_LOCAL_KEEP=1 \
        bash "$BACKUP_SH" 2>&1)" || RC=$?
}

# --- retention selection ---
dates() { local i; for i in $(seq 0 "$1"); do date -d "2026-12-26 -$i day" +gw-%F; done; }
KEPT="$(dates 250 | backup_retained 7 4 6 | paste -sd' ')"
assert_eq "7 daily + 4 weekly + 6 monthly" \
    "gw-2026-12-26 gw-2026-12-25 gw-2026-12-24 gw-2026-12-23 gw-2026-12-22 gw-2026-12-21 gw-2026-12-20 gw-2026-12-13 gw-2026-12-06 gw-2026-11-30 gw-2026-10-31 gw-2026-09-30 gw-2026-08-31 gw-2026-07-31" \
    "$KEPT"
assert_eq "malformed names are never selected" "gw-2026-12-26" \
    "$(printf 'gw-old\ngw-2026-13-40\ngw-2026-12-26\n' | backup_dated_names 2>&1 | grep -v ignoring)"

TODAY="$(date +gw-%F)"
D1="$(date -d '-1 day' +gw-%F)"
D2="$(date -d '-2 day' +gw-%F)"

# --- normal run: archive what is missing, rotate both sides ---
reset
archive "$LOCAL/$D1"; archive "$LOCAL/$D2"; archive "$LOCAL/pre-recalc-1"
archive "$REMOTE/$D2"; mkdir "$REMOTE/gw-manual"
run_backup
assert_eq "normal run succeeds" "0" "$RC"
if [ "$RC" -ne 0 ]; then echo "$OUT"; fi
assert_eq "local keeps only the newest archive" "$TODAY" "$(names "$LOCAL")"
assert_eq "remote keeps 2 daily, pre-recalc and unknown names" \
    "$(printf '%s\n' "$D1" "$TODAY" gw-manual pre-recalc-1 | sort | paste -sd' ')" "$(names "$REMOTE")"
run_backup
assert_eq "same-day rerun succeeds" "0" "$RC"
assert_eq "same-day rerun reuses the archive" "1" "$(grep -c 'copy-out only' <<< "$OUT")"

# --- bad copy: job fails, source and earlier copies survive ---
reset
archive "$LOCAL/$D1"; archive "$LOCAL/$D2"; archive "$REMOTE/$D1"
run_backup FAKE_TRUNCATE=1
assert_eq "mismatched copy fails the job" "1" "$RC"
assert_eq "mismatched copy keeps every local archive" "$D2 $D1" "$(names "$LOCAL")"
assert_eq "mismatched copy is never published" "false" \
    "$(if [ -e "$REMOTE/$D2" ]; then echo true; else echo false; fi)"

# --- unfinished local archive is left alone ---
reset
archive "$LOCAL/$D1"; mkdir "$LOCAL/$D2"
run_backup
assert_eq "unfinished archive does not fail the job" "0" "$RC"
assert_eq "unfinished archive is not deleted" "$D2 $TODAY" "$(names "$LOCAL")"

# --- low space: refuse before creating anything ---
reset
archive "$REMOTE/$D1"
run_backup FAKE_CH_AVAIL=0
assert_eq "low space fails the job" "1" "$RC"
assert_eq "low space reports the cause" "1" "$(grep -c 'not enough space on the ClickHouse volume' <<< "$OUT")"
assert_eq "low space creates nothing" "" "$(names "$LOCAL")"
assert_eq "low space prunes nothing" "$D1" "$(names "$REMOTE")"

echo ""
echo "test_backup_rotation.sh: $pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
    exit 1
fi
