# AUDIT-SECURITY-ARCHITECTURE-2026-12-11

**Date:** 2026-12-11
**Status:** Complete (pending operator review; remediation gated)
**Scope:** Production readiness of WORKSPACE-GATEWAY on a private network.
All endpoints, CI/CD gaps, secrets/data protection, architecture. Prod stack
on this host included; current dev paths preserved. Public edge
(`workspaceguardrails.com`) RETAINED for public data disclosure (operator
order 2026-12-11). TLS follows the WORKSPACE-CI Let's Encrypt DNS-01 pattern.
**Method:** read-only live probes via scripts (podman from scripts per
operator rule), file review, test runs. Remediation is tracked separately in
[REMEDIATION-PLAN-2026-12-11](REMEDIATION-PLAN-2026-12-11.md).

Prior audits consulted: AUDIT-OAUTH-LOGIN-SURFACE-2026-08 (Open),
AUDIT-GATEWAY-DESTRUCTIVE-PATHS-2026-08-21, AUDIT-GATEWAY-FULL /
PROVISIONING / SCORING 2026-11-29 (logs through 2026-12-04).

Severity: CRIT / HIGH / MED / LOW / INFO. Status: OPEN / VERIFIED / ACCEPTED.

---

## 1. Exposure baseline (verified 2026-12-11)

Host listeners (`ss -tlnp`), gateway-relevant:

| Port | Bind | Service | Policy (FR-6.2) |
|---|---|---|---|
| 9080 | `*` (public) | APISIX data plane | public by design today |
| 9443 | `*` (public) | APISIX "TLS" | **no SSL config found in repo** |
| 9180 | 127.0.0.1 | Admin API + embedded UI | loopback OK |
| 8123 | 127.0.0.1 | ClickHouse HTTP | loopback OK |
| 3030 | 127.0.0.1 | Grafana | loopback OK |
| 2379/8200/8080/9090/9100 | unpublished | etcd/OpenBao/Vector/Prom/metrics | exec-only OK |

Public edge path: cloudflared tunnel (host) -> wiki nginx (WORKSPACE-CI) ->
`gw-edge` bridge -> Grafana `10.99.60.3:3000`, auth-proxy allowlist
`10.99.60.2/32 + 127.0.0.1/32` (RUNBOOK-EDGE-PROXY). Retained per operator.

### Findings

- **SEC-01 (HIGH, OPEN): public data plane.** `0.0.0.0:9080/9443`
  (`res/docker/docker-compose.yml:20-27`). Operator target: private network,
  no public URLs except the retained edge. Data plane must bind to a private
  interface/loopback; client reachability redesign required.
- **SEC-02 (HIGH, OPEN): 9443 published, TLS broken.** Live probe: plain
  HTTP to 9443 returns nginx "400 The plain HTTP request was sent to HTTPS
  port"; TLS handshake fails (`tlsv1 alert internal error`); **zero SSL
  objects in live etcd** (`GET /apisix/admin/ssls` = empty); no certs in
  repo. Dead public surface. Remove or issue a real cert (LE pattern, §9).
- **SEC-03 (MED, OPEN): Admin API allowlist too broad.**
  `conf/config.yaml:19-31` admits `10.99.0.0/16` (all stack subnets, dev+prod)
  plus loopback. Any container on any gw network can reach the Admin API
  (key still required). `enable_admin_ui: true`. Tighten to the seeding
  sources actually used; consider disabling the UI in prod.
- **SEC-04 (MED, OPEN): etcd root password in container env.**
  `docker-compose.yml:305-307` sets `ETCDCTL_USER=root:${ETCD_ROOT_PASSWORD}`
  for the distroless healthcheck (commit 0529f6e, Dec 10). Readable via
  `podman inspect`. Side effects: every `podman exec etcdctl` inherits root;
  broke the Stage-8 security probes (CI-01). Prefer a least-privilege
  healthcheck user or an exec-form probe without stored creds.
- **SEC-05 (HIGH, OPEN): host-wide public listeners beyond gateway.**
  `ss -tlnp` shows `*:6379/6380` (redis), `*:5432/5433` (postgres),
  `*:8200` (workspace OpenBao), `*:8080/8443`, `*:3000` (next-server),
  `*:8888`, `*:9091`, `*:9082`, `*:19081`, `*:18082`, `*:8081`,
  `0.0.0.0:9999` (python), `0.0.0.0:22`. Cross-project, but a private-network
  production host must not expose these. Firewall/bind audit needed
  (operator + sibling projects).

