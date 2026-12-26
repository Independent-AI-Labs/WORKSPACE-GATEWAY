# REQ-PROVIDER-SYNC: Provider Sync & Client Config Service

**Date:** 2026-07-17
**Status:** Active
**Type:** Requirements
**Specification:** [SPEC-PROVIDER-SYNC](../specifications/SPEC-PROVIDER-SYNC.md)

> Mandates a gateway-managed provider catalog: the `provider-sync` APISIX plugin
> parses static provider YAMLs from `conf/providers/`, enriches them with model
> metadata and pricing from `models.dev` or gateway endpoints, caches the result
> in the `gateway-cache` shared dict, and exposes read-only `/gateway/providers*`
> endpoints for OpenCode clients. `provider-sync` is the SOLE writer of
> `pricing:*` keys. Explicitly excluded: storing client secrets, replacing
> `provider-oauth`, and editing routing/upstream config.

---

**Cross-references:**
- [SPEC-PROVIDER-SYNC](../specifications/SPEC-PROVIDER-SYNC.md): companion specification
- [`plugins/custom/provider-sync.lua`](../../plugins/custom/provider-sync.lua): plugin phases and HTTP endpoints
- [`plugins/custom/provider_sync_catalog.lua`](../../plugins/custom/provider_sync_catalog.lua): catalog load/enrich/sync logic
- [`plugins/custom/provider_sync_pricing.lua`](../../plugins/custom/provider_sync_pricing.lua): sole `pricing:*` writer
- [`conf/providers/`](../../conf/providers): 14 provider definition YAMLs
- [`res/scripts/access/opencode-provider-login.sh`](../../res/scripts/access/opencode-provider-login.sh): V1 thin client login script
- [`res/opencode-plugin/workspace-gateway-auth.ts`](../../res/opencode-plugin/workspace-gateway-auth.ts): V1 gateway-exec OpenCode auth plugin
- [`res/opencode2-plugin/`](../../res/opencode2-plugin): OC2 gateway auth plugin package
- [`res/scripts/access/oc2-provider-config.mjs`](../../res/scripts/access/oc2-provider-config.mjs): OC2 provider config generator
- [`res/scripts/access/opencode2-provider-login.sh`](../../res/scripts/access/opencode2-provider-login.sh): OC2 login/setup wrapper
- [`res/scripts/access/install-oc2-gateway-auth`](../../res/scripts/access/install-oc2-gateway-auth): OC2 plugin installer
- [`conf/apisix.yaml`](../../conf/apisix.yaml): `gateway-provider-sync` route

---

## 1. Purpose & Scope

### 1.1 Purpose

Make the gateway the single source of truth for provider and model metadata so
that OpenCode clients can fetch a ready-to-use provider block and so that
billed pricing is resolved from the provider override or models.dev exactly
once, in one place. models.dev is a pricing/metadata registry, not a provider;
it is consulted only within each provider's declared namespace.

### 1.2 Scope

**This document OWNS the requirements for:**
- Provider definition YAML schema contract (`conf/providers/*.yaml`)
- Catalog enrichment (models.dev namespace, gateway/llamafile endpoints, static model metadata overlay)
- The `/gateway/providers*` HTTP endpoint family
- The `opencode-provider-login.sh` V1 client login flow and safe config merge
- The OC2 provider metadata, config generator, login wrapper, and auth plugin
- Endpoint security model and rate limiting
- Single-writer ownership of `pricing:*` cache keys

**This document DOES NOT:**
- Store or manage client credentials (client writes its own `auth.json`)
- Specify provider-specific OAuth flow internals (owned by the provider
  requirements; this client currently supports headless device authorization)
- Define cost computation (owned by `cost_calc`, a read-only consumer)

### 1.3 Terminology

| Term | Definition |
|------|------------|
| Provider | A configured upstream described by one YAML in `conf/providers/` plus its enriched model catalog |
| Enriched catalog | Provider definition + model metadata from the provider endpoint and models.dev, with pricing resolved separately (overrides then models.dev) |
| OpenCode provider block | JSON object inserted under `provider.<id>` in the OpenCode config |
| `pricing` | Declared pricing source, overrides, and missing-value policy |
| Provider-scoped pricing key | `pricing:<provider_id>:<canonical_model_id>`; provider identity is part of price identity |
| Pricing snapshot | Immutable generation containing the normalized provider rate cards |

## 2. Functional Requirements

