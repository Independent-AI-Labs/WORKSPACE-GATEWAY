# Telemetry and ClickHouse Schema

Two request-time write paths plus a materialized view (and offline
scoring jobs, below), with conversation bodies isolated
in a dedicated table (REQ-SECURITY-HARDENING FR-3). Diagram:
[`README.md` ClickHouse Tables](../../README.md#clickhouse-tables).

```mermaid
graph LR
    HL[http-logger] --> V[Vector]
    V --> RL[request_log]
    V --> RB[request_bodies]
    SU[sse-usage timer] --> UL[usage_log]
    MIG[migrate-opencode-stats] --> UL
    MIG --> RL
    UL --> MV[billing_ledger_mv]
    MV --> BL[billing_ledger]
```

Backfill path: `res/scripts/telemetry/migrate-opencode-stats.sh` writes historical
opencode SQLite stats into the tables with `ocm_`/`ocr_` event ids and
`client_type='migrated'`; ledger rows flow through the same MV. Details:
[SPEC-STATS-MIGRATION](../specifications/SPEC-STATS-MIGRATION.md).

## ClickHouse authentication

Every client authenticates (REQ-SECURITY-HARDENING FR-1/FR-2); there is no
passwordless network access. Users are provisioned by
[`res/docker/clickhouse-provision.sh`](../../res/docker/clickhouse-provision.sh)
(`make ch-provision` to re-run): `grafana_ro` (SELECT, readonly  -  **no
`request_bodies` grant**), `vector_rw` (INSERT request_log/request_bodies/service_log),
`apisix_rw` (INSERT usage_log), `migrator` (DDL), `ops_admin` (ALL, host
loopback / gw-ch gateway only). `default` is localhost-only with a strong
password.

## Vector pipeline

**Source:** `http://0.0.0.0:8080/ingest` (reachable only from apisix on
`gw-ingest`)
**Config:** [`conf/vector.toml`](../../conf/vector.toml)

VRL remap extracts:

- `request_id` from APISIX log (via `request-id` plugin)
- `model` canonicalized (lowercase suffix, same algorithm as Lua)
- Identity headers (`x-gateway-key-id`, tenant, user, session)
- Tokens from JSON body only; SSE streams record explicit zeros here (the
  sse-usage plugin writes their authoritative counts to `usage_log`)
- `event_id` from route_id + integer-seconds start_time

A second source collects the WORKSPACE-RP knowledge store. `journald_rp`
tails the `workspace-rp.service` user unit (filtered on
`_SYSTEMD_USER_UNIT`), stamps `service=workspace-rp`, and a small remap maps
the journal fields onto the `service_log` columns. The host deploy adds the
caller to `systemd-journal` and mounts `/run/log/journal` and
`/var/log/journal` into the Vector container; see
[RUNBOOK-DEPLOYMENT](../runbooks/RUNBOOK-DEPLOYMENT.md).

Sinks (basic-auth as `vector_rw`, one remap per source, `skip_unknown_fields`
routes columns):

- batch insert to `request_log` (metadata; no body columns)
- batch insert to `request_bodies` (bodies + join keys only)
- batch insert to `service_log` (RP process logs)

Retry/backpressure: `retry_attempts=5`, memory buffer.

## sse-usage path

Direct POST INSERT to `usage_log` from timer context, authenticated as
`apisix_rw` (`clickhouse_user` + `clickhouse_password_env` route config).
Authoritative token counts for SSE streams.

## Tables

### request_log

Written by Vector. Full request/response metadata and identity columns,
**no bodies** (split migration `000010`). Join key: **`request_id`**.

Key columns: `event_id`, `request_id`, `model`, `status`, token fields
(often 0 for SSE in this table), `purpose` (migration `000019`), `timestamp`.

### request_bodies

Written by Vector. `event_id`, `request_id`, `req_body`, `resp_body`,
`timestamp`. Ungranted to `grafana_ro`; operator access via `ops_admin`
only. Bodies are truncated upstream at http-logger limits and PII-tokenized
in `req_body` by the `redact` plugin before logging.

### service_log

Written by Vector from the RP journald source (migration `000017`).
Columns: `service` (always `workspace-rp`), `unit`, `container`, `level`
(the journal `PRIORITY`), `pid`, `message`, `timestamp`. Readable by
`grafana_ro`; written only by `vector_rw`.

### usage_log

Written by sse-usage. Columns include `request_id`, `cached_tokens`,
`cache_write_tokens`, `reasoning_tokens`, `cost`, `cost_source`, `reported_cost`,
`cost_input_uncached`, `cost_cached`, `cost_cache_write`, `cost_output`,
`cost_reasoning`, `provider_id`, `pricing_source`, and `pricing_snapshot`.
`cached_tokens` is the cache-read volume and `cache_write_tokens` the
cache-write volume; both are subtracted from `prompt_tokens` before the
uncached input term. `cost` is the billed cost and `cost_source` its
provenance (`provider_override` / `models_dev` / `unknown`); `reported_cost`
is the upstream-reported value kept as metadata and never billed. The five
`cost_*` columns are the exact per-token-category split of `cost`
(`cost_calc.cost_breakdown`), written at ingest and backfilled by
`recalc-costs.sh`; they sum to `cost`. Authoritative usage for billing.

Delivery and scoring columns: `ttft_first_byte_ms`, `ttft_content_ms`,
`duration_ms`, `buffered` (`000018`: single-burst SSE delivery, so speed panels
separate that cohort), `purpose` (`000019`: from `X-Gateway-Purpose`;
`moderation`, `benchmark`, and `utility` traffic is excluded from experience
and performance panels), and `provider_refused` (`000023`: provider
content-filter refusal).

### billing_ledger

Populated by **`billing_ledger_mv`** on every `usage_log` INSERT.
25-column schema in [`conf/sql/clickhouse-init.sql`](../../conf/sql/clickhouse-init.sql).
Some enrichment columns default empty until request_log join backfill (v2).

### billing_discrepancies

v2 totals-job target. Empty today.

### cost_recalc_audit

Append-only audit of historical revaluation by
[`res/scripts/cost/recalc-costs.sh`](../../res/scripts/cost/recalc-costs.sh): one row per
correction (cost change and/or provider_id backfill) with `event_id`,
`provider_id` (old), `new_provider_id` (resolved), `model`, `old_cost`,
`new_cost`, `old_source`, and `run_id`. The script never deletes rows;
ClickHouse expires them after a 13-month TTL. Written before the
corresponding `usage_log` mutation. Providers are resolved only
through the explicit route/alias map in `cost_calc`
(`ROUTE_PROVIDERS`/`PROVIDER_ALIASES`/`resolve_provider`), with no other
provider consulted.

### request_signals

Written by the nightly usefulness cruncher
(`res/scripts/telemetry/crunch-usefulness.sh`, `gateway-usefulness-crunch.timer`).
One row per request: follow-up flag, profanity and frustration hits, guard
blocks and rules, user rejections, rule denials, and the dictionary version.

### session_model_facts

Derived per (session, model) inputs for the Model Experience tier list:
turns, follow-up and rejected turns, friction, streams, cancels, aborts,
transitions, switches away, `refused` (`000024`), and censoring flags
(migration `000020`). Rebuilt by `res/scripts/telemetry/build-session-facts.sh` (shadow
table + atomic swap) after each nightly crunch and by the weekly
`gateway-score-refit.timer`.

### scoring_model_weights

Fitted weights and the stored empirical-Bayes prior (migrations
`000021`/`000022`), written by `res/scripts/telemetry/fit-score-model.py`. The retention
fit is retired; the serving tier list computes quality risk in SQL and does
not read these weights.

### model_registry

Queryable copy of `conf/model-registry.yaml` plus provider `local: true`
flags (`is_local`), written by `make gw-sync-model-registry`. Backs the
Grafana `include_local` toggle.

## Retention: tiered compression, no deletion

Telemetry tables carry no delete TTL (migration `000011` replaced the 13-month
retention; REQ-SECURITY-HARDENING FR-4); `cost_recalc_audit` keeps its own
13-month TTL. Tables use storage policy `tiered`
([`conf/clickhouse-storage-tiering.xml`](../../conf/clickhouse-storage-tiering.xml)):
parts move to the `archive` volume and recompress `CODEC ZSTD(3)` (bodies at
6 months, metadata at 12/18). Cost is controlled by compression and monitored
by the ops-health growth panel + alert, not by deletion. Nightly backups are
copied out to `/mnt/ws-backup/workspace-gateway` (`GW_BACKUP_DIR`), keeping the
newest 7 daily, 4 weekly and 6 monthly archives (`GW_BACKUP_KEEP*`). Local
archives are rotated to `GW_BACKUP_LOCAL_KEEP` (1) once their copy is verified.
The container-local `backups` disk is the
`BACKUP DATABASE ... TO Disk('backups', ...)` target (also used by
`res/scripts/cost/recalc-costs.sh`); ClickHouse 24.8 gates the Disk engine behind
`<backups><allowed_disk>backups</allowed_disk></backups>` in
[`conf/clickhouse-storage-tiering.xml`](../../conf/clickhouse-storage-tiering.xml).

## Core utilisation

The host has 32 cores. Stock ClickHouse leaves most idle:
[`conf/clickhouse-performance.xml`](../../conf/clickhouse-performance.xml)
raises `background_pool_size` to 32 and
`background_merges_mutations_concurrency_ratio` to 3, and lowers
`number_of_free_entries_in_pool_to_execute_mutation` so bulk
`INSERT ... SELECT` and mutation catch-up (the 2026-09 `TOO_MANY_PARTS`
incident) are not starved behind merges. Query/user limits are extended in
`conf/clickhouse-users.d/performance.xml` (`max_threads` etc. on the `default`
profile, which `ops_admin` uses). Raising the part limits themselves is not a
fix: fewer parts come from batching and fewer bulk mutations, not a higher
throw threshold.

## Migrations

**Framework:** golang-migrate (MIT), image `migrate/migrate:v4.19.1`
**Files:** `conf/sql/migrations/NNNNNN_*.up.sql` / `.down.sql`
**Tracking:** `schema_migrations` table (MergeTree engine)
**Orchestration:** compose `migrate` service (authenticates as `migrator`)
after `clickhouse-init.sql`, both run by `res/scripts/lifecycle/gateway-apply.sh` at
the end of every lifecycle target; `make ch-migrate`, `make ch-migrate-status`,
`make ch-migrate-force V=N`

Init SQL alone is insufficient across volume restarts; `gateway-apply.sh`
reapplies `clickhouse-init.sql` and migrate runs pending versions. `000012`
adds `cache_write_tokens` to `usage_log`/`billing_ledger`, recreates
`billing_ledger_mv`, and creates `cost_recalc_audit`. `000016` adds the five
per-category `cost_*` columns to `usage_log`. `000017` creates `service_log`.
`000018`-`000024` add the scoring schema: `buffered`, `purpose`,
`session_model_facts`, `scoring_model_weights` (+ EB prior),
`usage_log.provider_refused`, and `session_model_facts.refused`.

## Billing Totals

`res/scripts/cost/billing-totals.sh`: daily gateway-side totals from `request_log`
(`ops_admin` auth) plus the storage-growth budget warning. Upstream API
comparison deferred. See [`OPEN-ISSUES.md`](OPEN-ISSUES.md).

## Grafana

33 panels across 5 dashboards (incl. `gateway-model-experience` with the
quality-risk tier list + friction telemetry and `gateway-model-performance`
with speed/reliability/waste/throughput, REQ-USEFULNESS-TELEMETRY), plus
storage-growth and backup-freshness alert rules. Authoritative spec:
[`SPEC-DASHBOARD.md`](../specifications/SPEC-DASHBOARD.md). Joins use
`request_id` (not ASOF on key_id + timestamp). The ClickHouse datasource
runs as `grafana_ro`  -  dashboards never reference body columns (test-enforced).

## Prometheus

Scrape `apisix:9100/apisix/prometheus/metrics` every 15s (gw-metrics
network). Grafana ops panels use PromQL; cost panels query ClickHouse
(read-only).