## 2. Endpoint authN/Z (per-route, verified live 2026-12-11)

Route auth model (conf/apisix.yaml, 19 committed routes):

| Class | Routes | Gateway authN | Upstream credential |
|---|---|---|---|
| Passthrough (own-key) | opencode, opencode-zen, kimi-key(-v1), zai-key(-v1), anthropic(-coding-plan), grok, token-plan(-cn) | **none** (key-meta only) | client-supplied, byte-identical |
| Federated virtual-key | opencode-federated, kimi-federated(-v1) | key-resolver (OpenBao `vgw-`) | gateway env (`OPENCODE_API_KEY` / `KIMI_API_KEY`) |
| Provider OAuth | openai, kimi(-v1) | provider-oauth (device/browser) | gateway-custodied tokens |
| Local no-auth | llamafile | none | none (LAN upstream) |
| Catalog | gateway/providers | none (public metadata) | n/a |

Live rejection probes (all passed): Admin API no-key 401; ClickHouse
unauth 403; OpenBao KV no-token 403; Grafana spoofed `X-WEBAUTH-USER`
from non-edge source 401 (both gw-ch name and own gw-edge IP);
`grafana_ro` SELECT on `request_bodies` ACCESS_DENIED; etcd/OpenBao not
resolvable from gw-grafana (network segmentation holds); etcd true
unauth read rejected ("user name is empty").

### Findings

- **SEC-13 (HIGH, OPEN): unauthenticated open relay on passthrough
  routes.** Probe: `POST /anthropic/v1/messages` with NO credential reached
  `api.anthropic.com` (upstream returned 401 `x-api-key header is required`,
  `request_id` from Anthropic). The gateway forwards any client to any
  upstream; only the upstream rejects. On the public 9080 bind this is an
  open proxy / abuse + telemetry-pollution surface. `limit-count` keys on
  `http_x_key_hash` (empty for keyless callers -> one shared bucket).
  Private binding (SEC-01) is the primary mitigation; consider a gateway
  edge auth or per-IP allowlist for passthrough routes.
- **SEC-14 (HIGH, OPEN): live route drift: 23 live vs 19 committed.**
  Live etcd carries 4 routes absent from the repo: `relay-gemini`,
  `relay-gemini-code-assist`, `relay-antigravity`,
  `relay-antigravity-business` (Google upstreams). No provider YAML, no
  `cost_calc.ROUTE_PROVIDERS` mapping, no tests, no REQ. They WILL be wiped
  by the next `gateway-apply.sh`/seed (repo is source of truth). This is the
  root cause of the unpriced `gemini-4-*` rows (OPS-02). Reconcile: commit
  them properly or remove.
- **SEC-15 (MED, OPEN): `KIMI_API_KEY` unset in apisix.** kimi-federated
  routes reference `upstream_key_env: KIMI_API_KEY` but it is not in `.env`
  nor the container env (verified `unset`). Federated Kimi virtual-key path
  is non-functional; key-resolver will fail to inject. Either provision the
  key or drop the routes.
- **SEC-16 (LOW, OPEN): Vector ingest unauthenticated.** `POST
  http://vector:8080/ingest` with `{}` returns 200 from gw-apisix. Only
  apisix shares gw-ingest, so exposure is limited, but there is no ingest
  auth/shared-secret; a compromised apisix can forge telemetry. Add a token
  or mTLS if ingest integrity matters for billing.
- **SEC-17 (INFO): rate limits are per-worker `policy: local`.** Not
  cluster-wide; approximate under multi-worker. Acceptable for dev; note
  for prod abuse resistance.

## 3. Public edge (retained): verified 2026-12-11

Edge contract (RUNBOOK-EDGE-PROXY) live re-verification:

- Spoofed `X-WEBAUTH-USER: attacker` / `admin` through
  `https://workspaceguardrails.com/grafana/` -> identity stays the fixed
  public embed user `wiki-embed` (Viewer, org 1, non-admin). Client header
  is stripped/overwritten. **Contract holds.**
- Unauthenticated public access = `wiki-embed` Viewer (intended public
  data disclosure). No header needed; edge injects its own.