### FR-1: Provider Definition Schema

| ID | Requirement |
|----|-------------|
| FR-1.1 | Each YAML in `conf/providers/` MUST contain exactly one provider document; the `id` field (not the filename) is authoritative. |
| FR-1.2 | Each provider MUST define: `id`, `name`, `route`, `npm`, `auth`, `options`, `model_source`. |
| FR-1.3 | `auth.type` MUST be one of `oauth`, `api_key`, `virtual_key`, `none`, `passthrough`; `oauth` requires `auth.plugin`. |
| FR-1.4 | `model_source.type` MUST be one of `models_dev_provider` (requires `provider`), `gateway` (requires `endpoint`), or `llamafile` (requires `endpoint`). |
| FR-1.5 | `pricing.source` MUST declare `models_dev` plus a `provider` namespace, or `unknown`. `pricing.overrides` is the **only** manual price declaration channel (per-model `input`/`output`/`cache_read`/`cache_write`/`reasoning`). models.dev is a pricing/metadata registry, not a provider. |
| FR-1.6 | `context_limit_pct` (default 100) and `context_limit_ceiling` (default 0 = no cap) MAY scale exposed context limits. |
| FR-1.7 | `model_aliases` MAY map alias ids to real model ids; aliases MUST receive a deep copy of the target model entry. |
| FR-1.8 | `model_source.filter` (optional) MAY carry `include` / `exclude` lists of Lua patterns matched against normalized model ids. `exclude` patterns MUST drop matching ids; a non-empty `include` list MUST keep only matching ids. Applies to every `model_source.type`. |
| FR-1.9 | Files that fail to parse or lack an `id` MUST be skipped with a warning, never causing a 5xx. |
| FR-1.10 | `auth.methods` (optional) MAY declare client auth methods as a list of `{ id, flow, label, route?, engine? }`. Canonical `flow` values are `device_authorization`, `authorization_code_pkce`, and `client_oauth`; the input alias `authorization_code` MUST normalize to `authorization_code_pkce`. A gateway-executed method (`device_authorization`, `authorization_code_pkce`) MUST declare `route`. A route-less `client_oauth` method is pure client-side metadata and MUST NOT provision a gateway route or credential. An optional `engine` is valid only for `client_oauth` and names the client-side engine (`grok`; omission means the Anthropic engine). `auth.methods` is independent of `auth.type`, so a `passthrough` provider may carry client-side methods. |

### FR-2: Sync & Enrichment

| ID | Requirement |
|----|-------------|
| FR-2.1 | Sync MUST acquire the `providers:lock` key (30s TTL) via `add`; a held lock MUST yield "sync already in progress" without error. |
| FR-2.2 | Sync MUST fetch `https://models.dev/api.json` with `User-Agent: Kimi CLI (Linux 6.17.0-35-generic x64)`; fetch failure MUST NOT abort sync (providers with endpoint sources still populate). |
| FR-2.3 | `gateway`/`llamafile` sources MUST query the configured endpoint (relative paths resolved against `http://localhost:9080`). Endpoint failure or zero ids MUST produce an empty model list plus an error log (explicit empty state; no static catalog substitution). `model_source.model_metadata` MAY overlay static metadata (name, limits, capabilities) onto endpoint-reported ids only; it MUST NOT introduce ids the endpoint did not report and MUST NOT declare pricing (cost comes only from `pricing.overrides` or models.dev). |
| FR-2.4 | Model ids MUST be normalized per `model_source.normalize` (`strip_prefix`, `lowercase`). |
| FR-2.5 | Sync MUST store `providers:raw`, `providers:enriched`, and `providers:ts` in `gateway-cache` with `stale_seconds` TTL (default 86400). |
| FR-2.6 | On plugin init, a warmup timer MUST run one sync with schema defaults when `warmup_on_init` is true. |
| FR-2.7 | Every model entry exposed to clients MUST carry a context limit whenever one is knowable. Limits resolve from the endpoint (or `model_source.model_metadata`), then the models.dev catalog (FR-2.8); `context_limit_pct`/`context_limit_ceiling` apply last. Models with no match anywhere remain without a limit. |
| FR-2.8 | For `gateway`/`llamafile` sources, each endpoint-reported id MUST be enriched with **metadata only** from the models.dev catalog by normalized-id match within the declared `pricing.source.provider` namespace, overlaying `name`, `family`, `release_date`, `reasoning`, `attachment`/`modalities`, `temperature`, `interleaved`, `reasoning_options`, and `limit`. Enrichment MUST NOT scan other models.dev providers, MUST NOT use "first provider in sorted-name order", MUST NOT overlay `cost`, and MUST NOT introduce ids the endpoint did not report; `model_source.filter` still applies. |
| FR-2.9 | Model entries returned by `GET /gateway/providers/{id}/opencode` MUST carry `variants` derived from the models.dev `reasoning_options` exactly as OpenCode derives them: each `effort` value maps to the npm-specific reasoning body (`@ai-sdk/openai-compatible` → `{ reasoningEffort = <value> }`; `@ai-sdk/openai` → `{ reasoningEffort = <value>, reasoningSummary = "auto", include = ["reasoning.encrypted_content"] }`). `budget_tokens` and `toggle` options map only for packages OpenCode supports and are a no-op for `@ai-sdk/openai-compatible`/`@ai-sdk/openai`. `modalities` (input/output) MUST also be emitted so OpenCode's v1→v2 migration preserves multimodal capability; `attachment`, `reasoning`, and `temperature` remain for v1 clients. When no models.dev metadata exists for an id, no `variants` key is emitted. |
| FR-2.10 | When `context_limit_pct`/`context_limit_ceiling` reduce `limit.context`, a known `limit.output` MUST be clamped so no entry advertises `limit.output > limit.context`. |

