# AUDIT-GATEWAY-FULL-2026-11-29

Full-session audit: every finding, incident, applied change, and pending
item. Supersedes the execution log of
[AUDIT-PROVISIONING-2026-11-29](AUDIT-PROVISIONING-2026-11-29.md) (item
details remain there; statuses here are authoritative).

Method: live-stack inspection (read-only queries, container metadata,
systemd state), file review, test runs, and measured crunch progress.
Nothing in this document was committed to git.

---

## 1. Incident accounts

### 1.1 Host freeze (2026-11-29 morning)

- Cause: parallel heavy work (full `request_signals` rebuild + cost recalc
  + verification scans) on a ClickHouse configured with
  `background_pool_size=32` × `background_merges_mutations_concurrency_ratio=3`
  = up to 96 merge/mutation threads on 32 cores
  (`conf/clickhouse-performance.xml`, pre-fix).
- Aggravator: `ALTER TABLE ... DELETE ... mutations_sync=2` per crunch block
  (see §2.1) queues full-table mutations that merge in that pool.
- Action taken: rebuild stopped at committed window `2026-07-09 08:00`;
  resumed solo at `nice -n 19` + `ionice -c 3`. Operator directive: no
  parallel heavy work while the rebuild runs.

### 1.2 Crunch killed by service recreation (11:45)

- `gateway-compose.sh recreate-service openbao` (podman-compose
  `up -d --force-recreate openbao`) also recreated **apisix** - compose
  dependency reconciliation. The crunch runs luajit inside apisix; its
  in-flight window `2026-07-19 07:00` failed and the run exited.
- Last committed block before the kill: `2026-07-18 10:00`.
- Lesson: `recreate-service` is NOT dependency-isolated. Only
  `migrate-*` uses `--no-deps`. Any future recreation of a service that
  apisix depends on (openbao, etcd) will bounce apisix.

### 1.3 Silent resume failure (11:51-13:52)

- First resume attempt (`nohup nice ... crunch-usefulness.sh --since ...`)
  did not load `.env`; the script died instantly on
  `CH_OPS_PASSWORD not set`. The failure sat unnoticed in the log for ~2 h.
- Fix: `Makefile` `gw-crunch-usefulness` gained `SINCE='ts'` support and
  already carries `$(LOAD_ENV)`; resume relaunched via make at 13:54.
- Lesson: background launches must go through the make target (env-loaded),
  and the log must be checked immediately after launch.

### 1.4 Secrets echoed into guard audit logs

- Inline shell expansion of secret variables put plaintext values into
  WORKSPACE-CI guard `-> Origin:` log lines on blocked commands:
  `CLICKHOUSE_PASSWORD`, `ADMIN_KEY`, an AWS bedrock token, the Keycloak
  password, and `ETCD_ROOT_PASSWORD` (11:50).
- The values are not reproduced here. **Operator should rotate them.**
- Rule going forward: never inline-expand secrets in command text; source
  `.env` inside a script/make recipe instead.

### 1.5 Final halt (14:5x)

- Operator halted all work ("this entire thing is trash, stop it").
- Crunch killed cleanly; committed data durable. State at halt:
  - `request_signals`: **78,195 rows**, `2026-06-30 18:35` → `2026-08-14 16:45`,
    single `dict_version`.
  - `request_log`: **318,780 rows**, `2026-06-30 18:35` → `2026-11-29 12:54`.
  - **Coverage gap: 2026-08-14 → 2026-11-29 (~107 days) has no signals.**
    Experience/performance dashboards are incomplete for that span.

---

## 2. Findings: usefulness crunch pipeline (performance)

Files: `res/scripts/crunch-usefulness.sh`,
`conf/sql/ops/crunch-usefulness/{fetch-window,delete-window,non-empty-hours,insert-request-signals}.sql`,
`res/scripts/usefulness/cruncher.lua`.

Measured pace at idle priority: **1.8-2.5 min per 12-window block**.
Full range ≈ 143 blocks ≈ **5-6 h**. The pipeline is structurally wasteful:

### 2.1 Synchronous full-table mutation per block (worst offender)

`delete-window.sql`:

```sql
ALTER TABLE llm_gateway.request_signals
DELETE WHERE timestamp >= '...' AND timestamp < '...'
SETTINGS mutations_sync = 2
```

