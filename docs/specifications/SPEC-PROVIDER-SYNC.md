# SPEC-PROVIDER-SYNC: Provider Sync & Client Config Service Implementation

**Date:** 2026-07-17
**Status:** Active
**Type:** Specification
**Requirements:** [REQ-PROVIDER-SYNC](../requirements/REQ-PROVIDER-SYNC.md)

> Implements the gateway-managed provider catalog and OpenCode client config
> service. The `provider-sync` plugin (priority 2570) delegates catalog logic
> to `provider_sync_catalog.lua` and pricing writes to
> `provider_sync_pricing.lua` (split out for file-size limits). Key invariants:
> `provider-sync` is the sole writer of provider-scoped `pricing:*` keys and
> immutable pricing snapshots; `cost_calc` is a read-only consumer;
> endpoints are read-only and auth-agnostic behind `limit-count`.

---

**Cross-references:**
- [REQ-PROVIDER-SYNC](../requirements/REQ-PROVIDER-SYNC.md): requirements
- [`plugins/custom/provider-sync.lua`](../../plugins/custom/provider-sync.lua): manifest, schema, `init`/`access`, OpenCode block builder
- [`plugins/custom/provider_sync_catalog.lua`](../../plugins/custom/provider_sync_catalog.lua): YAML load, models.dev fetch, enrichment, `sync`/`get_enriched`
- [`plugins/custom/provider_sync_metadata.lua`](../../plugins/custom/provider_sync_metadata.lua): models.dev metadata join, OpenCode reasoning variants, limit scaling
- [`plugins/custom/provider_sync_pricing.lua`](../../plugins/custom/provider_sync_pricing.lua): provider-aware price resolution and `populate_pricing_cache`
- [`conf/providers/`](../../conf/providers): 14 provider YAMLs
- [`conf/apisix.yaml`](../../conf/apisix.yaml): `gateway-provider-sync` route (`/gateway/providers*`)
- [`res/scripts/access/opencode-provider-login.sh`](../../res/scripts/access/opencode-provider-login.sh): V1 client login script
- [`res/opencode2-plugin/`](../../res/opencode2-plugin): OC2 gateway auth plugin package
- [`res/scripts/access/oc2-provider-config.mjs`](../../res/scripts/access/oc2-provider-config.mjs): OC2 provider config generator
- [`res/scripts/access/opencode2-provider-login.sh`](../../res/scripts/access/opencode2-provider-login.sh): OC2 login/setup wrapper
- [`res/scripts/access/install-oc2-gateway-auth`](../../res/scripts/access/install-oc2-gateway-auth): OC2 plugin installer

---

## 1. Overview

```
                 APISIX
  +---------------------------------------------------+
  | provider-sync (2570)                              |
  |   init: ngx.timer.at(0) -> sync() warmup          |
  |   access: route /gateway/providers*               |
  |        |                                          |
  |  provider_sync_catalog -- gateway-cache dict:     |
  |    providers:raw / providers:enriched /           |
  |    providers:ts / providers:lock                  |
  |        |                                          |
  |  provider_sync_pricing -- pricing:<provider_id>:<canonical_id> |
  +---------------------------------------------------+
       ^ reads conf/providers/*.yaml (lyaml)
       ^ fetches models.dev/api.json (Kimi CLI UA)
       ^ queries gateway/llamafile /models endpoints
       |
  GET /gateway/providers/{id}/opencode
       |                        |
  V1 opencode-provider-login.sh   OC2 oc2-provider-config.mjs
  (bash + curl + jq)              (Node; writes V2 config)
                                  ^
                                  |
                           opencode2-provider-login.sh
                           (config + OC2 auth setup)
```

## 2. Architectural Principles

### 2.1 Catalog owns its config

Schema defaults (`providers_dir`, `models_dev_url`, TTLs) are defined once as
constants in `provider_sync_catalog.lua`; the plugin schema references them, so
callers never hardcode paths.

### 2.2 Single pricing writer

`provider_sync_pricing.lua` is the only module that writes `pricing:*` keys;
`cost_calc.lua` exposes only `get_pricing`/`compute_cost`/`resolve_cost`
(read-only). Enforced by `tests/config/test_model_registry.sh`.

### 2.3 Provider-scoped canonical pricing keys

Keys are `pricing:<provider_id>:<canonical_id>` via `model_registry.canonical()`, so every alias of a model resolves to the same provider price while different providers cannot collide. Each provider/model record is resolved independently.

### 2.4 Independent enrichment sources

A failed models.dev fetch logs a warning and sync continues with an empty
models.dev catalog so `gateway`/`llamafile` providers still populate from
their own endpoints. Endpoint failures are explicit: empty model list plus
an error log (FR-2.3).

