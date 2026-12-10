# RUNBOOK-DEPLOYMENT: Gateway Stack Operations

**Date:** 2026-07-17
**Status:** Active
**Type:** Runbook

---

## Purpose

Operational procedures for bringing the WORKSPACE-GATEWAY compose stack up and
down, building the custom APISIX image, verifying health, reading logs, querying
ClickHouse, and running the billing totals job. Runtime topology and service inventory:
[RUNTIME-TOPOLOGY](../architecture/RUNTIME-TOPOLOGY.md).

## Prerequisites

- Podman + podman-compose installed.
- The external `dataops_default` network exists:
  ```bash
  podman network create dataops_default 2>/dev/null || true
  ```
- Repo-root `.env` file (`0600`) with `ADMIN_KEY`, `OPENCODE_API_KEY`,
  `OPENBAO_TOKEN`, `GRAFANA_ADMIN_PASSWORD`, the ClickHouse credential set
  (`CLICKHOUSE_PASSWORD`, `CH_GRAFANA_RO_PASSWORD`, `CH_VECTOR_PASSWORD`,
  `CH_APISIX_PASSWORD`, `CH_MIGRATOR_PASSWORD`, `CH_OPS_PASSWORD`), and the
  etcd credential set (`ETCD_ROOT_PASSWORD`, `ETCD_GW_USER`,
  `ETCD_GW_PASSWORD`)  -  see [RUNBOOK-SECRETS](RUNBOOK-SECRETS.md)
  (consumed via `env_file` in compose).

## Procedures

### 1. Bring the stack up

1. From the repo root, use the systemd-owned lifecycle target:
    ```bash
    make gw-start
    ```
2. Services started: `apisix` (public 9080/9443; loopback 9180 Admin API +
   embedded Dashboard UI), `clickhouse` (loopback 8123, authenticated),
   `migrate` (one-shot golang-migrate runner,
   authenticates as `migrator`), `vector`, `openbao`, `prometheus`,
   `grafana` (loopback 3030, edge-proxy auth), and `etcd` (RBAC)  -  the
   latter five have **no published host ports**; reach them via
   `podman exec` or compose DNS (REQ-SECURITY-HARDENING FR-6).
3. `make gw-start` ends by running `res/scripts/lifecycle/gateway-apply.sh`, which
   applies `clickhouse-init.sql`, ClickHouse users/grants, and the
   profile-gated `migrate` service; seeds routes into etcd; and syncs the
   provider model catalog.
   Re-run individual steps through the repository wrappers:
     ```bash
     make ch-provision        # (re)provision ClickHouse users + grants
     make etcd-auth-init      # one-shot: enable etcd RBAC (first deploy)
     make ch-migrate
     make ch-migrate-status
     ```

### 2. Tear the stack down

```bash
make gw-stop CONFIRM=1
```

`gw-stop` refuses to run without `CONFIRM=1`: it stops the unit with no
restart and takes the gateway down for every client. Automation and agents
use `make gw-restart` instead. Gateway lifecycle operations preserve all
persistent volumes and bind mounts.

### 3. Build the APISIX image only

[`res/docker/Dockerfile.apisix`](../../res/docker/Dockerfile.apisix) is based on
`apache/apisix:3.18.0-debian`, adds `curl`, and COPYs all 25 custom
plugin/lib files from `plugins/custom/` flat into
`/usr/local/apisix/apisix/plugins/`, plus `conf/config.yaml`,
`conf/apisix.yaml`, `conf/redact-patterns.json`, `conf/sql/`,
`conf/providers/`, `conf/profanity/`, and `res/scripts/usefulness/`. It also
rebrands the embedded Dashboard UI (`res/scripts/lifecycle/patch-apisix-ui.sh`).

```bash
make gw-build
```

For live development the compose file already volume-mounts every plugin file
`:ro` over the image copies, so Lua edits only need a hot reload:

```bash
make gw-reload-plugins          # reloads when plugins/custom/*.lua changed (FORCE=1 to always)
```

### 4. Config files touched (per service)