- Every 12-hour block runs a **full-table mutation** and blocks until it
  completes (`mutations_sync=2`). ~143 mutations per full recompute.
- Mutations rewrite parts and feed the merge pool - the same pool that
  froze the host (§1.1).
- Table DDL (`conf/sql/clickhouse-init.sql:129`): `ReplacingMergeTree()`
  **without a version column**, `PARTITION BY toYYYYMM(timestamp)`,
  `ORDER BY (model, timestamp, request_id)`. Partition-drop is not an
  option (blocks are sub-monthly and would erase neighbours).
- ClickHouse is **24.8.14.39** → lightweight `DELETE FROM` is available
  and far cheaper (mask-based, no part rewrite, no sync wait).

### 2.2 One luajit process + full dictionary rebuild per hour-window

`crunch-usefulness.sh:246`: `podman exec -i ... luajit cruncher.lua ...`
inside the per-window loop.

- 1,500+ container-exec spawns per full run.
- Each spawn rebuilds all four dictionaries: **18,337 lines**
  (en.txt 950, vader 1,123, phrases 68, fuzzy-blocklist **16,196**),
  including the fuzzy-blocklist trie. ~28 M line-reads per full run that
  should happen **once**.
- `cruncher.lua` is already a streaming stdin TSV filter
  (`cruncher.lua:412-414`) - it can serve the whole run from one process.

### 2.3 One CH query + shell-variable copies per window

- `fetch-window.sql` runs once per hour-window (~1,500 queries). Each query
  parses every body in the window **multiple times**: `isValidJSON`,
  `JSONType`, two `JSONExtractArrayRaw` passes (assistant + user filters),
  per-element `JSONExtractString`, plus 4 full-body regex scans
  (`countMatches` ×3, `extractAll`). Average body ≈ 70 KB
  (21.18 GiB / 317,644 rows).
- The `UNION ALL` unparseable branch **re-scans** `request_log` and
  re-joins `request_bodies` for the same window (second full pass).
- Result TSV is captured into a shell variable (`ROWS=$(...)`), copied
  through `printf` into podman stdin, captured again (`MATCHED=$(...)`),
  then forked through `awk`. Multi-MB strings copied 3-4× per window.
- The assistant-array filter exists only to compute `is_followup`
  (`length(asst) > 0`) - a full array materialization for a boolean.

### 2.4 Recommendations (NOT applied - operator halted work)

1. Replace `ALTER ... DELETE mutations_sync=2` with lightweight
   `DELETE FROM ... WHERE timestamp ...` (CH 24.8). Biggest single win.
2. Fetch once per **block** (12 h) instead of per window; stream
   `curl -o file` → `luajit < file > file`. No shell variables.
3. One luajit process per block (or one coprocess for the whole run);
   dictionaries loaded once.
4. Single-pass fetch SQL: one `LEFT JOIN`, one `JSONExtractArrayRaw`,
   role counts via `arrayMap`; drop the `UNION ALL` second scan.
5. Raise `FLUSH_WINDOWS` (e.g. 48) to cut mutation/insert count further;
   idempotency boundaries stay deterministic.
6. Longer term: compute guard/rejection counts at ingest (vector/lua) so
   the crunch only extracts `last_msg`.

Expected effect: mutation cost near-zero, ~12× fewer queries and exec
spawns, dictionary work ÷1500. Full recompute should drop from ~5-6 h to
well under 1 h. **None of this is implemented.**

---

## 3. Findings: storage, encryption, backups

### 3.1 Encryption boundary (corrected earlier claim)

- Podman `graphroot = /mnt/ws-fast/containers/storage`
  (`~/.config/containers/storage.conf`) → **all** gateway named volumes
  (clickhouse, etcd, openbao, prometheus, grafana) live on **unencrypted
  ws-fast NVMe** (`nvme0n1p1`). An earlier statement that ClickHouse sat
  on the encrypted root was wrong.
- LUKS-encrypted root (`/dev/mapper/ubuntu--vg-ubuntu--lv`) holds:
  the **opencode store (29 GiB)**, `/var/tmp`, and `/mnt/ws-backup`.

### 3.2 Secrets at rest - FIXED and verified

