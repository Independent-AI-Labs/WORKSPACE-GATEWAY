# SPEC-PROVIDER-XAI: xAI Grok Subscription Passthrough

**Date:** 2026-10-21
**Status:** Implemented
**Type:** Specification
**Requirements:** [REQ-PROVIDER-XAI](../requirements/REQ-PROVIDER-XAI.md)

> Client-held-credential implementation of the Grok subscription path. The
> gateway relays `/grok/*` to `api.x.ai/v1/*`; the OpenCode client (or
> grok-build) owns the xAI OAuth token, refresh, and entitlement. This
> supersedes the earlier gateway-brokered `xai-auth` / OpenBao design.

---

**Cross-references:**
- [REQ-PROVIDER-XAI](../requirements/REQ-PROVIDER-XAI.md): requirements contract
- [SPEC-PROVIDER-ANTHROPIC](SPEC-PROVIDER-ANTHROPIC.md): implemented client-side plan analog
- [`conf/apisix.yaml`](../../conf/apisix.yaml): `relay-grok`
- [`conf/providers/workspace-gw-grok.yaml`](../../conf/providers/workspace-gw-grok.yaml)
- [`res/opencode-plugin/workspace-gateway-grok.ts`](../../res/opencode-plugin/workspace-gateway-grok.ts)
- OpenCode built-in reference: `../opencode/packages/opencode/src/plugin/xai.ts`

---

## 1. Overview

```
OpenCode / grok-build          WORKSPACE-GATEWAY              xAI
      |                              |                         |
      |-- local OAuth (auth.x.ai) ------------------------------>|
      |                              |                         |
      |-- Bearer <xAI token> ------->| relay-grok              |
      |   /grok/chat/completions     | rewrite -> /v1/* ------>| api.x.ai:443
      |                              | key-meta, sse-usage     |
```

No gateway credential storage. No `/grok/auth/*`. No token refresh in APISIX.

## 2. Route

`relay-grok` mirrors `relay-anthropic-coding-plan`:

```yaml
- id: relay-grok
  uri: /grok/*
  upstream:
    type: roundrobin
    scheme: https
    pass_host: node
    nodes:
      "api.x.ai:443": 1
  plugins:
    proxy-rewrite:
      regex_uri: ["^/grok/(.*)", "/v1/$1"]
      headers:
        set:
          accept-encoding: "identity"
    key-meta: {}
    limit-count: { count: 100, time_window: 60, key: http_x_key_hash }
    prometheus: {}
    request-id: {}
    http-logger: {}
    proxy-buffering: { disable: true }
    redact: {}
    sse-usage: {}
```

There is no `provider-oauth` and no `key-resolver`. The client's bearer and
body pass through unchanged. Cost attribution is
`relay-grok` -> `workspace-gw-grok-passthrough`.

## 3. Provider Definition

```yaml
id: workspace-gw-grok-passthrough
name: "Workspace GW (xAI Grok Passthrough)"
provider: { id: grok, label: xAI Grok }
route: "/grok"
npm: "@ai-sdk/xai"
auth:
  type: passthrough
  methods:
    - id: grok-client-oauth
      flow: client_oauth
      label: xAI Grok OAuth (SuperGrok Subscription)
      engine: grok
model_source: { type: models_dev_provider, provider: xai }
pricing: { source: { type: models_dev, provider: xai } }
```

The method is route-less: provider-sync emits it in `auth_methods` with an
`engine` selector and no `auth_route`. The login script registers a
per-provider wrapper that imports the Grok engine.

## 4. Client-Side Auth Engine

`res/opencode-plugin/workspace-gateway-grok.ts` ports the OpenCode built-in
xAI behavior without importing `projects/opencode`:

| Concern | Behavior |
|---------|----------|
| Client id | `b1a00492-073a-47ea-816f-4c329264a828` (Grok CLI public client) |
| Scopes | `openid profile email offline_access grok-cli:access api:access` |
| Browser flow | PKCE S256, loopback `http://127.0.0.1:56121/callback`, `plan=generic`, `referrer=opencode` |
| Device flow | RFC 8628 device code + poll with `authorization_pending` / `slow_down` backoff |
| Refresh | Proactive at 120s skew; single-flight; rotate refresh token when returned |
| Persistence | `input.client.auth.set({ path: { id: <gateway provider id> } })` |
| Upstream routing | No `baseURL` override; provider block `options.baseURL` points at `<gateway>/grok` |
| Gateway calls | None |

Refreshed tokens are written under the gateway provider id. The built-in
`xai` id is never touched.

## 5. Engine Selection

`register_auth_plugin` reads the first method's `engine` value for
`client_oauth`:

```text
engine: grok  -> res/opencode-plugin/workspace-gateway-grok.ts
(no engine)   -> res/opencode-plugin/workspace-gateway-anthropic-plan.ts
```

Other flows keep using `workspace-gateway-auth.ts`.

## 6. grok-build

grok-build authenticates itself and can target `<gateway>/grok` as its API
base. The gateway adds no auth header, strips no auth header, and requires no
`X-XAI-Token-Auth` handling. The `cli-chat-proxy.grok.com` coding proxy is
out of scope.

## 7. Edge Cases & Decisions

- **No gateway OAuth:** subscription entitlement failures surface from xAI to
  the client; the gateway does not interpret 403s.
- **Token rotation:** handled in the client; the gateway sees only the current
  bearer.
- **Port 56121 busy:** browser login fails like OpenCode's builder (grok-build
  may already own the port); the device flow remains available.
- **API keys:** a console `xai-...` key also passes through unchanged, though
  the provider advertises only the subscription OAuth method.
- **Out of scope:** gateway-held refresh tokens, OpenBao `xai-*` paths,
  `/grok/auth/*`, `cli-chat-proxy.grok.com`, enterprise OIDC.

## 8. File Map

| File | Purpose |
|------|---------|
| `conf/apisix.yaml`, `conf/apisix.yaml.j2` | `relay-grok` route |
| `conf/providers/workspace-gw-grok.yaml` | provider-sync entry |
| `plugins/custom/cost_calc.lua` | route -> provider attribution |
| `res/opencode-plugin/workspace-gateway-grok.ts` | client-side xAI OAuth engine |
| `res/opencode-plugin/workspace-gateway-grok.test.ts` | engine unit tests |
| `res/scripts/access/opencode-client-lib.sh` | `engine` dispatch |
| `tests/config/test_provider_oauth_routes.sh` | route/provider assertions |
| `tests/scripts/test_opencode_provider_login.sh` | wrapper registration assertions |

## 9. Implementation Status

| Component | Status | Evidence |
|-----------|--------|----------|
| Route | Implemented | `relay-grok` in both route files |
| Provider YAML | Implemented | `workspace-gw-grok.yaml` |
| OpenCode engine | Implemented | `workspace-gateway-grok.ts` |
| Engine dispatch | Implemented | `opencode-client-lib.sh` |
| Cost mapping | Implemented | `cost_calc.ROUTE_PROVIDERS` |
| Tests | Implemented | config + Bun plugin + login script |