| Service | Mounted config |
|---------|----------------|
| apisix | `conf/apisix.yaml`, `conf/config.yaml`, `conf/providers/`, `conf/redact-patterns.json`, `conf/profanity/`, `conf/sql/`, `res/scripts/usefulness/`, `plugins/custom/*.lua` |
| clickhouse | `conf/sql/clickhouse-init.sql` (initdb), `conf/sql/migrations/` (via migrate) |
| vector | `conf/vector.toml` |
| openbao | `conf/openbao.hcl` |
| prometheus | `conf/prometheus.yml` |
| grafana | `conf/grafana/rendered/provisioning/`, `conf/grafana/rendered/dashboards/` (rendered from `conf/grafana/`), `res/grafana-plugins/gateway-treemap/dist/` |

Deployment mode is etcd/traditional (`conf/config.yaml`: `role: traditional`,
`config_provider: etcd`). `conf/apisix.yaml` is seeded into etcd by the
startup workflow; route changes do not require an APISIX restart, but do require
re-running `make gw-start` (or `make gw-restart`).

### 5. Health checks

```bash
# APISIX status (public data plane)
curl -s http://localhost:9080/apisix/status

# ClickHouse (ping needs no auth)
curl -s http://localhost:8123/ping

# No-published-port services: exec from inside the stack
podman exec gw-prometheus wget -qO- http://127.0.0.1:9090/-/ready
podman exec gw-openbao     curl -fsS http://127.0.0.1:8200/v1/sys/health
podman exec gw-vector      curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/
podman exec gw-etcd        etcdctl --user "$ETCD_GW_USER:$ETCD_GW_PASSWORD" endpoint health
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3030/api/health   # Grafana (loopback)
```

### 6. Logs

```bash
   make gw-logs SVC=apisix
   make gw-logs SVC=vector
   make gw-logs SVC=migrate
```

### 7. ClickHouse access

Database `llm_gateway` (tables `request_log`, `request_bodies`, `service_log`,
`usage_log`, `billing_ledger`, `billing_discrepancies`, `cost_recalc_audit`,
`request_signals`, `session_model_facts`, `scoring_model_weights`,
`model_registry`; migrations in `conf/sql/migrations/`).
All access is authenticated (RUNBOOK-SECRETS); conversation bodies live in
`request_bodies`, readable only by `ops_admin`.

```bash
# HTTP interface (ops_admin basic auth)
curl -u "$CH_OPS_USER:$CH_OPS_PASSWORD" -s \
  'http://localhost:8123/?database=llm_gateway' --data 'SHOW TABLES'

# Native client inside the container (default user, localhost-only)
podman exec -it gw-clickhouse clickhouse-client --password "$CLICKHOUSE_PASSWORD" \
  --database llm_gateway
```

### 8. Billing totals ops

[`res/scripts/cost/billing-totals.sh`](../../res/scripts/cost/billing-totals.sh) logs the
previous day's gateway-side per-provider/model token totals from `request_log`
for audit (as `ops_admin`). Upstream API comparison and writes into
`billing_discrepancies` are v2 scope. Run daily via cron at 02:00, or manually:

```bash
bash res/scripts/cost/billing-totals.sh
```

Inspect flagged rows:

```bash
curl -u "$CH_OPS_USER:$CH_OPS_PASSWORD" -s 'http://localhost:8123/?database=llm_gateway' \
  --data 'SELECT * FROM billing_discrepancies ORDER BY flagged_at DESC LIMIT 20 FORMAT TSVWithNames'
```

### 9. APISIX Dashboard UI

APISIX 3.13+ ships an embedded Dashboard UI (`conf/config.yaml`:
`deployment.admin.enable_admin_ui: true`). No separate `apisix-dashboard`
container is used. It is served by the Admin API on loopback only
(REQ-SECURITY-HARDENING FR-6.2), so open:

```
http://127.0.0.1:9180/ui/
```

When prompted, authenticate with the Admin API key (`ADMIN_KEY` in `.env`);
the UI reads/writes the same etcd config store the gateway serves from.
Rootless podman sources forwarded connections from one of the container's own
networks, so `conf/config.yaml` `allow_admin` admits `10.99.0.0/16` alongside
loopback; the API key is still required for every admin operation.