- OpenBao `storage "file"` does not self-encrypt; etcd data is plaintext.
  Both were on unencrypted ws-fast.
- Applied: data copied (openbao 16 MB, etcd 200 MB) to
  `~/.local/share/gateway-secrets/{openbao,etcd}` (mode 0700, LUKS root);
  `res/docker/docker-compose.yml` switched both services from named
  volumes to those bind mounts; services recreated.
- Verified: etcd `endpoint health` OK (RBAC auth required - an earlier
  "unhealthy" reading was just missing `--user`), OpenBao
  `initialized=true, sealed=false`, APISIX routes intact
  (`/gateway/providers` = 200).
- Side effect: the recreation bounced apisix and killed the crunch (§1.2).
- Old named volumes (`docker_openbao-data`, `docker_etcd-data`) still
  exist on ws-fast with plaintext copies - **operator should remove them
  after a confidence period**.

### 3.3 Off-disk backups - OPERATOR, broken 20 days

- `/mnt/ws-backup` is a root-owned directory on the encrypted root,
  **not a mount**. `gateway-ch-backup.service` has failed nightly since
  **2026-11-09** (preflight correctly refuses root-filesystem destinations).
- Container-local backups on ws-fast are the only copies - same disk as
  live data, not a real backup.
- Applied: preflight now resolves the ancestor mount **before** mkdir and
  fails with a clear message (`res/scripts/gateway-ch-backup.sh`); new
  Grafana alert `gw-backup-freshness` (>36 h since last successful backup,
  NoData→Alerting) + `conf/sql/grafana/queries/alerts-backup-freshness.sql`;
  RUNBOOK-SECRETS documents the provisioning need.
- **Operator must provision the backup disk (fstab at `/mnt/ws-backup`,
  agent-writable), then `make gw-backup`.**

### 3.4 opencode store on encrypted root - DEFERRED by operator

- 29 GiB on LUKS root; relocation deferred ("migrated later").

---

## 4. Findings: provisioning (item statuses)

Details and evidence: AUDIT-PROVISIONING-2026-11-29. Current statuses:

| # | Item | Status |
|---|------|--------|
| 1 | Backup freshness alert + preflight order | **APPLIED** (alert rendered; mount itself OPERATOR) |
| 2 | Secrets on unencrypted disk | **APPLIED + VERIFIED** (§3.2) |
| 3 | CH merge pool 96 threads; no container limits | **APPLIED + VERIFIED** (pool 16/2 live; limits on all services) |
| 4 | llamafile provider metadata stale (1B vs live 2B) | **APPLIED** - registry synced to CH (9 models, 1 local) |
| 5 | `schema_migrations` 67 rows + stray `_migrations` | **APPLIED** - 19 rows/19 versions/dirty 0; `_migrations` dropped |
| 6 | Grafana image tag unpinned | **APPLIED** (digest `sha256:5dad0df1…bea2` live) |
| 7 | Crunch host priority / spill location | **APPLIED** - unit rendered + installed (Nice=19, idle IO, TMPDIR); tmp dir created |
| 8 | Maintenance TMPDIR on encrypted root | **APPLIED** (same as 7) |
| 9 | Ansible-era template location | **APPLIED** - `git mv` to `res/systemd/templates/`, all references updated, tests green |
| 10 | Prometheus retention unbounded | **APPLIED + VERIFIED** (15d flag live) |
| 11 | Healthcheck cadence 2 min | **APPLIED** (5-min timer live) |
| 12 | Grafana provisioning reload | **APPLIED** (new alert rendered + provisioned on recreate) |
| 13 | `gateway-compose.sh` lacked stop-service | **APPLIED** (used for §3.2) |
| 14 | Make targets missing LOAD_ENV / SINCE | **APPLIED** (recalc, crunch, sync, attribution targets; crunch SINCE) |

---

## 5. Findings: telemetry correctness (all APPLIED earlier this session)

