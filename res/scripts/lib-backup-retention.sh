#!/bin/bash
# Pure helpers for ClickHouse backup rotation (sourced by
# res/scripts/lifecycle/gateway-ch-backup.sh). Nothing here deletes anything.

# backup_retained DAILY WEEKLY MONTHLY
# Reads gw-YYYY-MM-DD names on stdin and prints the names to keep, newest
# first: the newest DAILY archives, plus the newest archive of each of the
# newest WEEKLY ISO weeks and MONTHLY calendar months that have one.
# Names that are not gw-<valid date> are ignored, so callers never prune them.
backup_retained() {
    local daily="$1" weekly="$2" monthly="$3"
    local name day week month keep
    local n_day=0 n_week=0 n_month=0 last_week="" last_month=""
    local -a names=()
    mapfile -t names < <(backup_dated_names | sort -r)
    for name in "${names[@]}"; do
        day="${name#gw-}"
        week="$(date -d "$day" +%G-%V)"
        month="${day%-*}"
        keep=0
        if [ "$n_day" -lt "$daily" ]; then
            n_day=$((n_day + 1))
            keep=1
        fi
        if [ "$week" != "$last_week" ]; then
            last_week="$week"
            if [ "$n_week" -lt "$weekly" ]; then
                n_week=$((n_week + 1))
                keep=1
            fi
        fi
        if [ "$month" != "$last_month" ]; then
            last_month="$month"
            if [ "$n_month" -lt "$monthly" ]; then
                n_month=$((n_month + 1))
                keep=1
            fi
        fi
        if [ "$keep" -eq 1 ]; then
            printf '%s\n' "$name"
        fi
    done
}

# Filters stdin down to well-formed gw-YYYY-MM-DD names with a real date.
backup_dated_names() {
    local name day parsed
    while IFS= read -r name; do
        [[ "$name" =~ ^gw-[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
        day="${name#gw-}"
        if parsed="$(date -d "$day" +%F 2>&1)" && [ "$parsed" = "$day" ]; then
            printf '%s\n' "$name"
        else
            echo "[backup-retention] ignoring invalid date: ${name}" >&2
        fi
    done
}

# Reads `df -P -k <path>` on stdin and prints the available bytes.
backup_df_avail() {
    awk 'NR == 2 { printf "%.0f\n", $4 * 1024; found = 1 } END { exit !found }'
}

# Sums one file size per line on stdin into "<count> <bytes>".
backup_sum_sizes() {
    awk '{ n += 1; b += $1 } END { printf "%d %.0f\n", n, b }'
}
