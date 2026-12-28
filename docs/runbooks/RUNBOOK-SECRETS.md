# RUNBOOK-SECRETS: Credential Inventory and Rotation

**Date:** 2026-09-20
**Status:** Active
**Type:** Runbook

---

## Purpose

Inventory, generation, and rotation of every secret the gateway stack
consumes, plus the nightly ClickHouse backup job.

Two independent secret files exist, one per stack, so neither can
re-provision the other:

| File | Stack | Template | Consumers |
|------|-------|----------|-----------|
| `.env` | dev (`docker-compose.yml`) | `.env.example` | dev containers, `make ch-provision`/`test`, `gateway-apply.sh`, dev systemd units |
| `.env.prod` | prod (`docker-compose.prod.yml`) | `.env.prod.example` | prod containers, `gateway-prod.sh` (build/start/verify) |

Both are gitignored and MUST be `chmod 600`. Templates carry example values
only. A dev edit to `.env` never reaches prod, and vice versa; rotate each
stack by editing its own file and restarting that stack's consumers.

## Inventory

| Variable | Consumed by | Notes |
|----------|-------------|-------|
| `ADMIN_KEY` | APISIX Admin API | MUST be a random 32-hex value  -  the public APISIX demo key is forbidden |
| `OPENCODE_API_KEY` | key-resolver upstream | Rotate at provider when exposed |
| `OPENBAO_TOKEN` | key-resolver / scripts | OpenBao service token |
| `GRAFANA_ADMIN_PASSWORD` | Grafana | Strong value; never `admin` |
| `GRAFANA_EDGE_CIDR` | `GF_AUTH_PROXY_WHITELIST` | pinned edge proxy `10.99.60.2/32` + `127.0.0.1/32` |
| `CLICKHOUSE_PASSWORD` | CH `default` user | Strong; localhost-only user |
| `CH_GRAFANA_RO_PASSWORD` | Grafana datasource | readonly account |
| `CH_VECTOR_PASSWORD` | Vector sink | insert-only account |
| `CH_APISIX_PASSWORD` | sse-usage (`CH_APISIX_PASSWORD` env into apisix) | insert-only account |
| `CH_MIGRATOR_PASSWORD` | migrate DSN | DDL account |
| `CH_OPS_PASSWORD` | host scripts (`ops_admin`) | full account  -  guard like root |
| `ETCD_ROOT_PASSWORD` | etcd bootstrap | keep only for `make etcd-auth-init` |
| `ETCD_GW_USER` / `ETCD_GW_PASSWORD` | APISIX → etcd | non-root, `/apisix` prefix only |

## Generation

```bash
openssl rand -hex 16   # ADMIN_KEY-style
openssl rand -base64 24 # passwords
```

## Rotation procedure

1. Append new values to `.env` (keep old values until step 4 verifies).
2. Re-provision ClickHouse users (idempotent, updates passwords in place):
   ```bash
   make ch-provision
   ```
3. Restart consumers of each rotated credential:
   ```bash
   make gw-restart-service SVC=vector
   make gw-restart-service SVC=grafana
   make gw-restart-service SVC=apisix   # CH_APISIX_PASSWORD, etcd creds
   ```
   `GRAFANA_ADMIN_PASSWORD` is special: `GF_SECURITY_ADMIN_PASSWORD` is read
   only when Grafana first initializes its database. On an existing
   `grafana-data` volume a restart does NOT apply a rotated value, so set it
   in place after restarting (`PUT /api/admin/users/1/password` as the current
   admin, or `grafana-cli admin reset-admin-password`); wiping `grafana-data`
   re-seeds from `.env` but loses Grafana state. Integration tests read
   `GRAFANA_ADMIN_PASSWORD` from `.env` (never the `admin` default).
4. Verify: `make gw-verify`, dashboards render, live traffic writes
   `request_log`/`usage_log`:

   ```bash
   curl -u "$CH_OPS_USER:$CH_OPS_PASSWORD" -s 'http://127.0.0.1:8123/' \
     --data 'SELECT count() FROM llm_gateway.request_log' --database llm_gateway
   ```
5. Provider-side rotations (`OPENCODE_API_KEY`): rotate at the provider
   first, update `.env`, then restart apisix.
6. etcd credential rotation: run `make etcd-auth-init` (re-binds
   `ETCD_GW_USER`), restart apisix.

### Prod stack