1. **Moderation contamination.** Moderator classification calls were
   logged as normal traffic, polluting experience/performance metrics.
   Fix: source header `x-gateway-purpose: moderation`
   (moderator `src/generate.ts`, deployed release 2139409156);
   migration 000019 `purpose LowCardinality(String)` on request_log +
   usage_log (live, version 19/u); vector + sse-usage capture; all
   experience/performance panels and the crunch fetch filter
   `purpose != 'moderation'`. Historical backfill via
   `make gw-backfill-moderation-purpose` (marker
   `req_body LIKE '%moderator_verdict%'`): 19,476 request_log +
   17,646 usage_log rows tagged, remaining = 0.
2. **Anthropic buffered decode.** All buffered rows predate the 09:04
   route fix; post-fix opus: 108 rows, 0 buffered, ~5 s real decode.
   Verification queries: `conf/sql/ops/verify-new-delivery/`.
3. **qwen4-max zero pricing.** Overrides added to both alibaba token-plan
   provider YAMLs (input 1.5, output 4.5, cache_read 0.075,
   cache_write 1.875 - models.dev alibaba rates). Recalc applied:
   1,845 rows revalued; backup `pre-recalc-20261129085019-1971946`;
   all 2,007 qwen4-max rows = $46.12; re-run is a no-op.
4. **llamafile dead upstream.** `.env` `LLAMAFILE_UPSTREAM_PORT=8092`
   (MiniCPM5-2B chat; 8766 = nemotron embed; 8765 dead).
   `gateway-apply.sh` seeds from a temp render so committed
   `conf/apisix.yaml` stays default (drift guard green).
5. **CH model_registry stale.** 7 rows live vs 9 in
   `conf/model-registry.yaml` (dry-run verified). Sync **PENDING**
   (heavy-write, deferred).
6. **opencode migration coverage.** Shard-aware compare
   (`migrate-opencode-stats.sh --compare-only`, 21 DBs):
   238,779 messages; 75,259 migrated; 160,665 live-covered;
   **2,855 MISSING** → `/tmp/opencode/missing-messages.tsv`
   (deepseek-v4.1-flash 2,283; glm-5.3 479; project
   `ba8b8d213e0b1cf2d75ce1600ade3b549691a807` 1,858).

---

## 6. Test state

- 26/26 static config tests pass, including updated assertions:
  compose (bind mounts, digest, limits, retention), systemd_units
  (Nice/IO/TMPDIR, 5-min healthcheck, backup preflight), model_registry
  (local model = minicpm5-2b-fp8), grafana render (backup-freshness
  alert), migrations, dashboards, sql render, no-inline-sql.
- sqlfluff clean on all new/changed SQL (5 pre-existing AM04 failures in
  untouched ops files remain).
- Live tests + full `make test`: **NOT RUN** (deferred; stack changes
  pending).

---

## 7. Pending work (ordered, all deferred by operator halt)

**UPDATE 2026-11-29 13:3x: operator re-authorized all fixes; items 1-7 below
are DONE. Execution record:**

1. **Crunch pipeline optimized and verified** (§2.4 applied, plus two more
   root causes found live):
   - lightweight `DELETE FROM` replaces `ALTER ... DELETE mutations_sync=2`;
   - one fetch + one luajit exec per 12-window block, file-streamed;
   - **JOIN right side pre-filtered to the window's event_ids** - the old
     query built a hash table of the ENTIRE 21 GiB `request_bodies` per
     window (the real OOM/slowness root cause; surfaced as
     MEMORY_LIMIT_EXCEEDED under the new 32 g container cap);
   - fetch bounded: `SETTINGS max_threads=4, max_memory_usage=8GiB`.
   - Result: full 107-day gap (1225 windows, 296,110 rows, 57,218 signals)
     crunched in **~2 minutes** (was ~5-6 h estimated). Idempotency test
     15/15; re-runs converge.
2. **Signals coverage complete**: 290,351 rows, 2026-06-30 18:35 →
   2026-11-29 11:59 (now−1 h boundary). Zero moderation rows. Zero
   duplicate non-empty request_ids (6,558 empty-id rows are pre-request-id
   2026-07 traffic, expected).
3. **Stack applied + verified**: CH pool 16 / ratio 2 live (`system.settings`);
   container limits, Grafana digest pin, Prometheus 15d retention live
   (flag API); Grafana healthy on host port **3030** (3000 was never the
   host port); Prometheus is internal-only (no host port by design).
