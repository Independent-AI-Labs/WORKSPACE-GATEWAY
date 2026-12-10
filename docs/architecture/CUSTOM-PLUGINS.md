# Custom Plugins

**Date:** 2026-07-17

Extract-testable-core pattern: `*_lib.lua` (pure logic) + `*.lua` (APISIX
adapter). Seven plugins are registered in `conf/config.yaml`:
`key-resolver`, `key-meta`, `provider-oauth`, `provider-sync`, `redact`,
`thinking-display`, `sse-usage`. All sources live in
[`plugins/custom/`](../../plugins/custom/).

## key-resolver

**File:** `key-resolver.lua` (427 lines)
**Priority:** 2555 | **Phase:** access | **Routes:** federated (opencode + kimi)

- `vgw-*`: OpenBao lookup, cache in `key_cache` shared dict, inject upstream
  `Authorization`
- Non-`vgw-`: passthrough bearer token
- Sets `X-Gateway-Key-Id`, `X-Gateway-Tenant-Id`, `X-Gateway-User-Id`

| Error | Status |
|-------|--------|
| Missing Authorization | 401 |
| Key not found / revoked | 401 |
| OpenBao unreachable | 503 |
| key_cache missing | 500 |

OpenBao path: `secret/data/gateway/keys/<token>`

## key-meta

**File:** `key-meta.lua` (61 lines)
**Priority:** 2530 | **Phases:** access, log | **Routes:** all keyed relay routes

Computes hash of request identity for `limit-count` scoping via header
`X-Key-Hash` (`http_x_key_hash`). Not enabled on llamafile or
`gateway-provider-sync` (those use `remote_addr` for rate limiting).

## provider-oauth

**File:** `provider-oauth.lua` (388 lines); libraries `oauth_device.lua`,
`oauth_jwt.lua`, `oauth_store.lua`, `oauth_session.lua`, `oauth_broker.lua`
**Priority:** 2560 | **Phase:** access | **Routes:** `relay-kimi*`, `relay-openai`

Generic OAuth device/browser authentication for any provider. All provider
differences are per-route config in `conf/apisix.yaml` (`auth_base`, protocol
engine `rfc8628` or `chatgpt_device`, endpoints, client_id, UA, OpenBao
prefixes, key-rejection, header extras). Adding a gateway-exec OAuth provider
is config plus a provider YAML, not new Lua.

Anthropic is not a `provider-oauth` provider: its subscription path uses
the built-in OpenCode `anthropic` provider with a maintained community auth
plugin running client-side, so the gateway holds no Anthropic credential. See
[SPEC-PROVIDER-ANTHROPIC](../specifications/SPEC-PROVIDER-ANTHROPIC.md).

Grok is likewise not a `provider-oauth` provider: the OpenCode Grok engine (or
grok-build) holds the xAI subscription token and the gateway relays `/grok/*`.
See [SPEC-PROVIDER-XAI](../specifications/SPEC-PROVIDER-XAI.md).

## provider-sync

**File:** `provider-sync.lua` (223 lines); libraries
`provider_sync_catalog.lua` (414 lines), `provider_sync_metadata.lua`
(202 lines), `provider_sync_pricing.lua` (135 lines),
`provider_pricing.lua`, `provider_sync_aliases.lua`, `provider_sync_contract.lua`
**Priority:** 2570 | **Phase:** access (+ `plugin.init()` warmup timer)
**Route:** `gateway-provider-sync` (`/gateway/providers*`)

Gateway-managed provider catalog and client config service. Reads static
provider definitions from `conf/providers/*.yaml`, enriches with model
metadata and pricing, and serves read-only HTTP endpoints (including
`POST /gateway/providers/sync`) directly in the access phase.
`provider_sync_pricing` is the sole writer of `pricing:*` keys in the
`gateway-cache` shared dict, keyed by canonical model id.

## redact

**Files:** `redact.lua` (175 lines), `redact_lib.lua` (101 lines), `redact_walk.lua` (61 lines)
**Priority:** 2500 | **Phases:** access, header_filter, body_filter, log