- Public SQL boundary (via `/api/ds/query`, arbitrary rawSql as Viewer):
  `request_bodies` ACCESS_DENIED; `system.users` ACCESS_DENIED;
  `request_log`/`usage_log` metadata readable; key columns are identifiers
  only (`api_key_id`, `key_id`), no raw secrets. Boundary = `grafana_ro`
  grants. **Holds.**

### Findings

- **SEC-18 (HIGH, OPEN): public arbitrary SQL, no resource limits.**
  Any internet client can run arbitrary SELECTs as `grafana_ro` through
  the edge (Viewer may query datasources). Grants bound the data, but
  `grafana_ro` has `max_execution_time=0`, `max_memory_usage=0`,
  `max_threads=32` (verified live) -> public DoS vector on ClickHouse,
  and metadata disclosure beyond the dashboards. Actions: set
  `max_execution_time`/`max_memory_usage`/`max_threads` on `grafana_ro`;
  decide whether raw SQL should be public at all (edge rule or Grafana
  RBAC to restrict `/api/ds/query`); operator confirms disclosure scope.
- **SEC-19 (LOW, OPEN): datasource list readable by Viewer.**
  `GET /api/datasources` 200 for the public embed user; leaks internal
  datasource names/URLs (`http://prometheus:9090`). Grafana 13 behavior;
  restrict at edge if not needed publicly.
- **SEC-20 (INFO): `GF_AUTH_PROXY_AUTO_SIGN_UP=true`.** Any identity the
  edge ever forwards auto-creates a Viewer. Safe today (fixed embed user);
  becomes an account-creation path if the edge config drifts. Keep the
  runbook verification matrix in CI.

## 4. Secrets and data protection

- **SEC-06 (HIGH, OPEN): leaked secrets rotation unverified.**
  AUDIT-GATEWAY-FULL §1.4 (Nov 29): CLICKHOUSE_PASSWORD, ADMIN_KEY, AWS
  bedrock token, Keycloak password, ETCD_ROOT_PASSWORD echoed into guard
  logs. No rotation evidence found. Operator action.
- **SEC-07 (HIGH, OPEN): plaintext secret copies still on ws-fast.**
  `docker_openbao-data`, `docker_etcd-data` named volumes still exist
  (verified `podman volume ls`). Audit said remove after confidence period.
  Prod equivalents (`workspace-gateway-prod_prod-openbao-data`,
  `prod-etcd-data`) are also unencrypted named volumes; prod has never had
  the LUKS bind-mount treatment dev got.
- **SEC-08 (HIGH, OPEN): backups unencrypted.** `/mnt/ws-backup` is NTFS
  (`/etc/fstab` UUID 3466BD2C66BCF02A, fuseblk, umask 0077). Nightly archives
  contain full conversation bodies (`request_bodies`). No encryption at rest
  on the backup disk; NTFS gives no POSIX ACLs. 5 archives, 155 G.
- **SEC-09 (LOW, OPEN): secrets dir mode drift.**
  `~/.local/share/gateway-secrets/{openbao,etcd}` now 0755 (audit: 0700).
  Parent 0700 still shields; restore modes.
- **SEC-10 (INFO): .env perms.** `.env`/`.env.prod` 670 agent:agent
  (private group). Acceptable; note group membership must stay empty.
- **SEC-11 (MED, OPEN): OpenBao plaintext transport + file backend.**
  OAUTH-008 Accepted (internal `http://gateway-openbao:8200`); file backend
  not self-encrypting (LUKS boundary only). Re-evaluate for prod: TLS to
  OpenBao or documented acceptance; prod secrets volume encryption.
- **SEC-12 (MED, OPEN): full-body capture PII surface.** 100 MiB req/resp
  caps (operator order Nov 29) store complete conversations incl. tool
  output. Redaction plugin present on all routes (19 committed + 4
  live-only; 8 patterns, secrets-focused) but PII beyond secrets is not
  redacted; retention (13 mo bodies) must be re-verified for production
  disclosure risk. Backups inherit the same data (SEC-08).

## 5. CI/CD gaps