> **Route caveat:** routes created in the UI MUST NOT use the `relay-`
> prefix. `res/scripts/lifecycle/seed-routes.sh` treats every `relay-*` route as
> gateway-owned and deletes any that are absent from `conf/apisix.yaml`.

Prod (`docker-compose.prod.yml`) does not publish the admin port: reach it
via `podman exec gw-prod-apisix curl ...`.

### 10. Maintenance timers

`make gw-start` installs the `gateway-compose` unit; `make gw-install-timers`
renders and enables the maintenance timers from `res/systemd/templates/`:
stack healthcheck (every 5 min), usefulness crunch + session-facts rebuild
(daily 00:00), ClickHouse backup (daily 02:30), model-attribution check
(daily 06:00), provider-sync pricing refresh (hourly), and score refit
(weekly, Sun 03:00).

```bash
make gw-install-timers
systemctl --user list-timers 'gateway-*'
```

### 11. WORKSPACE-RP log collection

The Vector config carries a second source, `journald_rp`, that tails the
`workspace-rp.service` user unit and writes rows to `llm_gateway.service_log`
(migration `000017`). Two host-side steps are required once per host:

```bash
# 1. Let the deploying user read the journal (log out and back in after this).
sudo usermod -aG systemd-journal "$USER"

# 2. Restart the stack so the kept supplementary group and the journal
#    mounts (declared in both compose files) take effect.
make gw-restart
```

The Vector container mounts `/run/log/journal` and `/var/log/journal`
read-only and carries the caller's supplementary groups (`group_add:
keep-groups`, rootless Podman). Verify rows arrive:

```bash
curl -u "$CH_OPS_USER:$CH_OPS_PASSWORD" -s 'http://localhost:8123/?database=llm_gateway' \
  --data 'SELECT service, level, count() FROM service_log GROUP BY service, level'
```

No rows appear when the deploy user is not in `systemd-journal`, when the
`workspace-rp.service` unit has not started, or when the journal has no
entries for the current boot.

## Verification

After bring-up, all of the following must hold:

1. `podman ps` shows apisix, clickhouse, vector, openbao, prometheus, grafana,
   etcd running.
2. `curl http://localhost:9080/apisix/status` returns a JSON status payload.
3. `curl http://localhost:8123/ping` returns `Ok.`.
4. `make ch-migrate-status` reports the highest applied migration (`24`).
5. `curl http://127.0.0.1:3030/api/health` returns 200.
6. Security matrix (REQ-SECURITY-HARDENING V7) passes: unauthenticated
   ClickHouse query → 401; `grafana_ro` DDL/INSERT → denied;
   `request_bodies` invisible to `grafana_ro`; `ss -tlnp` shows only
   9080/9081/9443/9444 public plus loopback 8123/8124/3030/9180.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| apisix exits immediately | Missing/invalid `.env` | Check `logs apisix`; fix `.env` per RUNBOOK-SECRETS |
| apisix up but routes 404 | etcd not seeded / stale | re-run `make gw-start`; verify the APISIX plugin registry and etcd |
| `network dataops_default not found` | External network missing | `podman network create dataops_default` |
| ClickHouse tables missing | init.sql only runs on empty volume; migrations not applied | `make ch-migrate` (dirty state: `make ch-migrate-force V=N`); check `make gw-logs SVC=migrate` |
| ClickHouse 401 from scripts | `CH_OPS_USER`/`CH_OPS_PASSWORD` not exported | Source `.env` in the shell / cron unit |
| Vector insert auth failures | `CH_VECTOR_PASSWORD` rotated but vector not restarted | `make gw-restart-service SVC=vector` |
| OpenBao sealed / token rejected | Volume reset or wrong `OPENBAO_TOKEN` | See [RUNBOOK-KEYS](RUNBOOK-KEYS.md); `podman exec gw-openbao` to inspect |
| Grafana datasource errors | `CH_GRAFANA_RO_PASSWORD` not set or user not provisioned | `make ch-provision`; restart grafana |
| Grafana login rejected everywhere | Edge proxy not in `GF_AUTH_PROXY_WHITELIST` or header stripped at edge | See [RUNBOOK-EDGE-PROXY](RUNBOOK-EDGE-PROXY.md) |