Prod reads `.env.prod` only. Rotate it by editing `.env.prod`, then
`make gw-prod-redeploy` (guarded: stop + start + verify). This bounces the
prod data plane, so schedule it; `make gw-prod-stop` is refused without
`CONFIRM=1`. `make etcd-auth-init` re-binds the prod etcd user from
`.env.prod` when `gw-prod-etcd` is running. Prod ClickHouse users are
re-provisioned on `gw-prod-redeploy` start.

## ClickHouse backups

Nightly (systemd timer `gateway-ch-backup.timer`, unit in
[`res/systemd/templates/`](../../res/systemd/templates/)): the
`BACKUP DATABASE llm_gateway TO File('/backups/<date>')` statement, then the
archive is copied straight out of the container to the configured destination,
verified by file count and bytes, and older archives are pruned on both sides.
Local archives are only removed after their copy is verified.

All variables are required (REQ-SECURITY-HARDENING FR-4.5/FR-4.6); the job
reads them from `.env` and carries no built-in path.

| Env var (`.env`) | Example | Meaning |
|------------------|---------|---------|
| `GW_BACKUP_DIR` | `/mnt/ws-backup/workspace-gateway` | Backup destination root; MUST be on a mount separate from `/` (off the encrypted root). |
| `GW_BACKUP_KEEP` | `7` | Newest daily `gw-*` archives kept in `GW_BACKUP_DIR`. |
| `GW_BACKUP_KEEP_WEEKLY` | `4` | Weekly archives kept (newest of each ISO week). |
| `GW_BACKUP_KEEP_MONTHLY` | `6` | Monthly archives kept (newest of each month). |
| `GW_BACKUP_LOCAL_KEEP` | `1` | Newest `gw-*` archives left on the ClickHouse volume. |

`pre-recalc-*` archives (cost recalculation) are copied out by the next nightly
run, removed from the ClickHouse volume, and never pruned from `GW_BACKUP_DIR`;
delete those by hand. `res/scripts/lifecycle/gateway-backup-cleanup.sh` is the
manual cleanup tool: it does NOT check for copies, so preview with `--dry-run`.
The Grafana rule `gw-storage-free` alerts below 20% free on the volume.

The job proves `GW_BACKUP_DIR` sits on a mount other than `/` and accepts
writes, then exits non-zero (always logged, REQ-SECURITY-HARDENING NFR-1.4)
without writing an archive when either check fails (FR-4.6).

**Operator provisioning (AUDIT-PROVISIONING-2026-11-29):** `/mnt/ws-backup`
is currently NOT a mount - it is a root-owned directory on the encrypted
root, so the nightly job has failed since 2026-11-09. Provision the backup
disk (fstab entry mounted at `/mnt/ws-backup`, writable by the agent user)
and re-run `make gw-backup`. Until then, container-local backups on ws-fast
are the only copies (same disk as live data - not a real backup). The
Grafana rule `gw-backup-freshness` alerts when no successful backup is
younger than 36 h.

**Secrets at rest:** OpenBao and etcd data are bind-mounted from
`~/.local/share/gateway-secrets/{openbao,etcd}` on the LUKS-encrypted root
(mode 0700). OpenBao's file backend does not self-encrypt; the disk boundary
provides encryption at rest. Never move these onto ws-fast.

Make targets:

| Target | Action |
|--------|--------|
| `make gw-backup` | Run the backup now (same script/env the timer uses). |
| `make gw-backup-status` | Read-only: destination, filesystem, retention, archives on disk. |
| `make gw-install-timers` | (Re)render + enable all maintenance timers, including `gateway-ch-backup.timer`. |

Restore drill (quarterly). It loads an archive into a throwaway container on
ws-fast, compares the table list, checks checksums, then removes everything.
The archive is mounted read-only and live ClickHouse is not touched:

```bash
make gw-backup-restore-test                      # newest archive
make gw-backup-restore-test NAME=gw-YYYY-MM-DD   # a specific one
```

## Verification

- `gitleaks` clean on the repo (CI)  -  `.env` is gitignored and the
  WORKSPACE-CI `ci_scan_secrets` wrapper allowlists every git-ignored path, so
  no `.env` content is scanned.
- `stat -c %a .env` → `600`.
- After rotation: no auth errors in `make gw-logs SVC=vector` /
  `SVC=apisix` / `SVC=grafana` for 15 minutes of live traffic.