### FR-3: Pricing Single-Writer Ownership

| ID | Requirement |
|----|-------------|
| FR-3.1 | `provider-sync` (via `provider_sync_pricing.lua`) MUST be the sole writer of `pricing:*` keys in `gateway-cache`. |
| FR-3.2 | Pricing keys MUST be `pricing:<provider_id>:<canonical_model_id>` where canonicalization is `model_registry.canonical()`. |
| FR-3.3 | Provider pricing MUST be resolved independently; identical model ids under different providers MUST NOT collide. models.dev MUST be consulted only within the provider's declared `pricing.source.provider` namespace - never a cross-provider scan, never alphabetical first-wins. |
| FR-3.4 | Billed pricing precedence is exactly: the provider's `pricing.overrides` for the canonical model id, then models.dev in the declared namespace, then unknown. Endpoint-discovered or metadata-joined cost MUST NOT be used. |
| FR-3.5 | Each pricing record MUST include provider identity, provenance, input/output/cache/reasoning rates, and `fetched_at`. |
| FR-3.6 | Sync MUST publish an immutable `pricing:snapshot:<generation>` and update `pricing:snapshot:active` only after the snapshot is written. |

### FR-4: HTTP Endpoints

| ID | Requirement |
|----|-------------|
| FR-4.1 | `GET /gateway/providers` MUST return a sorted JSON list of `{ id, name, auth_type }`. |
| FR-4.2 | `GET /gateway/providers/{id}` MUST return the full enriched provider, or 404 `{ "error": "provider not found" }`. |
| FR-4.3 | `GET /gateway/providers/{id}/opencode` MUST return an OpenCode provider block whose `options.baseURL` is built at request time from scheme/host/port plus the provider `route`. |
| FR-4.4 | The `/opencode` response MUST include `auth_type` and, whenever `auth.methods` is non-empty, normalized `auth_methods` with each method's `id`, canonical `flow`, `label` (the `id` when none is declared), optional `engine` only for `client_oauth`, plus `route` only when the method declares one. A route-less method (e.g. `client_oauth`) MUST be emitted without a `route` key and without `auth_route`. For `auth.type == "oauth"` providers `auth_route` is emitted only when the selected method declares a route. |
| FR-4.5 | An OpenCode auth engine MUST be loadable through OpenCode's standard `plugin` config array: `res/opencode-plugin/workspace-gateway-auth.ts` for gateway-executed method flows, `res/opencode-plugin/workspace-gateway-anthropic-plan.ts` for route-less `client_oauth`, and `res/opencode-plugin/workspace-gateway-<engine>.ts` when the method declares an `engine`. |
| FR-4.6 | `POST /gateway/providers/sync` MUST trigger a sync and return 200 with `{ ok, providers_loaded, models_enriched }`, 202 when a sync is already running, or 503 on failure. |
| FR-4.7 | All JSON responses MUST set `Content-Type: application/json`; unmatched URIs MUST return 404. |
| FR-4.8 | When the catalog is unavailable (cache empty and sync failed), endpoints MUST return 503 `{ "error": "provider catalog unavailable" }`. |