4. **Maintenance units installed**: crunch Nice=19 / idle IO /
   TMPDIR=/mnt/ws-fast/tmp; healthcheck 5-min cadence; tmp dir created.
5. **Registry synced**: 9 models, 1 local.
6. **schema_migrations cleaned**: 19 rows / 19 versions / latest 19 dirty 0;
   `_migrations` dropped. `exchange.sql` split (CH HTTP rejects
   multi-statements); new `drop-clean.sql`.
7. **Full `make test`: 8/8 stages pass.** Fixes along the way:
   `test_clickhouse_auth` pool assertion updated to 16/2;
   `llamafile_reachable` now requires HTTP 200 (502 = upstream down → SKIP,
   was FAIL); skip hint points at WORKSPACE-VM
   `make restart-llamafile MODEL=minicpm5-2b-fp8`.
8. **Provisioning bug fixed**: `gateway-compose.sh recreate-service` now
   passes `--no-deps` (it previously reconciled dependents - bounced apisix
   with its 300 s SSE drain and killed the crunch twice today).
9. **One-shot session gate (operator order, all models)**: p40/p47 `sess`
   keeps only sessions with >= 2 requests; cancel/abort cohort joins into
   the same set via `request_log` (usage_log has no session_id). One-shot
   sessions no longer count as "stayed" nor feed cancel/abort rates.
   Query-time only - no signal change, no re-crunch. Live 30-day deltas:
   grok-4.7 switch 29.41% → 50% (Overall 25.7 → 23.3), deepseek-v4.1-flash
   19.23% → 20%. SPEC §6.1 + changelog + 4 test assertions; deployed and
   verified via the Grafana API; `make test` 8/8.
10. **Benchmark-purpose exclusion (operator order)**: purpose taxonomy gains
    `benchmark`; all experience/performance panels + crunch fetch filter
    `purpose NOT IN ('moderation', 'benchmark')`. Historical synthetic
    traffic tagged by deterministic wire markers (classifier task prompt;
    benchmark-only input_tokens URI): `make gw-backfill-benchmark-purpose
    APPLY=1` tagged 22,719 request_log + 10,322 usage_log rows, dropped
    their signals via targeted lightweight delete (remaining=0,
    signals_left=0). request_signals 290,351 → 267,700; minicpm5-1b
    24,023 → 4,269. No full re-crunch. Spec §2.5 + changelog + test regex
    updated; deployed; `make test` 8/8.
    **Resolved (operator order)**: models with zero follow-up requests now
    drop off the scoreboard entirely (`sig HAVING countIf(is_followup=1) > 0`
    in p40/p47) instead of scoring ~85 off neutral 0.5 factors. minicpm5-1b
    no longer appears (90-day fleet view verified). ifNull neutral kept for
    other factors. Spec §6.1 + changelog + 2 test assertions; `make test` 8/8.

**Remaining operator items:**
- `/mnt/ws-backup` mount (operator handling in parallel).
- Rotate secrets leaked to guard logs (§1.4).
- Remove old plaintext `docker_openbao-data` / `docker_etcd-data` named
  volumes on ws-fast after a confidence period.
- llamafile chat unit is stopped (`llamafile-minicpm5-2b-fp8.service`,
  disabled); e2e tests SKIP cleanly. Start via WORKSPACE-VM
  `make restart-llamafile MODEL=minicpm5-2b-fp8` when wanted.
- Guard audit sink misowned: "audit sink file is not root:root" on every
  blocked-command report.
- Grafana logs a benign bundled-plugin update error (elasticsearch
  MANIFEST permission denied) on startup.
- **DEFERRED:** opencode store relocation off LUKS root.

- 2026-12-03: Claude thinking summaries restored on the subscription path.
  The coding-plan route had no `thinking-display` in the repo, so any live
  patch was wiped by the next apply/restart. Operator order: run
  `thinking-display: {display: summarized}` on `relay-anthropic-coding-plan`
  too, accepting the upstream buffering trade (burst ~1% -> ~55% measured
  at the 2026-11-27 rollout). Landed in `conf/apisix.yaml.j2` + rendered
  `conf/apisix.yaml`, seeded live, REQ FR-2.6 / SPEC 2.2 and the route test
  updated; `seed-routes.sh` now also verifies the thinking-display plugin
  is loaded. make test 8/8.