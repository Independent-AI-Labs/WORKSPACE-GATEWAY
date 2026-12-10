# REQ-PROVIDER-XAI: xAI Grok Subscription Passthrough

**Date:** 2026-10-21
**Status:** Implemented
**Type:** Requirements
**Specification:** [SPEC-PROVIDER-XAI](../specifications/SPEC-PROVIDER-XAI.md)

> Mandates the client-held-credential Grok subscription path, mirroring the
> Anthropic coding-plan passthrough: the gateway exposes `/grok/*` to
> `api.x.ai`, holds no xAI credentials, and performs no OAuth. The OAuth
> exchange and refresh run client-side (OpenCode xAI auth or grok-build).
> This supersedes the earlier gateway-brokered `xai-auth` / OpenBao design.

---

**Cross-references:**
- [SPEC-PROVIDER-XAI](../specifications/SPEC-PROVIDER-XAI.md): companion specification
- REQ-PROVIDER-ANTHROPIC: implemented analog (client-side `client_oauth` + passthrough route)
- REQ-PROVIDER-SYNC: provider metadata, `auth.methods`, and the client login script
- [`conf/apisix.yaml`](../../conf/apisix.yaml): `relay-grok`
- [`conf/providers/workspace-gw-grok.yaml`](../../conf/providers/workspace-gw-grok.yaml)

---

## 1. Purpose & Scope

### 1.1 Purpose

Expose xAI Grok subscription traffic through an OpenAI-compatible gateway
endpoint at `/grok`. The client authenticates directly with xAI; the gateway
is a transparent, attributed relay.

### 1.2 Scope

**This document OWNS:**
- The `relay-grok` passthrough route to `api.x.ai:443`
- The `workspace-gw-grok-passthrough` provider definition
- The client-side OpenCode Grok auth engine (`workspace-gateway-grok.ts`)
- Cost attribution of `relay-grok` to the gateway provider id

**This document DOES NOT:**
- Store or refresh xAI tokens in the gateway or OpenBao
- Provide `/grok/auth/*` endpoints or a gateway `xai-auth` plugin
- Cover the `cli-chat-proxy.grok.com` coding proxy or `X-XAI-Token-Auth`
- Cover enterprise xAI OIDC or non-loopback redirect registration

### 1.3 Terminology

| Term | Definition |
|------|------------|
| Grok subscription | SuperGrok / X Premium+ entitlement carried by the client's xAI OAuth access token |
| `client_oauth` | Route-less provider-sync auth method that runs entirely in the OpenCode client |
| Grok engine | `res/opencode-plugin/workspace-gateway-grok.ts`, the client-side xAI OAuth engine |

## 2. Functional Requirements

### FR-1: Gateway Route

| ID | Requirement |
|----|-------------|
| FR-1.1 | `relay-grok` MUST serve `/grok/*`, proxy to `api.x.ai:443` over HTTPS with `pass_host: node`, and rewrite `^/grok/(.*)` to `/v1/$1`. |
| FR-1.2 | `relay-grok` MUST NOT attach `provider-oauth` or `key-resolver`; client credentials and request bodies MUST reach xAI unchanged. |
| FR-1.3 | `relay-grok` MUST set `accept-encoding: identity` so SSE usage telemetry reads plaintext. |
| FR-1.4 | `relay-grok` MUST attach `key-meta`, per-key `limit-count` (100/60s), `prometheus`, `request-id`, `http-logger`, `proxy-buffering`, `redact`, and `sse-usage`. |

### FR-2: Provider Definition

| ID | Requirement |
|----|-------------|
| FR-2.1 | `conf/providers/workspace-gw-grok.yaml` MUST use id `workspace-gw-grok-passthrough`, name `Workspace GW (xAI Grok Passthrough)`, provider id `grok`, route `/grok`, npm `@ai-sdk/xai`. |
| FR-2.2 | The provider auth type MUST be `passthrough` and declare exactly one route-less method: id `grok-client-oauth`, flow `client_oauth`, engine `grok`. |
| FR-2.3 | Model metadata and pricing MUST come from the models.dev `xai` namespace. |

### FR-3: OpenCode Auth Integration

| ID | Requirement |
|----|-------------|
| FR-3.1 | `res/opencode-plugin/workspace-gateway-grok.ts` MUST perform xAI OAuth entirely in the client: browser PKCE on `127.0.0.1:56121/callback` and RFC 8628 device authorization. |
| FR-3.2 | The engine MUST register its hook and persist refreshed tokens under the gateway provider id, never the built-in `xai` id. |
| FR-3.3 | The engine MUST NOT call the gateway for auth and MUST NOT set `baseURL`; the provider block's `options.baseURL` selects the gateway. |
| FR-3.4 | `register_auth_plugin` MUST select the engine from the method's `engine` field, and MUST use the Anthropic engine when a `client_oauth` method has no `engine`. |

### FR-4: grok-build

| ID | Requirement |
|----|-------------|
| FR-4.1 | grok-build MUST authenticate itself; it may point its API base at `<gateway>/grok` and pass its own `Authorization` header through the route. |
| FR-4.2 | The gateway MUST NOT require or interpret any grok-build-specific header. |

## 3. Non-Functional Requirements

| ID | Requirement |
|----|-------------|
| NFR-1.1 | xAI access and refresh tokens MUST NEVER traverse the gateway's auth storage or logs. |
| NFR-1.2 | Usage/cost telemetry MUST remain OpenAI-compatible: `sse-usage` -> Vector -> ClickHouse, billed from models.dev `xai` pricing. |
| NFR-1.3 | `cost_calc.ROUTE_PROVIDERS` MUST map `relay-grok` to `workspace-gw-grok-passthrough`. |

## 4. Constraints

| ID | Constraint | Source |
|----|------------|--------|
| C-1 | No gateway OAuth, OpenBao token paths, or `xai-auth` plugin | Anthropic parity |
| C-2 | Client-owned subscription token; gateway is a byte-transparent relay | Anthropic parity |
| C-3 | Client-side auth is not imported from `projects/opencode` | repository dependency invariant |

## 5. Verification Matrix

| # | Test | Maps to |
|---|------|---------|
| V1 | Config: `relay-grok` shape, no auth plugin, `/v1` rewrite, identity encoding | FR-1 |
| V2 | Config: provider id/name/route/npm and single route-less `client_oauth` + engine | FR-2 |
| V3 | Config: `relay-grok` in `cost_calc.ROUTE_PROVIDERS` | NFR-1.3 |
| V4 | Plugin: hook re-key, authorize URL, device flow, refresh persistence under gateway id | FR-3 |
| V5 | Script: `engine: grok` selects the Grok engine wrapper | FR-3.4 |

## 6. Implementation Status

| Item | Status | Evidence |
|------|--------|----------|
| `relay-grok` route | Implemented | `conf/apisix.yaml`, `conf/apisix.yaml.j2` |
| Provider definition | Implemented | `conf/providers/workspace-gw-grok.yaml` |
| OpenCode Grok engine | Implemented | `res/opencode-plugin/workspace-gateway-grok.ts` |
| FR-4 grok-build passthrough | Implemented | `relay-grok` accepts the client's own bearer; no grok-build-specific gateway header |
| Engine dispatch | Implemented | `res/scripts/access/opencode-client-lib.sh` |
| Cost attribution | Implemented | `plugins/custom/cost_calc.lua` |
| Config + plugin tests | Implemented | `tests/config/test_provider_oauth_routes.sh`, `res/opencode-plugin/workspace-gateway-grok.test.ts` |