## 3. Provider Definition Schema (`conf/providers/*.yaml`)

One provider document per file; `id` is authoritative.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `id` | string | yes | Provider id (e.g. `workspace-gw-kimi-device-oauth`) |
| `name` | string | yes | Display name |
| `route` | string | yes | Gateway route prefix (e.g. `/kimi`) |
| `npm` | string | yes | OpenCode SDK package |
| `auth.type` | enum | yes | `oauth` / `api_key` / `virtual_key` / `none` / `passthrough` |
| `auth.plugin` | string | for oauth | Auth engine name: `provider-oauth` |
| `auth.methods` | list | no | Method metadata `{ id, flow, label, route?, engine? }`; canonical `flow` is `device_authorization` / `authorization_code_pkce` / `client_oauth` (the input alias `authorization_code` normalizes to `authorization_code_pkce`). `route` is required for gateway-executed flows and omitted for route-less client-side methods. `engine` is valid only for `client_oauth` (`grok` -> OC2/Grok engine; omission -> Anthropic engine). Valid for any `auth.type` (a `passthrough` provider may carry client-side methods). |
| `auth.api_key` | string | for virtual_key | e.g. `vgw-kimi-key` |
| `options.headers` | object | no | Static headers copied to the client block |
| `model_source.type` | enum | yes | `models_dev_provider` / `gateway` / `llamafile` |
| `model_source.provider` | string | for models_dev_provider | models.dev namespace |
| `model_source.normalize` | object | no | `strip_prefix`, `lowercase` |
| `model_source.endpoint` | string | for gateway/llamafile | `/models` endpoint; relative resolves to `http://localhost:9080` |
| `model_source.api_key` | string | no | Bearer for endpoint fetch |
| `model_source.model_metadata` | list | no | Static metadata overlay for endpoint-reported ids (never introduces ids, never declares cost); wins over models.dev metadata |
| `model_source.filter` | object | no | `include` / `exclude` lists of Lua patterns matched against model ids; `exclude` drops matches, `include` (when non-empty) keeps only matches. Used to hide e.g. `*-free` models on Go-tier providers |
| `model_aliases` | map | no | alias id -> real model id (deep-copied entry) |
| `pricing.source` | string | yes | `models_dev/<namespace>` or `unknown`. The namespace selects the models.dev registry block to consult for this provider; models.dev is not itself a provider |
| `pricing.overrides` | map | no | **Only** manual price declaration channel: per-model `input`/`output`/`cache_read`/`cache_write`/`reasoning` rates. Wins over models.dev |
| `pricing.missing_policy` | enum | no | `unknown` (required for llamafile); no `zero` policy is implemented |
| `context_limit_pct` | int | no (100) | Context scaling percentage |
| `context_limit_ceiling` | int | no (0 = none) | Context cap |

Deployed files (14): `workspace-gw-kimi-device-oauth` (oauth, moonshotai),
`workspace-gw-kimi-virtual-key` (virtual_key, moonshotai),
`workspace-gw-kimi-api-key` (api_key, moonshotai),
`workspace-gw-opencode-go-virtual-key` (virtual_key, opencode-go),
`workspace-gw-openai-device-oauth` (oauth, openai),
`workspace-gw-opencode-go-api-key` (api_key, opencode-go),
`workspace-gw-opencode-zen-api-key` (api_key, endpoint
`/opencode_zen/v1/models`, opencode),
`workspace-gw-zai-api-key` (api_key, zai),
`workspace-gw-alibaba-token-plan-passthrough` and
`workspace-gw-alibaba-token-plan-cn-passthrough` (passthrough),
`workspace-gw-llamafile-no-auth` (none, `llamafile` source with
`model_metadata`, `pricing.source: unknown`),
`workspace-gw-anthropic-api-key` (api_key),
`workspace-gw-anthropic-coding-plan-passthrough` (passthrough, anthropic),
and `workspace-gw-grok-passthrough` (passthrough, xai; `engine: grok`).
All three Kimi providers alias `kimi-for-coding -> kimi-k2.7-code`.

## 4. Plugin Manifest & Schema

From `plugins/custom/provider-sync.lua:32-67`:

| Property | Value |
|----------|-------|
| name | `provider-sync` |
| version | 0.1 |
| priority | 2570 |

| Schema property | Default (catalog constant) |
|-----------------|----------------------------|
| `providers_dir` | `/usr/local/apisix/conf/providers` |
| `models_dev_url` | `https://models.dev/api.json` |
| `ttl_seconds` | 3600 |
| `stale_seconds` | 86400 |
| `sync_timeout` | 10000 (ms) |
| `warmup_on_init` | true |