- **CI-01 (MED, OPEN): Stage-8 security probes broken (false failures).**
  `tests/e2e/test_security_lockdown.sh:135,140`: the "unauthenticated" etcd
  probe inherits `ETCDCTL_USER=root` from container env (SEC-04); the
  `--user` probe hits etcdctl's env/flag conflict. RBAC itself verified
  intact (true unauth read rejected: "user name is empty"). `make test`
  currently 7/8 because of this. Fix: `-e ETCDCTL_USER=` on the unauth
  probe; env-only auth on the root probe.
- **CI-02 (HIGH, OPEN): gates are local-only.** All enforcement is
  pre-commit/pre-push hooks on this host (ci-profile.yaml, tier strict).
  No server-side CI; `--no-verify` or another clone bypasses everything.
  Production needs a enforced remote gate or signed-push policy.
- **CI-03 (MED, OPEN): no CVE gate in this repo.** `osv-scanner.toml`
  exists; WORKSPACE-CI installs osv-scanner, but no gateway hook/target
  runs it. Dependency pinning hook checks versions, not vulnerabilities.
- **CI-04 (MED, OPEN): image supply chain.** Third-party images
  digest-pinned (good). Custom apisix/openbao images are `localhost/...` images carrying the latest tag,
  built locally; no registry, no signing, no SBOM, no rebuild reproducibility
  check. Prod deploy = `gateway-prod.sh build` on the host; no versioned
  artifact, no rollback path.
- **CI-05 (MED, OPEN): test coverage gaps for production.** Live-API tests
  skipped unless RUN_LIVE_API_TESTS=1; prod tests skip when prod down;
  OAuth upstream coverage incomplete (OAUTH-019); route execution order
  untested (OAUTH-017); Stage-8 false failures (CI-01).
- **CI-06 (MED, OPEN): `make test` swallows plugin-test failure.**
  Makefile:428-431 runs `$(MAKE) plugin-test; bash tests/run_all.sh`: 
  the `;` discards the plugin-test exit code. A broken plugin can pass
  the gate. Use `&&`.
- **CI-07 (LOW, OPEN): `make lint` is syntax-only.** `bash -n` per script
  + YAML validation; no shellcheck, no sqlfluff in the gate (AGENTS.md
  mandates sqlfluff but it is manual). Name overstates coverage.
- **CI-08 (MED, OPEN): prod redeploy has downtime and no rollback.**
  `gateway-prod.sh redeploy` = down -> start -> verify. Single mutable tag
  `localhost/workspace-gateway:0.1.0` rebuilt in place; previous artifact
  is not retained/tagged; no blue/green or quick rollback. Prod verify
  also initiates a real Kimi device-flow record on every run.

## 6. Operational reliability (production blockers)

Verified live 2026-12-11 (details: assessment run earlier today):

- **OPS-01 (HIGH, OPEN): nightly crunch failing 8 consecutive nights
  (Dec 4-11).** Fetch `MEMORY_LIMIT_EXCEEDED` at the 8 GiB query cap
  (JoiningTransform); 100 MiB bodies outgrew the bounded-fetch design.
  `request_signals` stops at Dec 10 05:52 (manual run); coverage gap
  Dec 3 -> now. `session_model_facts` stale since Dec 3 22:14 UTC.
- **OPS-02 (MED, OPEN): provider-sync failing hourly since Dec 10.**
  Guard correctly flags 4 unpriced gemini-4 rows (new carbon/hydrogen
  variants). Needs pricing overrides + recalc.
- **OPS-03 (MED, OPEN): attribution-check failing daily.** 191 mismatches
  (177 billing). Needs `gw-fix-model-attribution APPLY=1`.
- **OPS-04 (MED, OPEN): weekly score-refit failed Dec 6 (203/EXEC).**
  `refit-score.sh` + `build-session-facts.sh` are 100644 in git; exec only
  via local ACLs. Unit re-rendered Dec 10; next run Dec 13 unverified.
- **OPS-05 (MED, OPEN): podman healthchecks never execute.** All gw
  containers "starting" 30 h+, `State.Health.Log` null. The 5-min compose
  healthcheck supervisor passes, but container health status is unreliable
  and `depends_on` condition semantics are unreliable.
- **OPS-06 (MED, OPEN): no alerting on maintenance-unit failures.**
  Backup-freshness alert exists; crunch/sync/attribution/refit failures
  sat unnoticed for days. Add failure alerting (Grafana or systemd
  OnFailure).

## 7. Architecture