### FR-5: Client Login Flow

| ID | Requirement |
|----|-------------|
| FR-5.1 | The earlier client script MUST depend only on `bash`, `curl`, and `jq` (no Lua, Python, or Podman) and MUST NOT host an OAuth callback server. |
| FR-5.2 | The script MUST fetch `GET /gateway/providers/{id}/opencode` and branch on `auth_type`. |
| FR-5.3 | For headless OAuth, the script MUST select the `device_authorization` method explicitly from `auth_methods` and run device authorization via that method's route (`POST <route>/device`, poll `POST <route>/device/poll`). Browser authorization-code/PKCE MUST be represented by a distinct flow method, not inferred from `auth_type: oauth`; a provider offering only browser flows MUST fail with a pointer to the OpenCode auth plugin. |
| FR-5.4 | For `api_key`/`virtual_key`, the script MUST prompt for the key unless `--no-prompt` is set (then fail). |
| FR-5.5 | The script MUST insert or replace only the matching `provider.<id>` entry, preserving all other providers and top-level keys; JSONC input is rewritten as plain JSON. |
| FR-5.6 | The script MUST merge `{ "<id>": { "type": "api", "key": "<token>" } }` into the auth file and set its permissions to `600`. |
| FR-5.7 | For every provider with a non-empty `auth_methods` list, the script MUST register the appropriate auth engine in the OpenCode config `plugin` array, dispatching on the first method's `flow`: `res/opencode-plugin/workspace-gateway-auth.ts` for gateway-executed flows, `res/opencode-plugin/workspace-gateway-anthropic-plan.ts` for route-less `client_oauth` without an `engine`, and `res/opencode-plugin/workspace-gateway-<engine>.ts` for `client_oauth` with an `engine`. Because OpenCode collapses config entries that share one target file (last entry wins), each provider MUST get its own generated wrapper `~/.config/opencode/plugin/wg-auth-<provider-id>.ts` (imports the engine, bakes `{provider, gateway}` options) referenced as a plain string entry. Registration MUST be idempotent (rewrite wrapper, replace entry in place, no duplicates), MUST preserve unrelated plugin entries, and MUST remove the wrapper and entry (including earlier `file://` tuple entries) when a provider loses its methods. Providers without methods MUST NOT get an entry. |
| FR-5.8 | The script MUST write exactly one OpenCode config file: `<config dir>/opencode.jsonc`, where `<config dir>` is `$OPENCODE_CONFIG_DIR` when set, else `${XDG_CONFIG_HOME:-$HOME/.config}/opencode`. It MUST NOT write a secondary `opencode.json`. Because OpenCode deep-merges every `config.json`, `opencode.json`, and `opencode.jsonc` in the config directory (`packages/opencode/src/config/config.ts` `loadGlobal`), a stale sibling unions its providers and models into the generated config. When an explicit `--config-file` is not given, the script MUST refuse to run (non-zero exit, no write) if a non-empty `config.json` or `opencode.json` sibling exists, and MUST print the exact remediation (`rm -f <sibling>`). |
| FR-5.9 | For a provider whose first method flow is `client_oauth`, the script MUST register the client-side wrapper engine (FR-5.7) and MUST NOT attempt any gateway auth request, MUST NOT prompt for a credential, and MUST NOT write an auth entry. |

### FR-6: Security Model

| ID | Requirement |
|----|-------------|
| FR-6.1 | `/gateway/providers*` endpoints MUST be read-only and return public metadata only (no credentials). |
| FR-6.2 | The route MUST apply `limit-count` rate limiting (60 req/min per `remote_addr`). |
| FR-6.3 | The service MUST remain auth-agnostic; operators MAY add `key-auth`/`forward-auth` to the route without plugin changes. |
| FR-6.4 | The plugin MUST NOT store client secrets. Token custody remains with `provider-oauth`/OpenBao. |

### FR-7: OpenCode 2 (OC2) Provider Setup

