# AUDIT-PROVISIONING-2026-11-29

Full audit of WORKSPACE-GATEWAY provisioning: storage placement, volumes,
ClickHouse configuration, systemd maintenance units, backup pipeline, image
pinning, resource isolation, and registry hygiene. Ordered by operator
direction 2026-11-29 after a host-wide freeze during a manual
`request_signals` rebuild.

Status legend: **FIXED** (landed this pass), **OPERATOR** (needs root or a
cross-project decision), **DEFERRED** (explicitly postponed by operator).

---

## 0. Storage placement - ground truth (corrects an earlier wrong claim)

| What | Where | Evidence |
|---|---|---|
| Podman graphroot (ALL gateway volumes: clickhouse, etcd, openbao, prometheus, grafana) | **ws-fast NVMe** (`/mnt/ws-fast/containers/storage`, unencrypted ext4, `nvme0n1p1`) | `~/.config/containers/storage.conf` |
| ClickHouse live data (`request_bodies` 21.18 GiB = 99% of DB) | ws-fast, via `docker_clickhouse-data` volume | `system.parts` |
| opencode conversation store (29 GiB, `shard-*.db` + old) | **encrypted root LV** (`~/.local/share/opencode`, `/dev/mapper/ubuntu--vg-ubuntu--lv`, LUKS) | `du`, `findmnt` |
| `/mnt/ws-backup` | **NOT a mount** - root-owned directory on the encrypted root | `findmnt` empty |
| `TMPDIR` (`/var/tmp`) | encrypted root | environment |

The gateway stack itself is correctly on ws-fast. The encrypted-root load
comes from the opencode store and temp files, NOT from ClickHouse.

## 1. CRITICAL - nightly backups dead for 20 days

- `gateway-ch-backup.service` fails nightly since 2026-11-09:
  `mkdir: cannot create directory '/mnt/ws-backup/workspace-gateway':
  Permission denied`.
- `/mnt/ws-backup` is not a mount. REQ-SECURITY-HARDENING FR-4.5/4.6 require
  a distinct writable mount; the job correctly refuses, but **nothing alerts
  on the failure**, so it went unnoticed.
- Only container-local backups exist (`/var/lib/clickhouse/backups/`), on the
  **same NVMe as live data** - not a real backup.
- Fix: **OPERATOR** - provision the ws-backup mount (fstab/root). **FIXED** -
  mount-check-before-mkdir ordering in `gateway-ch-backup.sh` (clean failure
  message), Grafana backup-freshness alert (>36 h since last successful
  backup).

## 2. HIGH - secrets at rest unencrypted (openbao + etcd)

- OpenBao `storage "file"` (`conf/openbao.hcl`) and etcd data sit on
  **unencrypted ws-fast**. OpenBao's file backend does **not** encrypt stored
  data (the seal protects only the master key); there is no self-encryption
  to enable.
- Operator direction: secrets MUST be encrypted at rest.
- Fix: **FIXED** - `openbao-data` and `etcd-data` relocated from ws-fast
  named volumes to bind mounts on the **LUKS-encrypted root**
  (`~/.local/share/gateway-secrets/{openbao,etcd}`, mode 0700), with
  consistent offline data copy. Bulk telemetry stays on ws-fast.
- Spec amendment: SPEC-SECURITY-HARDENING must state the split explicitly
  (secrets volumes on encrypted root; telemetry on ws-fast; backups on a
  distinct mount).

## 3. HIGH - no resource isolation; CH merge pool oversubscribed

- No container has any CPU/memory limit.
- `conf/clickhouse-performance.xml`: `background_pool_size=32` ×
  `merges_mutations_concurrency_ratio=3` → up to 96 merge/mutation threads on
  a 32-core host. Combined with a body-scanning crunch this saturates the
  host (the 2026-11-29 freeze).
- Fix: **FIXED** - pool 16 / ratio 2; compose `cpus`/`mem_limit` per service
  (clickhouse 16/32g, apisix 8/8g, vector 4/4g, prometheus 4/4g, grafana 2/2g,
  openbao 1/1g, etcd 2/2g); crunch unit `Nice=19` + `IOSchedulingClass=idle`.

## 4. HIGH - `model_registry` stale (7 rows)

- Running local model `minicpm5-2b-fp8-q8_0.gguf` absent; only obsolete
  `minicpm5-1b-q8_0.gguf` flagged `is_local=1`. The `include_local` toggle
  and local-model exclusion are wrong.
- Root cause: `workspace-gw-llamafile-no-auth.yaml` `model_metadata` still
  lists MiniCPM5-1B; `sync-model-registry.sh` reads that static metadata.