- **ARCH-01 (HIGH, OPEN): single-host SPOF.** Dev + prod + edge + CI all on
  one VM. Prod stack currently stopped/uninstalled (Sep 27 runbook); prod
  volumes kept. Production plan must state the failure domain explicitly.
- **ARCH-02 (MED, OPEN): prod observability gap.** Prod has no
  Prometheus/Grafana; dev Grafana reads prod CH over `gw-metrics-prod`;
  prod apisix scrape target deferred (runbook W3).
- **ARCH-03 (MED, OPEN): cross-project blast radius.** APISIX dual-homed on
  `dataops_default`; host runs many sibling services with public listeners
  (SEC-05). A gateway compromise reaches shared networks.
- **ARCH-04 (INFO): dev/prod separation is sound.** Separate project,
  `.env.prod`, baked config image, no shared mounts
  (RUNBOOK-DEV-PROD-SEPARATION). Preserve these paths (operator order).
- **ARCH-05 (MED, OPEN): capacity.** ws-fast 58% used (1006G/1.8T); bodies
  growing with 100 MiB caps; archive tier same physical disk (C-1 accepted);
  backup disk 11T NTFS. Growth alerting exists; re-check budget for prod.
- **ARCH-06 (MED, OPEN): prod has no resource limits.** Dev compose carries
  `cpus`/`mem_limit` on all 7 services (Nov-29 fix); prod compose has NONE.
  A prod body-scan or merge storm can freeze the host exactly like the
  Nov-29 incident. Parity required before prod cutover.
- **ARCH-07 (LOW, OPEN): prod config isolation is partial.** Only apisix
  is artifact-baked. Prod ClickHouse/Vector/OpenBao still bind-mount
  `conf/` + `res/docker/clickhouse-provision.sh` from the repo checkout, so
  a repo edit changes prod behavior on recreate. RUNTIME-TOPOLOGY's "mounts
  no conf/ paths" claim is apisix-only. Document or bake the rest.
- **SEC-21 (MED, OPEN): prod public surface parity.** Prod publishes
  `0.0.0.0:9081/9444` (same open-relay + broken-TLS issues as dev, SEC-01/02/13)
  and carries the same etcd root-in-env (SEC-04). Private cutover must cover
  both stacks.

## 8. Private-network target design (proposal, operator sign-off needed)

Constraints: dev paths preserved (clients use `http://localhost:9080/...`);
public edge retained for disclosure; prod host VM in scope; LE DNS-01 for
TLS. Host LAN: `enp11s0 192.168.50.63/24`. Public edge is an **outbound
cloudflared tunnel**: no inbound public port is required for it.

1. **Default-deny inbound host firewall.** Allow only: loopback, private
   LAN (192.168.50.0/24) to the gateway data port, and SSH (key-only).
   Drop everything else inbound. The cloudflared tunnel is outbound, so
   the retained public edge keeps working with zero inbound public ports.
   This also closes the sibling-service public listeners (SEC-05) at the
   host boundary without touching each project.
2. **Data plane binds private.** Change compose publishes from
   `9080:9080`/`9443:9443` to `127.0.0.1:9080:9080` (+ optionally
   `192.168.50.63:9080:9080` for LAN/prod-VM clients). Dev localhost paths
   unchanged. Prod likewise `127.0.0.1:9081` (+ private NIC). Removes the
   open-relay exposure (SEC-01/13/21).
3. **Drop or fix 9443/9444.** TLS is broken and unused. Either remove the
   publishes, or issue a real cert via the WORKSPACE-CI LE DNS-01 role for
   an internal name (DNS-01 needs no public reachability) and seed an APISIX
   `ssl` object. Recommend remove unless internal TLS is explicitly wanted.
4. **Edge stays the only public surface.** Keep `/grafana/` disclosure;
   apply SEC-18 resource limits + decide raw-SQL exposure; keep the
   header-strip contract and its verification matrix in CI (SEC-20).
5. **Prod VM cutover.** Run the prod stack on the prod VM with: private
   binds, resource limits (ARCH-06), secrets on LUKS bind mounts (SEC-07),
   least-privilege etcd healthcheck (SEC-04), versioned image + rollback
   (CI-08). Observability: dev Grafana reads prod CH over a private bridge
   or WireGuard; add the deferred prod Prometheus scrape (ARCH-02).