| ID | Requirement |
|----|-------------|
| FR-7.1 | `GET /gateway/providers/{id}/opencode` MUST include an `oc2` metadata object alongside all V1 fields: `config_version: 2`, `plugin_id: "workspace-gateway-oc2-auth"`, and `plugin_entry`. |
| FR-7.2 | `oc2.plugin_entry` MUST be `{ "package": "workspace-gateway-oc2-auth", "options": { "provider": "<provider-id>", "gateway": "<gateway-base>" } }`, with `gateway` derived at request time from the request scheme/host/port like `provider.options.baseURL`. |
| FR-7.3 | The `provider` block in `/opencode` SHALL be identical for V1 and OC2 clients and SHALL NOT contain local filesystem paths or secrets. |
| FR-7.4 | The `oc2` object SHALL be additive and SHALL NOT replace or rename V1 fields (`provider_id`, `provider`, `auth_type`, `auth_route`, `auth_methods`, `metadata`). |
| FR-7.5 | Provider sync SHALL normalize emitted `auth_methods`: reject methods missing `id` or carrying an unsupported `flow` or `engine` with a warning and omit only that method; emit `label`, using `id` when none is declared; omit empty `route`; emit `engine` only for `client_oauth`. |
| FR-7.6 | Provider sync SHALL normalize the `authorization_code` flow alias to `authorization_code_pkce` and SHALL emit only canonical flows. |
| FR-7.7 | Provider sync SHALL omit `route` and `auth_route` for route-less `client_oauth` methods and SHALL NOT fail sync when a provider has only route-less methods. |
| FR-7.8 | `GET /gateway/providers` SHALL remain backward compatible with `[{ id, name, auth_type }]`; OC2 provider discovery SHALL use this same endpoint. |
| FR-7.9 | `POST /gateway/providers/sync` SHALL remain the refresh endpoint for OC2 setup; HTTP 200 and 202 are accepted as successful sync states and 503 is a failure. |
| FR-7.10 | The OC2 plugin installer SHALL install the built `workspace-gateway-oc2-auth` release under `$OC2_HOME/state/plugins/gateway-auth/releases/<id>`, link `$OC2_HOME/state/plugins/gateway-auth/current`, and link `$OC2_HOME/config/opencode/plugins/gateway-auth` to the active release without writing V1 roots. Uninstall SHALL also remove the plugin's entries from `$OC2_HOME/config/opencode/opencode.jsonc`. |
| FR-7.11 | The OC2 auth plugin package SHALL use the published `@opencode/plugin` package pinned to the OC2 runtime version and SHALL NOT import workspace source packages or files under `projects/opencode`. |
| FR-7.12 | The OC2 auth plugin SHALL accept route-less `client_oauth` methods and SHALL require `route` only for gateway-executed flows (`device_authorization`, `authorization_code_pkce`). |
| FR-7.13 | The OC2 auth plugin SHALL select client engines from method metadata: `flow: client_oauth` without `engine` selects Anthropic; `engine: grok` selects Grok; unsupported engines, missing provider options, malformed provider metadata, or zero valid methods SHALL fail closed. |
| FR-7.14 | Gateway-executed OC2 flows SHALL call only `<method.route>/device`, `<method.route>/device/poll`, `<method.route>/browser`, and `<method.route>/browser/callback`; client engines SHALL NOT call gateway auth endpoints and SHALL NOT write gateway credentials. |
| FR-7.15 | The OC2 auth plugin SHALL return V2 credential-shaped values, and client OAuth credentials for client engines. For gateway-executed flows the gateway refreshes the upstream token and finds the session by the token it first issued, so the plugin SHALL keep that token and only extend its local expiry. For the Anthropic engine the plugin SHALL keep `cache_control` markers and SHALL restore the original tool names in replies. |
| FR-7.16 | `res/scripts/access/oc2-provider-config.mjs` SHALL fetch `GET /gateway/providers/<id>/opencode` and validate `provider_id`, `provider`, `oc2.config_version == 2`, `oc2.plugin_id == "workspace-gateway-oc2-auth"`, matching `oc2.plugin_entry.options.provider`, and an HTTP(S) gateway URL; malformed metadata SHALL fail without writing config. |
| FR-7.17 | The OC2 config generator SHALL write V2-native config only under `$OC2_HOME/config/opencode/opencode.jsonc` by default, reject targets outside `$OC2_HOME` or resolving under V1 roots, and accept `--config-file` only when it stays under `$OC2_HOME`. |
| FR-7.18 | The OC2 config generator SHALL write the metadata `provider` block under `provider.<id>` and one V2 `plugins` entry `{ package, options }` per provider that advertises at least one `auth_methods` entry, using the installed `$OC2_HOME/config/opencode/plugins/gateway-auth` path (or explicit `--plugin-package`) and options from `oc2.plugin_entry.options`; providers without auth methods SHALL have any prior plugin entry for that provider removed and SHALL NOT emit V1 tuple plugin entries. |
| FR-7.19 | The OC2 config generator SHALL replace the prior plugin entry for the same provider, preserve unrelated providers, plugins, and top-level fields, preserve gateway model metadata, strip JSONC comments only for parsing, write valid JSON, be idempotent, and keep a `.bak` backup before rewrite. |
| FR-7.20 | The OC2 config generator SHALL write files mode `0600` inside owner-only `0700` directories and SHALL refuse to run without writing if a non-empty `config.json` or `opencode.json` sibling exists unless `--config-file` was passed explicitly. |
| FR-7.21 | The OC2 config generator SHALL support `--provider-id`, `--all`, `--gateway`, `--oc2-home`, `--config-file`, `--plugin-package`, and `--sync`; `--all` SHALL use sorted IDs from `GET /gateway/providers`; `--sync` SHALL call `POST /gateway/providers/sync` before discovery or generation. |
| FR-7.22 | OC2 generator failures SHALL include provider ID, endpoint, HTTP status, or file path context and SHALL leave no partial config write. |
| FR-7.23 | `res/scripts/access/opencode2-provider-login.sh` SHALL orchestrate OC2 setup through the config generator and support `--provider-id`, `--all`, `--gateway`, `--oc2-home`, `--config-file`, `--auth-file`, `--require-auth`, `--no-prompt`, `--sync`, `--session`, `--no-browser`, and `--device-timeout`. |
| FR-7.24 | OC2 login default mode SHALL be config-only. With `--require-auth`, `api_key` and `virtual_key` providers SHALL prompt unless `--no-prompt` fails, and SHALL merge `{ "<id>": { "type": "api", "key": "<token>" } }` into `$OC2_HOME/data/opencode/auth.json` mode `0600`. |
| FR-7.25 | With `--require-auth`, OC2 login SHALL run gateway-executed `device_authorization` through the method route and write gateway credentials to `$OC2_HOME/data/opencode/auth.json`. Browser PKCE and `client_oauth` flows SHALL NOT host an OAuth callback server in shell; they SHALL rely on the installed V2 plugin and report the native `oc2 auth login` next step, and `client_oauth` SHALL NOT write an auth entry. |
| FR-7.26 | `none` and `passthrough` providers SHALL write provider config without requiring an OC2 credential. OC2 setup SHALL NOT modify V1 config, V1 auth, V1 plugin entries, or V1 databases. |
| FR-7.27 | Existing V1 `opencode-provider-login.sh`, V1 plugin files, and V1 generated config behavior SHALL remain compatible while OC2 metadata is added. |
| FR-7.28 | OC2 provider sync and config generation SHALL be covered by Lua tests for `/opencode` metadata, JS tests for generator validation/merge/sync/all, and shell tests for OC2 login orchestration. |
| FR-7.29 | OC2 live provider E2E tests SHALL live in a separate opt-in runner (`tests/e2e/test_oc2_live_providers.sh --live`) that is not wired into `tests/e2e/run.sh` or `tests/run_all.sh`; it SHALL use existing V1 credentials to verify Anthropic coding-plan OAuth refresh, OpenCode Go API-key passthrough, Alibaba Token Plan passthrough, and V1 config/non-Anthropic credential isolation. |