Loads `conf/redact-patterns.json`. Replaces PII in request `messages[]`
with tokens (`[EMAIL_1]`, etc.), re-hydrates in response `body_filter`.
Luhn check on credit card patterns.

## thinking-display

**Files:** `thinking-display.lua` (69 lines), `thinking_display_lib.lua` (75 lines)
**Priority:** 2510 | **Phase:** access | **Routes:** `relay-anthropic`, `relay-anthropic-coding-plan`

Claude 4.7+ models default `thinking.display` to `omitted`. On `POST`
`/v1/messages` bodies that leave `display` unset, the plugin sets the
configured value (`summarized`) so clients see thinking summaries. Non-JSON
bodies, bodies that already carry `display`, and thinking types that reject it
pass through unchanged. On the subscription upstream, summarized responses
arrive as one burst; `sse-usage` marks those rows `buffered = 1`.

## sse-usage

**Files:** `sse-usage.lua` (485 lines), `sse_usage_lib.lua` (310 lines)
**Priority:** 2400 | **Phases:** access, header_filter, body_filter, log

Extracts `usage` and model from SSE final chunk or JSON body. Inserts
`usage_log` via `ngx.timer.at(0, ...)` (cosockets forbidden in log phase)
as the `apisix_rw` ClickHouse user (`clickhouse_user` +
`clickhouse_password_env` route config; env declared in `nginx_config.envs`).
Retries ClickHouse INSERT 3x with backoff. Cost fields come from
`cost_calc` (`get_pricing`, `compute_cost`, `resolve_cost`).

### usage_log columns (inserted)

`event_id`, `request_id`, `model`, `model_raw`, token breakdown (incl.
`cache_write_tokens`), per-category costs, `key_id`, `api_key_id`, `aborted`,
`is_stream`, `buffered`, `provider_refused`, `purpose` (from
`X-Gateway-Purpose`), `ttft_first_byte_ms`, `ttft_content_ms`, `duration_ms`,
`cost`, `cost_source`, `reported_cost`, `provider_id`, `pricing_source`,
`pricing_snapshot`, `timestamp`. Full schema:
[`TELEMETRY-AND-SCHEMA.md`](TELEMETRY-AND-SCHEMA.md).

## Library modules (not registered plugins)

| Module | Lines | Purpose |
|--------|-------|---------|
| `cost_calc.lua` | 222 | Read-only pricing consumer: `get_pricing` / `compute_cost` / `resolve_cost` / per-category breakdown |
| `model_registry.lua` | 73 | GENERATED from `conf/model-registry.yaml` (alias map, canonical ids); regenerate via `res/scripts/telemetry/gen-model-registry.sh` |
| `provider_sync_catalog.lua` | 414 | Provider/model catalog for `provider-sync` |
| `provider_sync_metadata.lua` | 202 | models.dev metadata join, OpenCode entry/variant builder, limit scaling (pure) |
| `provider_sync_pricing.lua` | 135 | Pricing sync; sole writer of provider-scoped `pricing:*` and snapshots |
| `provider_pricing.lua` | 113 | Pure billed-price resolution (provider overrides, else models.dev) |
| `provider_sync_aliases.lua` / `provider_sync_contract.lua` | 29/36 | Model-alias entries; auth-mode contract (mode suffixes and labels) |
| `sse_usage_lib.lua` | 310 | Pure logic for `sse-usage` (token extraction, buffered-delivery classification) |
| `thinking_display_lib.lua` | 75 | Pure logic for `thinking-display` |
| `redact_lib.lua` | 101 | Pure logic for `redact` |
| `redact_walk.lua` | 61 | Request-body schema traversal for `redact` (Chat Completions + Responses) |
| `upstream_pool_lib.lua` | 74 | Upstream key-pool selection and cooldown/disable rules for `key-resolver` |
| `oauth_device.lua` / `oauth_jwt.lua` / `oauth_store.lua` | 298/60/118 | `provider-oauth` helpers: protocol engines, JWT decode/hash, OpenBao CRUD |
| `oauth_session.lua` / `oauth_broker.lua` | 73/18 | Shared OAuth session/refresh logic; gateway-side device-code generation |