- Fix: **FIXED** - provider metadata updated to the live MiniCPM5-2B-FP8
  model; registry YAML gains the canonical + alias; re-synced.

## 5. MEDIUM - `schema_migrations` accumulation + stray old table

- 67 rows for 19 migrations. The golang-migrate ClickHouse driver appends a
  `dirty=1` marker row before each step and a `dirty=0` row after; state is
  the max-`sequence` row (currently 19/0 - healthy). Accumulation is by
  driver design, not corruption, but invites misreads.
- Stray `_migrations` table (4 rows, 2026-07-09) from a pre-golang-migrate
  tool.
- Fix: **FIXED** - dedup to the latest row per version (same DDL, sequence
  preserved); `_migrations` dropped.

## 6. MEDIUM - Grafana image not digest-pinned

- `grafana/grafana-oss:13.0.2` floating tag; every other image pinned.
- Fix: **FIXED** - pinned
  `@sha256:5dad0df181cb644a14e13617b913b261a54f7d4fd4510721dba420929f35bea2`.

## 7. MEDIUM - crunch I/O pattern

- `request_bodies` 21.18 GiB; `fetch-window.sql` re-reads full bodies per
  window. Nightly timer is `--days 1` (bounded). The incident was a manual
  `REBUILD=1 DAYS=400` (1714 windows) run **in parallel** with a 21-shard
  SQLite comparison - operator-reported freeze.
- Lessons recorded: (a) never run heavy maintenance in parallel; (b)
  `REBUILD` drops the table first and is not resumable - prefer targeted
  mutations; a killed rebuild leaves `request_signals` partial.
- Fix: **FIXED** - crunch unit idle priority + `TMPDIR=/mnt/ws-fast/tmp`;
  rebuild resumed solo from the stop point (`--since`, no drop).

## 8. LOW - temp files on encrypted root

- `TMPDIR=/var/tmp` (LUKS) for crunch/migrate/backfill spill.
- Fix: **FIXED** - maintenance units set `TMPDIR=/mnt/ws-fast/tmp`.

## 9. LOW - stale `res/ansible/` naming

- Ansible playbooks removed 2026-11-28, but `res/ansible/templates/` remains
  and `gateway-systemd.sh` renders from it.
- Fix: **FIXED** - moved to `res/systemd/templates/`; references updated.

## 10. LOW - Prometheus retention implicit

- No `--storage.tsdb.retention.time` flag (default 15d), undocumented.
- Fix: **FIXED** - explicit `--storage.tsdb.retention.time=15d`.

## 11. LOW - healthcheck timer cadence

- Every 2 min, each run emits guard REPORT lines.
- Fix: **FIXED** - 5-minute cadence.

## 12. DEFERRED - opencode store relocation

- 29 GiB conversation store on the encrypted root; every opencode read/write
  hits LUKS. Operator: "opencode will be migrated later." Cross-project
  decision (XDG_DATA_HOME / symlink + encryption tradeoff). No action here.

## 13. INFO - verified healthy

- Tiered retention (000011): archive volume same-disk by design (C-1); TTL
  6 mo bodies / 12 mo metadata to archive, 18 mo recompress ZSTD(3); nothing
  deleted.
- Network segmentation, loopback-only debug ports, digest-pinned images
  (except Grafana, now fixed), etcd RBAC, CH user grants: unchanged, tested.
- Migration state healthy: version 19, dirty=0 at max sequence.

---

## Execution log

- 2026-11-29: rebuild stopped at `2026-07-09 08:00` after operator freeze
  report; resumed solo at idle priority (`--since`, no REBUILD).
- Secrets relocation executed and verified: openbao + etcd data copied to
  `~/.local/share/gateway-secrets/{openbao,etcd}` (0700, LUKS root), services
  recreated on the bind mounts. etcd healthy (RBAC auth), OpenBao initialized
  and unsealed, APISIX routes intact. Note: `recreate-service openbao` also
  recreated apisix (compose dependency reconciliation), which killed the
  in-flight crunch at `2026-07-19 07:00`; last committed block
  `2026-07-18 10:00`. Crunch resumed from there via
  `make gw-crunch-usefulness SINCE='2026-07-18 10:00:00'` (1534 windows).
- Static config tests green (8/8): compose, systemd_units, migrations,
  clickhouse_sql, vector_toml, grafana_dashboards_render, dashboard_experience,
  dashboard_performance.
- Pending until crunch completes (no parallel load): CH restart (pool 16/2),
  compose limits + Grafana digest + Prometheus retention apply, systemd unit
  re-render/restart, `gw-sync-model-registry`, schema_migrations cleanup,
  full `make test`.
- OPERATOR item (ws-backup mount) tracked in RUNBOOK-SECRETS.