## 3. Non-Functional Requirements

| ID | Requirement |
|----|-------------|
| NFR-1.1 | First request after startup SHOULD be served from a warmed cache (init-time sync). |
| NFR-1.2 | Sync MUST be idempotent and safe to trigger concurrently (lock-protected). |

## 4. Constraints

| ID | Constraint | Source |
|----|------------|--------|
| C-1 | `lyaml` YAML parsing with APISIX deps path prepended to `package.path`/`cpath` | provider_sync_catalog.lua |
| C-2 | `conf/providers/` mounted at `/usr/local/apisix/conf/providers` | res/docker |
| C-3 | Pricing key shape includes provider and canonical model identity; enforced by provider pricing tests | tests/lua/test_provider_pricing.lua |

## 5. Assumptions

| ID | Assumption |
|----|------------|
| A-1 | models.dev schema is `{ <provider>: { models: { <id>: {...} } } }`. |
| A-2 | Gateway/llamafile `/models` endpoints are OpenAI-compatible (`data[].id`). |

## 6. Open Questions

None. (Resolved: endpoints public + `limit-count` 60 RPM; `lyaml` available in
the APISIX image; provider dir mounted into the container.)

## 7. Verification Matrix

| # | Test | Maps to |
|---|------|---------|
| V1 | [`tests/lua/test_provider_sync.lua`](../../tests/lua/test_provider_sync.lua) | FR-2.x, FR-4.x |
| V2 | [`tests/scripts/test_opencode_provider_login.sh`](../../tests/scripts/test_opencode_provider_login.sh) | FR-5.x |
| V3 | [`tests/integration/test_provider_sync_client.sh`](../../tests/integration/test_provider_sync_client.sh) | FR-4.x, FR-5.x |
| V4 | [`tests/config/test_apisix_yaml.sh`](../../tests/config/test_apisix_yaml.sh), [`test_config_yaml.sh`](../../tests/config/test_config_yaml.sh) | FR-6.2, plugin registration |
| V5 | [`tests/config/test_model_registry.sh`](../../tests/config/test_model_registry.sh) | FR-3.x |
| V6 | [`tests/lua/test_provider_sync.lua`](../../tests/lua/test_provider_sync.lua) OC2 metadata cases | FR-4.4, FR-7.1-FR-7.7 |
| V7 | [`res/scripts/access/oc2-provider-config.test.mjs`](../../res/scripts/access/oc2-provider-config.test.mjs) | FR-7.16-FR-7.22 |
| V8 | [`tests/scripts/test_opencode2_login.sh`](../../tests/scripts/test_opencode2_login.sh) | FR-7.23-FR-7.27 |

