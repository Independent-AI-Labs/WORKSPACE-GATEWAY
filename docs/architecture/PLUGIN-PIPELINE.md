# Plugin Pipeline

**Date:** 2026-07-17

Plugins run in **priority order** (highest first) per Nginx phase. See
[`CUSTOM-PLUGINS.md`](CUSTOM-PLUGINS.md) and
[`BUILTIN-PLUGINS.md`](BUILTIN-PLUGINS.md) for implementation detail.

## Phase diagram (federated route)

```mermaid
graph LR
    subgraph access [access phase]
        KA["provider-oauth 2560 (oauth routes)"]
        KR["key-resolver 2555 (federated)"]
        KM["key-meta 2530"]
        TD["thinking-display 2510 (anthropic routes)"]
        RD["redact 2500"]
        SC["semantic-cache 2450 (planned)"]
        SU0["sse-usage 2400"]
        LC["limit-count 2002"]
    end
    subgraph rewrite [rewrite phase]
        PRW["proxy-rewrite"]
    end
    subgraph header_body [header_filter / body_filter]
        RD2["redact re-hydrate"]
        SU["sse-usage usage extract"]
    end
    subgraph log [log phase]
        HL["http-logger 410"]
        SU2["sse-usage ClickHouse timer"]
        KM2["key-meta log"]
        PM["prometheus"]
    end
    KA --> KR --> KM --> TD --> RD --> SC --> SU0 --> LC --> PRW --> RD2 --> HL
```

## Priority table

| Plugin | Priority | Type | Phases |
|--------|----------|------|--------|
| `provider-sync` | 2570 | Custom | access (+ init warmup) |
| `provider-oauth` | 2560 | Custom | access |
| `key-resolver` | 2555 | Custom | access |
| `key-meta` | 2530 | Custom | access, log |
| `thinking-display` | 2510 | Custom | access |
| `redact` | 2500 | Custom | access, header_filter, body_filter, log |
| `semantic-cache` | 2450 | Custom (planned) | access, body_filter, log |
| `sse-usage` | 2400 | Custom | access, header_filter, body_filter, log |
| `limit-count` | 2002 | Built-in | access |
| `http-logger` | 410 | Built-in | log |
| `proxy-buffering` | 300 | Built-in | filter |
| `proxy-rewrite` | N/A | Built-in | rewrite |
| `prometheus` | N/A | Built-in | log |
| `request-id` | N/A | Built-in | rewrite/log |

## Per-route plugin matrix

Source: [`conf/apisix.yaml`](../../conf/apisix.yaml). Legend: y = enabled.

| Plugin | opencode | opencode-zen | opencode-federated | openai | kimi | kimi-v1 | kimi-federated | kimi-federated-v1 | kimi-key | kimi-key-v1 | zai-key | zai-key-v1 | anthropic | anthropic-coding-plan | grok | llamafile | alibaba | alibaba-cn | provider-sync |
|--------|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| `proxy-rewrite` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - |
| `key-resolver` | - | - | y | - | - | - | y | y | - | - | - | - | - | - | - | - | - | - | - |
| `provider-oauth` | - | - | - | y | y | y | - | - | - | - | - | - | - | - | - | - | - | - | - |
| `key-meta` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - | y | y | - |
| `thinking-display` | - | - | - | - | - | - | - | - | - | - | - | - | y | y | - | - | - | - | - |
| `provider-sync` | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | y |
| `redact` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - |
| `semantic-cache` | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - | - |
| `sse-usage` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - |
| `limit-count` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y |
| `request-id` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y |
| `http-logger` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - |
| `proxy-buffering` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | - |
| `prometheus` | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y | y |

`limit-count`: 100/60s keyed on `http_x_key_hash` for the keyed passthrough and
federated routes; the provider-oauth route `relay-openai` keys on
`http_x_gateway_key_id`; 600/60s on
`remote_addr` for llamafile; 60/60s on `remote_addr` for provider-sync.

`semantic-cache` is a planned v2 plugin (no route enables it yet). It sits at
2450, immediately after `redact`, so it embeds the already-tokenized prompt and
stores the tokenized response; `redact`'s `body_filter` rehydrates on cache
HITs. Because a HIT short-circuits in `access`, `sse-usage` (2400) and
`limit-count` (2002) do not run for HITs: there is no upstream token usage to
bill and no provider load to rate-limit. See
[SPEC-SEMANTIC-CACHE](../specifications/SPEC-SEMANTIC-CACHE.md).

## Route-specific behavior

- **opencode routes:** no `key-resolver` on `relay-opencode` (direct key
  passthrough); `vgw-*` resolved via OpenBao on the federated route.
  Both rewrite to `/zen/go/`. `relay-opencode-zen` is own-key passthrough
  rewriting to `/zen/` (OpenCode Zen/free upstream).
- **kimi routes:** `provider-oauth` on `relay-kimi` / `relay-kimi-v1`;
  `key-resolver` on federated routes; `kimi-key*` routes pass keys through
  with `key-meta` only. All rewrite to `/coding/v1/`.
- **grok route:** `relay-grok` is a bare subscription passthrough (no auth
  plugin), rewriting `/grok/*` to `/v1/*` on `api.x.ai`; the client-side Grok
  engine or grok-build owns the xAI OAuth token.
- **llamafile:** no auth plugins; per-IP rate limit; rewrite to `/`.
- **openai route:** `provider-oauth` (ChatGPT device flow) on `relay-openai`;
  proxy-rewrite sends every path to `/backend-api/codex/responses`.
- **anthropic routes:** `relay-anthropic` and `relay-anthropic-coding-plan`
  are bare passthroughs (no auth plugin) with the same plugin set, including
  `thinking-display` (`display: summarized`); client credentials (API key or
  subscription OAuth bearer) relay verbatim, rewriting to `/$1`.
  Each carries its own provider-sync entry (`workspace-gw-anthropic-api-key`
  for the API key, `workspace-gw-anthropic-coding-plan-passthrough` for the
  coding plan, `passthrough`) so the two traffic classes stay separately
  attributable. The subscription token is minted client-side by the
  maintained community plugin, re-keyed to the coding-plan provider by the
  repository's thin wrapper, never by the gateway.
- **zai routes:** own-key passthrough with `key-meta`; rewrite to
  `/api/coding/paas/v4/`.
- **alibaba routes:** own-key passthrough with `key-meta`; rewrite to `/$1`.
- **gateway-provider-sync:** served entirely by `provider-sync` in the
  access phase; no proxy-rewrite, logging, redaction, or usage tracking.