6. **Secrets/backup.** Rotate leaked secrets (SEC-06); remove old plaintext
   volumes (SEC-07); encrypt the backup destination (SEC-08, LUKS volume or
   encrypted archive; replace NTFS).
7. **Admin hardening.** Tighten `allow_admin` to the actual seeding sources
   (SEC-03); disable admin UI in prod; keep key auth.

Phasing: (a) host firewall + private binds (dev preserved) -> (b) secrets/
backup/volumes -> (c) prod VM build with parity fixes -> (d) CI/CD gates ->
(e) hardening. Each phase verified by the lockdown matrix + `make test`.

## 9. TLS pattern (WORKSPACE-CI, to reuse)

`WORKSPACE-CI/res/ansible/roles/letsencrypt_dns`: certbot DNS-01 via
Cloudflare (`CLOUDFLARE_API_TOKEN`, zone env), creds file 0600, state dirs
0700, `--keep-until-expiring`, staging flag, publish fullchain 0644 /
privkey 0600 to consumer cert dir, reload hook script, systemd user timer
daily (`wiki-tls-issue/renew/verify/deploy` Make targets; certs under
`cloudflare/certs/<host>`). Gateway reuse: issue for the edge hostname
(already done by CI) and, if internal TLS is wanted, a separate internal
name; never expose ACME HTTP-01 publicly beyond the edge.

## 10. Open items carried from prior audits

- OAUTH-008 (Accepted): plaintext OpenBao transport -> SEC-11.
- OAUTH-011 (Partial): no `resty.lock` around Kimi refresh.
- OAUTH-014 (Open): abandoned device records lack storage TTL.
- OAUTH-016 (Open): route duplication yaml/.j2/provider metadata (drift
  guard exists: test_apisix_yaml_render; re-verify scope).
- OAUTH-017 (Open): runtime route ordering untested.
- OAUTH-018 (Open): OpenAI rewrite contract narrow (Codex-specific).
- OAUTH-019 (Open): OAuth upstream test coverage incomplete.
- AUDIT-GATEWAY-FULL operator items: secret rotation (SEC-06), old volumes
  (SEC-07), guard audit sink ownership (root-only, unverifiable here),
  opencode store relocation (DEFERRED by operator).

## 11. Execution log

- 2026-12-11: audit opened. Baseline exposure, secrets, CI/CD, reliability
  findings recorded from live probes (scripts under /tmp/opencode, podman
  via sanctioned CI binary) and `make test` (7/8; Stage-8 false failures
  root-caused to SEC-04 env inheritance). LE pattern documented from
  WORKSPACE-CI.
- 2026-12-11 (iter 2): per-route authN/Z matrix + live rejection probes.
  New findings: SEC-13 open relay (verified Anthropic 401 through gateway
  with no gateway auth), SEC-14 live route drift 23 vs 19 (gemini/antigravity
  live-only, root cause of OPS-02 unpriced rows), SEC-15 KIMI_API_KEY unset,
  SEC-16 Vector ingest unauthenticated, SEC-17 local rate limits. SEC-02
  refined: 9443 TLS listener exists but handshake fails; zero SSL objects.
  Verified-good controls recorded in §2. Next: CI/CD detail, edge contract
  re-verification, prod deployment design.
- 2026-12-11 (iter 3): public edge re-verified. Contract holds (client
  trust header stripped; fixed Viewer embed `wiki-embed`; bodies/system.users
  denied to grafana_ro). New: SEC-18 public arbitrary SQL with no resource
  limits (grafana_ro max_execution_time=0/max_memory_usage=0 verified),
  SEC-19 datasource list readable by Viewer, SEC-20 auto-signup note.
  Next: CI/CD detail, prod deployment design, redaction coverage.
- 2026-12-11 (iter 4): CI/CD + prod review. New: CI-06 (`make test` swallows
  plugin-test exit), CI-07 (lint syntax-only), CI-08 (prod redeploy downtime,
  no rollback), ARCH-06 (prod no resource limits), ARCH-07 (prod config
  isolation partial), SEC-21 (prod public surface parity). Redaction present
  on all routes (8 patterns; PII surface = SEC-12). Private-network target
  design drafted (§8): default-deny inbound firewall + private data-plane
  binds + outbound-only cloudflared edge + prod VM parity. Audit complete
  pending operator review; remediation plan carries all items.
