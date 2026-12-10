# Open Issues and Changelog

Items still open between documentation and desired behavior. Fixed items
are summarized in the changelog only (not repeated in child docs).

## Open

### Cross-table token comparison

**[OPEN]** `request_log.prompt_tokens` / `completion_tokens` (Vector
`parse_json` on response body) often read **0 for SSE** because the body
is a multi-line stream. `usage_log` counts from `sse-usage` are accurate.
Comparing the two columns is apples to oranges.

### Billing totals and enrichment

**[OPEN]** `res/scripts/cost/billing-totals.sh` logs gateway-side totals only.
Upstream provider API comparison and `billing_discrepancies` writes are
v2 scope. `billing_ledger.rate_input` / `rate_output` are 0 until
a models.dev pricing snapshot lands in ClickHouse.

### Federated rate limits vs OpenBao headers

**[OPEN]** `key-resolver` can set `X-Gateway-Rate-Limit-*` headers, but
`conf/apisix.yaml` uses **static** `limit-count` (100 RPM per
`http_x_key_hash`) on opencode and federated routes. Per-key variable
limits from OpenBao are not wired in config today.

## Fixed changelog (summary)

| Date | Fix |
|------|-----|
| 2026-12 | `thinking-display` (`display: summarized`) runs on `relay-anthropic` and `relay-anthropic-coding-plan`; nightly crunch rebuilds `session_model_facts`; tier list rejects wide-CI models from top tiers |
| 2026-12 | Model Experience score v2: quality-risk tier list (p50/p51) replaces score cards (p47); migrations `000018`-`000024`; provider-sync and score-refit timers; `res/ansible` playbooks replaced by `gateway-apply.sh` / `gateway-systemd.sh` |
| 2026-11 | `relay-grok` client-held xAI passthrough (19 routes, 14 providers); context ceilings raised to 384000 on Go/Zen, Alibaba, Anthropic coding plan |
| 2026-09 | OpenCode provider sync: `gateway`/`llamafile` sources now join models.dev metadata by id (display name, reasoning, attachment/modalities, family, release_date, temperature, interleaved), emit OpenCode `variants` derived from `reasoning_options` (effort → npm-specific reasoning body), and clamp `limit.output` to the scaled context. Previously endpoint-sourced providers showed slugs, `reasoning: false`/`attachment: false`, no variants, and output > context (REQ-PROVIDER-SYNC FR-2.8/2.9/2.10) |
| 2026-07 | OpenCode Go/Zen split: `relay-opencode-zen` (`/opencode_zen/*` → `/zen/$1`) for free/Zen models (own-key only); Go providers renamed to `Workspace GW (OpenCode Go Own Key)` / `(OpenCode Go Virtual Key)`; `model_source.filter` excludes `*-free` from Go-tier catalogs |
| 2026-07 | Token estimation removed: `sse_usage_lib.count_tokens` byte heuristic deleted; token counts are upstream-reported only (unreported dimensions are explicit 0) |
| 2026-07 | etcd traditional mode; Admin API + `${{ADMIN_KEY}}` |
| 2026-07 | `request_id` in usage_log and request_log; `request-id` plugin |
| 2026-07 | `event_id` integer-seconds; model canonicalization both paths |
| 2026-07 | http-logger 256K / 1MiB body limits (since raised to 100 MiB each) |
| 2026-07 | `billing_ledger_mv` on usage_log INSERT |
| 2026-07 | golang-migrate `conf/sql/migrations/` (v4.19.1) |
| 2026-07 | relay-llamafile route; 3-provider sync-models |
| 2026-07 | Grafana join on `request_id`; dashboards p20/p21 |