## 5. Shared Cache Keys (`gateway-cache` dict)

| Key | TTL | Writer | Description |
|-----|-----|--------|-------------|
| `providers:raw` | `stale_seconds` | sync | Parsed YAML definitions |
| `providers:enriched` | `stale_seconds` | sync | Definitions + models |
| `providers:ts` | `stale_seconds` | sync | Last successful sync timestamp |
| `providers:lock` | 30s | sync | `add`-based fetch lock |
| `pricing:<provider_id>:<canonical_id>` | 86400 | provider_sync_pricing | Provider-scoped normalized price record |
| `pricing:snapshot:<generation>` | 86400 | provider_sync_pricing | Immutable normalized pricing snapshot |
| `pricing:snapshot:active` | 86400 | provider_sync_pricing | Active snapshot generation |

## 6. Sync Algorithm (`M.sync`)

1. `dict:add("providers:lock", "1", 30)`; if held, return
   `nil, "sync already in progress"`.
2. `load_providers`: list `*.yaml`/`*.yml` in `providers_dir`, parse with
   `lyaml` (deps path prepended to `package.path`/`cpath`), skip-and-warn on
   parse failure or missing `id`.
3. `fetch_models_dev`: GET `models_dev_url` with
   `User-Agent: Kimi CLI (Linux 6.17.0-35-generic x64)`; failure logs a warning
   and continues with an empty catalog.
4. Per provider: deep-copy the definition, then `enrich_provider_models`:
   - `models_dev_provider`: build entries from `models_dev[provider].models`.
   - `gateway`/`llamafile`: fetch endpoint (relative paths prefixed with
     `http://localhost:9080`, `User-Agent: WORKSPACE-GW/0.1`, optional Bearer);
     on failure or empty id list, log an error and sync the provider with
     zero models. Each endpoint-reported id is then enriched with **metadata
     only** from the models.dev catalog by exact normalized-id match within the
     declared `pricing.source.provider` namespace (`provider_sync_metadata`).
     There is no cross-provider index and no sorted-name first-wins lookup.
     The overlay carries `name`, `family`, `release_date`, `reasoning`,
     `attachment`/`modalities`, `temperature`, `interleaved`,
     `reasoning_options`, and `limit` - never `cost`. Precedence is endpoint
     value, then `model_source.model_metadata`, then models.dev.
     `model_metadata` and enrichment never introduce ids the endpoint did not
     report. Context runs through `scale_limit` with the provider's
     `context_limit_pct`/`context_limit_ceiling`, then `limit.output` is clamped
     to the scaled context (FR-2.10).
   - Unknown source type: warn, empty model list.
5. Apply `model_aliases`: copy the target entry under each alias id.
6. Normalize `auth.methods` for emission without mutating cached YAML fields:
   - canonicalize `authorization_code` to `authorization_code_pkce`;
   - drop methods missing `id` or with unsupported `flow`;
   - set `label` to `method.label` or `method.id`;
   - omit empty `route`; route-less methods are valid only for `client_oauth`;
   - keep `engine` only for `client_oauth`; accept `grok`, omit unknown engines
     with a warning and drop that method;
   - a gateway-executed method without `route` is invalid and dropped with a
     warning;
   - invalid methods are logged with provider and method context.
7. Resolve each provider/model billed price from `pricing.overrides` first, then
   models.dev within the declared namespace. Endpoint/discovered cost is never
   used. Preserve unknown rates rather than fabricating zero values and clear
   any stale cost left on the entry.
8. Store `providers:raw` / `providers:enriched` / `providers:ts`; delete lock.
9. `pricing.populate_pricing_cache(enriched)`: resolve provider-scoped
   `pricing:<provider_id>:<canonical_id>` records with provenance, then publish
   `pricing:snapshot:<generation>` and point `pricing:snapshot:active` at the
   generation.
10. Return `{ providers_loaded, models_enriched }`.

`get_enriched` returns the cached catalog; on a total miss (no `providers:ts`)
it triggers one sync; if `ts` exists but the enriched blob is gone it returns
`nil, "cache miss"`.

### 6.1 Model entry transformation

`provider_sync_metadata.build_entry` normalizes the id (`strip_prefix`,
`lowercase`) and emits:

```lua
{
  name = meta.name or normalized_id,
  family = meta.family,                      -- when known
  release_date = meta.release_date,          -- when known
  reasoning = meta.reasoning or false,
  attachment = meta.attachment or has_attachment(meta.modalities),
  temperature = meta.temperature,            -- when known
  tool_call = meta.tool_call ~= false,
  interleaved = meta.interleaved,            -- when known
  modalities = { input = {...}, output = {...} }, -- when known (survives v1→v2)
  variants = variants(meta.reasoning_options, npm), -- when derivable (FR-2.9)
  limit = { context = scale_limit(ctx, pct, ceiling),
            output = clamp_output(out, scaled_context) }, -- only if a limit is known
}
```

`build_entry` emits **no** `cost` key. Billed pricing is attached only by the
pricing resolver (`provider_sync_pricing.apply_cost_source`), from
`pricing.overrides` or models.dev; the metadata join never carries price.

`has_attachment` is true when `modalities.input` contains `image` or `video`.
`scale_limit` floors `context * pct / 100` and clamps to `ceiling` when > 0;
`clamp_output` caps `output` at the scaled context (FR-2.10).

`variants` mirrors OpenCode's `ProviderTransform.reasoningVariants` for the
effort case only: each `reasoning_options` value of type `effort` becomes a key
whose body is npm-specific (`@ai-sdk/openai-compatible` →
`{ reasoningEffort = <value> }`; `@ai-sdk/openai` adds
`reasoningSummary = "auto"` and `include = { "reasoning.encrypted_content" }`).
`budget_tokens` and `toggle` are no-ops for these packages, matching OpenCode.
`reasoning_options` absent or empty yields no `variants` key.

For `models_dev_provider` sources the same builder runs against the
`models_dev[provider].models` entry. For `gateway`/`llamafile` sources the
metadata is the models.dev overlay joined in section 6, step 4.

## 7. HTTP Endpoints (`plugin.access`)

| URI | Response |
|-----|----------|
| `POST /gateway/providers/sync` | 200 `{ ok, providers_loaded, models_enriched }`; 202 `{ ok, status: "sync already in progress" }`; 503 `{ error: "sync failed", details }` |
| `GET /gateway/providers` | 200 sorted `[{ id, name, auth_type }]` |
| `GET /gateway/providers/{id}` | 200 enriched provider; 404 `{ error: "provider not found" }` |
| `GET /gateway/providers/{id}/opencode` | 200 OpenCode block; 404 as above |
| other | 404 `{ error: "not found" }` |

Catalog unavailable (no cache and sync failed): 503
`{ error: "provider catalog unavailable", details }` before any GET is served.

### 7.1 OpenCode block

```json
{
  "provider_id": "workspace-gw-kimi-device-oauth",
  "provider": {
    "name": "...", "npm": "@ai-sdk/openai-compatible",
    "options": { "baseURL": "<scheme>://<host>[:port]<route>",
                 "headers": { "...": "..." } },
    "models": { ... }
  },
  "auth_type": "oauth",
  "auth_route": "/kimi/auth",
  "auth_methods": [{ "id": "<method-id>", "flow": "device_authorization", "label": "<label>", "route": "/kimi/auth" }],
  "metadata": {},
  "oc2": {
    "config_version": 2,
    "plugin_id": "workspace-gateway-oc2-auth",
    "plugin_entry": {
      "package": "workspace-gateway-oc2-auth",
      "options": { "provider": "workspace-gw-kimi-device-oauth",
                   "gateway": "<scheme>://<host>[:port]" }
    }
  }
}
```

`oc2` is additive. Its `gateway` value is the request-time gateway base without
the provider route. `provider_id`, `provider`, `auth_type`, `auth_route`,
`auth_methods`, and `metadata` remain unchanged for V1 clients. Local plugin
installation paths are never emitted by provider-sync; the OC2 generator maps
the package ID to the installed local plugin path.

`baseURL` derives from the incoming request's scheme/host/port (port omitted
for 80/443). Model entries are the §6.1 shape; gateway-internal fields
(`pricing`) MUST be stripped from the block. `auth_route` is `<route>/auth` for
`auth.type == "oauth"` when the selected method declares a route; route-less
`client_oauth` methods omit both `auth_methods[].route` and `auth_route`.
The current client contract exposes the headless device method; `auth_type:
oauth` must not be interpreted as proof that browser PKCE is supported.
Each OAuth method declares an explicit `id`, `flow`, and route; clients select a
method rather than inferring a device flow from `auth_type`. The OpenAI provider
declares both `chatgpt-headless` (`device_authorization`) and `chatgpt-browser`
(`authorization_code_pkce`); the Kimi provider declares only its verified
device-authorization method.

`auth_methods` is emitted for any provider that declares `auth.methods`,
independent of `auth.type`. A route-less method (no `route` in the YAML) is
emitted without a `route` key and without `auth_route`, e.g. the coding-plan
passthrough provider:

```json
{
  "auth_type": "passthrough",
  "auth_methods": [{ "id": "anthropic-plan-client-oauth", "flow": "client_oauth", "label": "Claude Pro/Max" }]
}
```

A route-less method provisions no gateway route or credential; it is metadata
telling the client to run the flow itself. `client_oauth` is the flow used by
the repository's thin Anthropic and Grok wrappers. An optional `engine` field
selects the wrapper basename; when omitted, `client_oauth` uses the Anthropic
engine.

## 8. Route Configuration

`conf/apisix.yaml` route `gateway-provider-sync`: uri `/gateway/providers*`,
plugins `provider-sync`, `limit-count` (60 per 60s per `remote_addr`,
`rejected_code: 429`), `prometheus`, `request-id`. Upstream is a loopback
node; the plugin generates the response in `access`.

## 9. Client Scripts and OC2 Setup

### 9.1 V1 Login Script (`opencode-provider-login.sh`)

Options: `--provider-id` (required), `--gateway` (default
`http://localhost:9080`), `--session`, `--config-file`, `--auth-file`,
`--user-agent` (default Kimi CLI string), `--no-browser`, `--no-prompt`,
`--device-timeout` (default 900s).

Flow: validate `curl`/`jq` and gateway URL -> fetch the `/opencode` block ->
branch on `auth_type` and method flows (oauth: headless device flow via
`auth_route`; `client_oauth`: register the client-side engine and write no
auth entry; api_key/virtual_key: prompt unless `--no-prompt`) -> strip JSONC
comments -> `jq` merge `.provider[$id] = $block.provider` -> merge
`{ "<id>": { "type": "api", "key": "<token>" } }` into `auth.json` with
mode `600` (skipped for `client_oauth`) -> print summary.

The OAuth path is an OpenCode plugin loaded through the standard `plugin`
config array. `register_auth_plugin` dispatches on the first method's `flow`:
`res/opencode-plugin/workspace-gateway-auth.ts` registers method-specific
browser/device flows and returns gateway-issued credentials through OpenCode's
native auth store; for route-less `client_oauth` without an `engine`,
`res/opencode-plugin/workspace-gateway-anthropic-plan.ts` reuses the pinned
community Anthropic plugin client-side. A `client_oauth` method with
`engine: grok` selects `res/opencode-plugin/workspace-gateway-grok.ts`.
Neither client-side engine performs a gateway auth call or writes a gateway
credential.

The shell script does not host an OAuth callback server.

Plugin registration (`register_auth_plugin`): when the `/opencode` response
carries a non-empty `auth_methods` list, the script writes a per-provider
wrapper at `<config dir>/plugin/wg-auth-<provider-id>.ts`, importing the
gateway engine:

```ts
import plugin from "<REPO_ROOT>/res/opencode-plugin/<engine>.ts"
export default (input: any) => plugin(input, { provider: "<id>", gateway: "<url>" })
```

