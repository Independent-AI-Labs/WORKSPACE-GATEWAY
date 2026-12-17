# REMEDIATION-PLAN-2026-12-11

**Date:** 2026-12-11
**Status:** Complete (all items gated on operator approval)
**Companion:** [AUDIT-SECURITY-ARCHITECTURE-2026-12-11](AUDIT-SECURITY-ARCHITECTURE-2026-12-11.md)
(findings IDs referenced below).

Operator constraints (2026-12-11):
- Prod host VM in scope; current dev paths preserved.
- Public edge `workspaceguardrails.com` RETAINED for public data disclosure.
- TLS via the WORKSPACE-CI Let's Encrypt DNS-01 pattern (no self-signed).
- Audit iteratively; fixes gated per item.

Priority: P0 = production blocker, P1 = before prod cutover, P2 = hardening.

## P0: restore trustworthy automation

| # | Finding | Action | Gate |
|---|---|---|---|
| R-01 | OPS-01 | Fix crunch fetch memory strategy (smaller blocks / per-window streaming / bounded body reads); backfill signals Dec 3 -> now; rebuild facts | operator |
| R-02 | OPS-04 | `chmod +x` refit-score.sh + build-session-facts.sh in git; verify refit runs | operator |
| R-03 | OPS-02 / SEC-14 | Reconcile live-only gemini/antigravity routes FIRST (commit provider YAMLs + routes + cost mapping + tests, or remove); then pricing overrides + `gw-recalc-costs SOURCE=unknown`; sync guard green | operator |
| R-04 | OPS-03 | `gw-fix-model-attribution APPLY=1`; check green | operator |
| R-05 | CI-01 | Fix Stage-8 etcd probes (`-e ETCDCTL_USER=` unauth; env-only root); `make test` 8/8 | operator |

## P1: private-network cutover (dev paths preserved)

| # | Finding | Action | Gate |
|---|---|---|---|
| R-06 | SEC-01 / SEC-13 | Bind data plane to private interface/loopback (primary open-relay mitigation); client config updates; keep edge path; consider edge auth/allowlist for passthrough | operator design sign-off |
| R-07 | SEC-02 | Remove 9443 or terminate real TLS (LE pattern); never plain public | operator |
| R-08 | SEC-03 | Tighten `allow_admin` to actual seeding sources; admin UI off in prod | operator |
| R-09 | SEC-04 | Least-privilege etcd healthcheck identity; drop root from container env | operator |
| R-10 | SEC-05 | Host firewall + sibling-service bind audit (cross-project) | operator |
| R-11 | SEC-06 | Rotate all Nov-29 leaked secrets; verify | OPERATOR ONLY |
| R-12 | SEC-07 | Remove old plaintext dev volumes after confidence period; prod secrets to LUKS bind mounts | operator |
| R-13 | SEC-08 | Encrypt backup destination (LUKS volume or encrypted archive format); NTFS replacement | operator |
| R-14 | ARCH-01/02/06/07, SEC-21 | Prod VM deployment design: failure domain, prod monitoring + scrape, resource limits, config isolation, private binds | operator |
| R-15 | CI-02 | Server-side enforcement or signed-push policy | operator |
| R-16 | CI-04/08 | Versioned prod artifacts + rollback (retain prior tag); blue/green or quick-rollback redeploy | operator |

## P2: hardening

| # | Finding | Action |
|---|---|---|
| R-17 | SEC-09 | Restore 0700 on secrets subdirs |
| R-18 | SEC-11 | OpenBao TLS or documented acceptance for prod |
| R-19 | SEC-12 | Redaction coverage re-verification on all routes; PII retention review |
| R-20 | CI-03 | Wire osv-scanner into a gate |
| R-21 | CI-05 | OAuth upstream tests, route-order test, live-API cadence |
| R-22 | OPS-05 | Root-cause podman healthcheck non-execution |
| R-23 | OPS-06 | Alert on maintenance-unit failures |
| R-24 | OAUTH-011/014/016/017/018 | Refresh lock, device TTL, route single-source, ordering tests, rewrite contract |
| R-25 | ARCH-03/05 | dataops dual-homing review; capacity budget for prod |
| R-26 | SEC-15 | Provision `KIMI_API_KEY` or drop kimi-federated routes |
| R-27 | SEC-16 | Vector ingest shared-secret/mTLS if billing integrity requires |
| R-28 | SEC-17 | Cluster-wide rate limiting (redis policy) for prod abuse resistance |
| R-29 | SEC-18 | Set `max_execution_time`/`max_memory_usage`/`max_threads` on grafana_ro; decide if raw SQL is public; restrict `/api/ds/query` at edge/RBAC if not |
| R-30 | SEC-19 | Restrict datasource list at edge (not needed publicly) |
| R-31 | SEC-20 | Keep edge verification matrix in CI; guard auto-signup drift |
| R-32 | CI-06 | `make test`: `plugin-test && run_all.sh` (stop swallowing exit) |
| R-33 | CI-07 | Add shellcheck + sqlfluff to the lint gate |

## Phasing (from audit §8 design)

(a) Host default-deny inbound firewall + private data-plane binds (dev
localhost paths preserved; edge stays outbound-only). (b) Secrets rotation,
backup encryption, old-volume removal. (c) Prod VM build with parity fixes
(limits, LUKS secrets, private binds, versioned artifact). (d) CI/CD gates.
(e) Hardening. Each phase verified by the lockdown matrix + `make test`.

## Execution log

- 2026-12-11: plan opened alongside audit. P0 items identified from live
  verification. Awaiting operator gates; nothing executed yet.
- 2026-12-11: plan complete through audit iter 4. 33 remediation items
  (P0 reliability, P1 private cutover, P2 hardening) + phasing. All gated
  on operator approval; no production changes made during the audit.