## 8. Implementation Status

| Item | Status | Evidence |
|------|--------|----------|
| FR-1.x provider YAMLs (14 files) | Implemented | conf/providers/*.yaml |
| FR-2.x sync & enrichment | Implemented | provider_sync_catalog.lua `M.sync` |
| FR-3.x pricing single writer | Implemented | provider_sync_pricing.lua |
| FR-4.x endpoints | Implemented | provider-sync.lua `plugin.access` |
| FR-5.x client script | Implemented | res/scripts/access/opencode-provider-login.sh (earlier device/API-key installer) |
| FR-2.7/2.8 models.dev metadata enrichment | Implemented | provider_sync_catalog.lua `build_models_from_endpoint` + `provider_sync_metadata.lua` |
| FR-2.9 reasoning variants + modalities | Implemented | `provider_sync_metadata.lua` `variants`/`modalities` |
| FR-2.10 output clamped to context | Implemented | `provider_sync_metadata.lua` `scale_limit` |
| FR-5.7 plugin registration (flow dispatch) | Implemented | opencode-client-lib.sh `register_auth_plugin` |
| FR-4.5 gateway-exec OAuth plugin | Implemented | res/opencode-plugin/workspace-gateway-auth.ts |
| FR-1.10/FR-4.4 route-less `client_oauth` methods | Implemented | provider-sync.lua `build_opencode_block`; conf/providers/workspace-gw-anthropic-coding-plan-passthrough.yaml |
| FR-4.5/FR-5.9 client-side plan engine | Implemented | res/opencode-plugin/workspace-gateway-anthropic-plan.ts |
| FR-1.10/FR-4.5/FR-5.7 method `engine` dispatch | Implemented | res/opencode-plugin/workspace-gateway-grok.ts; opencode-client-lib.sh |
| FR-6.x security model | Implemented | conf/apisix.yaml `gateway-provider-sync` route (limit-count 60/60s) |
| FR-7.1-FR-7.9 provider-sync OC2 metadata and normalization | Implemented | provider-sync.lua `build_opencode_block` + `normalize_auth_methods`; `tests/lua/test_provider_sync.lua` OC2 cases |
| FR-7.10 OC2 plugin installer | Implemented | res/scripts/access/install-oc2-gateway-auth |
| FR-7.11-FR-7.15 OC2 auth plugin | Implemented | res/opencode2-plugin; route-less `client_oauth` supported; `validateAuthMethods` tests |
| FR-7.16-FR-7.22 OC2 config generator | Implemented | res/scripts/access/oc2-provider-config.mjs; `oc2-provider-config.test.mjs` 9 tests |
| FR-7.23-FR-7.27 OC2 login wrapper | Implemented | res/scripts/access/opencode2-provider-login.sh; `tests/scripts/test_opencode2_login.sh` 40 assertions |