and adds the wrapper's absolute path as a plain string entry in the config
`plugin` array. Distinct wrapper files are required because OpenCode
collapses config entries whose spec resolves to the same target file (the
last entry's options win). Registration rewrites the wrapper and replaces
its entry in place; unrelated entries are preserved. Providers with no OAuth
methods get no wrapper or entry, stale wrappers are deleted, and earlier
`file://` tuple entries pointing at the engine with the provider's id are
removed on sight.

Safe-merge rules: only the matching provider key is touched; other providers
and top-level keys are preserved; JSONC input is rewritten as plain JSON.

Single-file rule (FR-5.8): the canonical target is
`<config dir>/opencode.jsonc`, where `<config dir>` is `$OPENCODE_CONFIG_DIR`
when set, else `${XDG_CONFIG_HOME:-$HOME/.config}/opencode`. OpenCode
deep-merges every `config.json`/`opencode.json`/`opencode.jsonc` in that
directory at startup (`packages/opencode/src/config/config.ts` `loadGlobal`),
so a stale sibling unions its providers/models into the generated config. The
script therefore never writes a secondary `opencode.json`, and refuses to run
(non-zero exit, no write) when a non-empty `config.json` or `opencode.json`
sibling exists unless `--config-file` was passed explicitly.

### 9.2 OC2 Config Generator (`oc2-provider-config.mjs`)

`res/scripts/access/oc2-provider-config.mjs` is a Node ESM generator using only
built-in modules. It reads gateway metadata and writes V2 config.

Options:

| Option | Behavior |
|--------|----------|
| `--provider-id ID` | Install one provider; required unless `--all` |
| `--all` | Discover sorted IDs from `GET /gateway/providers` and install all |
| `--gateway URL` | Gateway base URL; default `WORKSPACE_GATEWAY_URL` or `http://localhost:9080`; must be HTTP(S) |
| `--oc2-home PATH` | OC2 root; default `OC2_HOME` or `${HOME}/.opencode2` |
| `--config-file PATH` | Explicit V2 config path; must stay under OC2 root and outside V1 roots |
| `--plugin-package PATH` | Explicit local plugin directory; default installed `$OC2_HOME/config/opencode/plugins/gateway-auth` |
| `--sync` | `POST /gateway/providers/sync` before discovery/generation; 200 and 202 succeed, 503 fails |

Flow:

1. Resolve OC2 root and config target. Default target is
   `$OC2_HOME/config/opencode/opencode.jsonc`. Reject any target outside
   `$OC2_HOME` or resolving under V1 config/data/state/cache roots.
2. Validate gateway URL (HTTP or HTTPS, no credentials). Strip trailing slash.
3. If `--sync` was passed, call `POST <gateway>/gateway/providers/sync`; accept
   200 or 202; fail on 503 or transport error with HTTP status context.
4. Resolve provider IDs:
   - `--all`: `GET <gateway>/gateway/providers`, require a JSON array, sort IDs;
   - single: use `--provider-id`.
5. For each provider ID, fetch
   `GET <gateway>/gateway/providers/<id>/opencode` and validate:
   - `provider_id` equals requested ID;
   - `provider` is an object with `name`, `npm`, `options`, `models`;
   - `oc2.config_version` is `2`;
   - `oc2.plugin_id` is `workspace-gateway-oc2-auth`;
   - `oc2.plugin_entry.package` is `workspace-gateway-oc2-auth`;
   - `oc2.plugin_entry.options.provider` equals requested ID;
   - `oc2.plugin_entry.options.gateway` is a valid HTTP(S) URL;
   - `auth_methods`, when present, is an array; each entry has `id`, canonical
     `flow`, `route` for gateway-executed flows, no required route for
     `client_oauth`, and `engine` only for `client_oauth`.
6. Resolve plugin directory:
   - use `--plugin-package` when given;
   - else require installed `$OC2_HOME/config/opencode/plugins/gateway-auth`;
   - resolve to an absolute path with root `index.js` present;
   - never emit a `file://` tuple or V1 plugin entry.
7. Read existing config when present; parse with comment stripping for JSONC
   only, preserve unrelated fields.
8. Merge:
   - set `provider.<id> = detail.provider` (gateway block verbatim);
   - remove prior `plugins[]` object entries whose `options.provider` equals
     `<id>`;
   - when `auth_methods` is non-empty, append
     `{ "package": "<absolute-plugin-dir>", "options": detail.oc2.plugin_entry.options }`;
   - when `auth_methods` is empty, leave the provider without a plugin entry.
9. When `--config-file` was not explicit, refuse to write if a non-empty
   `config.json` or `opencode.json` sibling exists; print the exact remediation
   (`rm -f <sibling>`).
10. Ensure directory mode `0700`; copy existing target to `<target>.bak`; write
    temp file mode `0600`; rename atomically. Any validation or fetch failure
    leaves no partial config write.
11. Emit a JSON summary with provider ID(s), config path, plugin path, and
    normalized auth method IDs.

The generator does not perform OAuth or prompt for keys. It never writes
`auth.json` and never touches V1 files.

### 9.3 OC2 Login Wrapper (`opencode2-provider-login.sh`)

`res/scripts/access/opencode2-provider-login.sh` is strict-mode bash and
orchestrates config generation plus optional credential setup.

Options: `--provider-id`, `--all`, `--gateway`, `--oc2-home`, `--config-file`,
`--auth-file`, `--require-auth`, `--no-prompt`, `--sync`, `--session`,
`--no-browser`, `--device-timeout`.

Defaults:

- gateway: `WORKSPACE_GATEWAY_URL` or `http://localhost:9080`;
- OC2 root: `OC2_HOME` or `${HOME}/.opencode2`;
- config: `$OC2_HOME/config/opencode/opencode.jsonc`;
- auth: `$OC2_HOME/data/opencode/auth.json`;
- device timeout: 900 seconds.

Flow:

1. Validate tools (`node`, `curl`, `jq`), options, gateway URL, and paths.
2. Run the config generator with matching `--provider-id`/`--all`, `--gateway`,
   `--oc2-home`, `--config-file`, optional `--sync`, and plugin path.
3. Default mode is config-only; return after config generation.
4. With `--require-auth`, for each selected provider:
   - `api_key` / `virtual_key`: prompt unless `--no-prompt` (then fail); merge
     `{ "<id>": { "type": "api", "key": "<token>" } }` into OC2 `auth.json`
     mode `0600`.
   - `oauth` with a `device_authorization` method: call
     `POST <gateway><method.route>/device?session=<session>` and poll
     `POST <gateway><method.route>/device/poll` with `device_code`; handle 202
     `authorization_pending`, `slow_down` (+5s), terminal errors, and timeout;
     write the gateway V2 OAuth credential record under the provider ID
     (`type: "oauth"`, `methodID`, `access`, `refresh`, `expires`) to OC2
     `auth.json` mode `0600`.
   - `oauth` with only browser PKCE methods, or `client_oauth`: do not host a
     callback server in shell; keep the generated V2 plugin entry and print the
     native `oc2 auth login` next step. `client_oauth` writes no auth entry and
     never calls gateway auth endpoints.
   - `none` / `passthrough`: no credential required.
5. Auth merge preserves unrelated provider entries; writes use temp file,
   mode `0600`, and atomic rename.
6. Failures report provider, method, gateway route/HTTP status, or file path.
   OC2 setup never modifies V1 config, auth, plugins, or databases.

### 9.4 OC2 Auth Plugin (`res/opencode2-plugin`)

Package name and plugin ID: `workspace-gateway-oc2-auth`; dependency
`@opencode/plugin` pinned to `2.6.7`; no workspace source imports.

The installer stages built releases and links `$OC2_HOME/config/opencode/plugins/gateway-auth`
to the active release, whose root `index.js` is the plugin entry.

Plugin setup:

1. Require `options.provider`; resolve `options.gateway` or
   `WORKSPACE_GATEWAY_URL` or `http://localhost:9080`.
2. Fetch `GET <gateway>/gateway/providers/<provider>/opencode` and require at
   least one valid `auth_methods` entry.
3. Required route rule: `device_authorization` and `authorization_code_pkce`
   require `method.route`; `client_oauth` is valid without a route.
4. Engine selection: `client_oauth` with no `engine` selects Anthropic;
   `engine: grok` selects Grok; unknown engines fail setup. For client engines,
   also register method ID `oauth` as an alias so OAuth records imported
   from V1 `auth.json` (which V2 stores with `methodID: "oauth"`) resolve the
   same refresh handler.
5. Gateway flows:
   - device: `POST <route>/device`, poll `POST <route>/device/poll`;
   - browser: `POST <route>/browser`, loopback callback, validate state,
     `POST <route>/browser/callback`.
   These flows never call upstream OAuth endpoints directly.
6. Client engines perform OAuth client-side and rewrite provider requests:
   Anthropic adds `beta=true` to `/v1/messages`, OAuth headers/betas, identity
   headers, billing header, and tool prefixes, keeps `cache_control` markers,
   and restores the original tool names in replies (`http.response` hook); Grok injects bearer/user-agent.
   They never call gateway auth endpoints and never write gateway credentials.
7. Setup returns V2 credentials using `Credential.OAuth` shape
   (`type`, `methodID`, `access`, `refresh`, `expires`); gateway-executed
   methods keep the token the gateway first issued and only extend its local
   expiry, because the gateway refreshes the upstream token itself.

## 10. Integration with cost_calc and model-registry

- `cost_calc.get_pricing()` canonicalizes the requested model, combines it with
  the route-derived provider id, and reads `pricing:<provider_id>:<canonical_id>`;
  it never fetches models.dev directly.
- On a pricing miss with `providers:ts` unset, `cost_calc` triggers one
  `provider-sync.sync()`; with `ts` set it returns a plain miss.
- `conf/model-registry.yaml` is the single source of truth for canonical ids
  (codegenned into `model_registry.lua` by
  `res/scripts/telemetry/gen-model-registry.sh`; CI fails on drift).
- Historical alias rows are merged by `res/scripts/cost/dedupe-model-history.sh`;
  verbatim strings are preserved in `*_log.model_raw` (migration 000005).

## 11. Edge Cases & Decisions

- YAML files without `id` or with parse errors are skipped with warnings.
- `providers:lock` uses `add`, so concurrent syncs collapse to one.
- Endpoint fetch uses `ssl_verify = false` for in-cluster HTTP calls.
- `get_enriched` does not re-sync on a stale-but-present `providers:ts`;
  refresh is via `POST /sync`, warmup, or TTL-driven consumers.
- OC2 provider metadata is additive: absent fields must not disturb V1 clients.
- A provider with only invalid `auth.methods` emits no `auth_methods` and no
  `auth_route`; OC2 plugin setup fails closed because no valid methods remain.
- OC2 config generation validates the request-time `oc2.plugin_entry.options`
  but resolves the local plugin directory on the client.
- `--all` in OC2 config generation is all-or-nothing per invocation: any
  provider fetch or validation failure leaves the existing config unchanged.

## 12. File Map

| File | Purpose | Key Changes |
|------|---------|-------------|
| `plugins/custom/provider-sync.lua` | Plugin: schema, init warmup, HTTP routing | thin wrapper over catalog |
| `plugins/custom/provider_sync_catalog.lua` | YAML load, enrichment, sync, cache | owns defaults and cache keys |
| `plugins/custom/provider_sync_metadata.lua` | models.dev metadata join, entry builder, reasoning variants, limit scaling | pure Lua; no ngx |
| `plugins/custom/provider_sync_pricing.lua` | `pricing:*` writer + snapshot publisher | provider-aware resolution; sole writer |
| `conf/providers/*.yaml` | 14 provider definitions | incl. `model_aliases`, `model_metadata`, pricing policy |
| `res/opencode-plugin/workspace-gateway-auth.ts` | OpenCode gateway-auth plugin | metadata-driven device/browser methods |
| `res/opencode-plugin/workspace-gateway-anthropic-plan.ts` | Client-side Anthropic wrapper engine | re-keys community plugin hook; `client_oauth` flow |
| `res/opencode-plugin/workspace-gateway-grok.ts` | Client-side Grok OAuth engine | xAI PKCE/device flow; hook and refresh re-keyed to the gateway id |
| `res/scripts/access/opencode-client-lib.sh` | Login helpers | `register_auth_plugin` dispatches engine by method flow |
| `res/scripts/access/opencode-anthropic-max.sh` | Anthropic Pro/Max installer | community plugin spec + runtime env (no built-in provider override) |
| `conf/apisix.yaml` | `gateway-provider-sync` route | limit-count 60 RPM |
| `res/scripts/access/opencode-provider-login.sh` | V1 client login | bash+curl+jq only |
| `res/opencode2-plugin/` | OC2 auth plugin package | `workspace-gateway-oc2-auth`, V2 credentials |
| `res/scripts/access/oc2-provider-config.mjs` | OC2 config generator | V2 config + plugin entries |
| `res/scripts/access/opencode2-provider-login.sh` | OC2 setup wrapper | config + optional auth |
| `res/scripts/access/install-oc2-gateway-auth` | OC2 plugin installer | staged release + symlink |
| `tests/lua/test_provider_sync.lua` | Unit tests | simulated ngx + fixtures |
| `tests/scripts/test_opencode_provider_login.sh` | V1 script tests | simulated gateway |
| `tests/scripts/test_opencode_anthropic_max.sh` | Anthropic installer tests | idempotent plugin merge, no provider override |
| `res/scripts/access/oc2-provider-config.test.mjs` | OC2 generator tests | metadata validation, merge, sync, all |
| `tests/integration/test_provider_sync_client.sh` | Live end-to-end | real stack |

## 13. Implementation Status

| Component | Status | Evidence |
|-----------|--------|----------|
| Plugin + endpoints | Implemented | plugins/custom/provider-sync.lua |
| Catalog sync/enrichment | Implemented | provider_sync_catalog.lua |
| models.dev metadata + OpenCode variants | Implemented | provider_sync_metadata.lua |
| Pricing writer split | Implemented | provider_sync_pricing.lua |
| Provider YAMLs (14) | Implemented | conf/providers/ |
| Route + rate limit | Implemented | conf/apisix.yaml `gateway-provider-sync` |
| V1 client script | Implemented | res/scripts/access/opencode-provider-login.sh |
| Anthropic Pro/Max installer | Implemented | res/scripts/access/opencode-anthropic-max.sh |
| Tests (unit/script/integration) | Implemented | tests/lua, tests/scripts, tests/integration |
| OC2 metadata + auth method normalization | Implemented | provider-sync.lua `build_opencode_block` + `normalize_auth_methods`; test_provider_sync.lua 125 passed |
| OC2 config generator full contract | Implemented | res/scripts/access/oc2-provider-config.mjs; 9 node tests |
| OC2 login wrapper full contract | Implemented | res/scripts/access/opencode2-provider-login.sh; 40 shell assertions |
| OC2 plugin route-less client_oauth | Implemented | res/opencode2-plugin/src/index.ts `validateAuthMethods` + `oauth` alias for imported records; 20 plugin tests |
| OC2 plugin installer | Implemented | res/scripts/access/install-oc2-gateway-auth |
| OC2 live provider E2E | Implemented | tests/e2e/test_oc2_live_providers.sh `--live`; 5 checks passed twice; separate from main corpus |
