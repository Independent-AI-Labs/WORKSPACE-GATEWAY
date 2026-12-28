#!/bin/bash
set -euo pipefail

# Behaviour tests for gateway-backup-restore-test.sh with a fake podman.
# No container is started and no real archive is read.

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

pass=0
fail=0
assert_eq() {
    if [ "$2" = "$3" ]; then
        echo "[PASS] $1"
        pass=$((pass + 1))
    else
        echo "[FAIL] $1 -- expected: $2, actual: $3"
        fail=$((fail + 1))
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export FAKE_LOG="$TMP/podman.log"
mkdir -p "$TMP/scratch"
for day in 2026-12-25 2026-12-26; do
    mkdir -p "$TMP/remote/gw-$day/metadata/llm_gateway"
    printf 'x' > "$TMP/remote/gw-$day/.backup"
    for t in request_log usage_log; do printf 'x' > "$TMP/remote/gw-$day/metadata/llm_gateway/$t.sql"; done
done

cat > "$TMP/fake-podman" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$FAKE_LOG"
if [ "$1" != "exec" ] || [ "$2" != "-i" ]; then exit 0; fi
query="$(cat)"
case "$query" in
    *"FROM Disk("*) printf 'id\tRESTORED\n' ;;
    *system.tables*)
        printf 'request_log\tMergeTree\t%s\n' "${FAKE_ROWS:-5}"
        if [ -z "${FAKE_MISSING:-}" ]; then printf 'usage_log\tMergeTree\t7\n'; fi ;;
    *) echo "${FAKE_CHECK:-1}" ;;
esac
EOF
chmod +x "$TMP/fake-podman"

run_drill() {
    : > "$FAKE_LOG"
    RC=0
    OUT="$(cd "$REPO_ROOT" && env "$@" PODMAN="$TMP/fake-podman" GW_BACKUP_DIR="$TMP/remote" \
        GW_RESTORE_SCRATCH="$TMP/scratch" bash res/scripts/lifecycle/gateway-backup-restore-test.sh 2>&1)" || RC=$?
}
count() { local n; n="$(grep -c -- "$1" "$2")" || n=0; printf '%s' "$n"; }

run_drill
assert_eq "drill passes on an intact archive" "0" "$RC"
if [ "$RC" -ne 0 ]; then echo "$OUT"; fi
assert_eq "newest archive is the default" "1" "$(grep -c 'PASS gw-2026-12-26' <<< "$OUT")"
assert_eq "archive is mounted read-only" "1" "$(count 'gw-2026-12-26:ro' "$FAKE_LOG")"
assert_eq "container has no network" "1" "$(count '--network none' "$FAKE_LOG")"
assert_eq "live container is never referenced" "0" "$(count 'gw-clickhouse' "$FAKE_LOG")"
assert_eq "container is removed" "1" "$(count '^rm -f' "$FAKE_LOG")"
assert_eq "scratch directory is removed" "" "$(find "$TMP/scratch" -mindepth 1)"

run_drill FAKE_CHECK=0
assert_eq "failed integrity check fails the drill" "1" "$RC"
assert_eq "failed drill still cleans up" "" "$(find "$TMP/scratch" -mindepth 1)"
run_drill FAKE_ROWS=0
assert_eq "empty request_log fails the drill" "1" "$RC"
run_drill FAKE_MISSING=1
assert_eq "missing table fails the drill" "1" "$RC"

echo ""
echo "test_backup_restore_drill.sh: $pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
    exit 1
fi
