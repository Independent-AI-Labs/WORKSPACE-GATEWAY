# Built-in Plugins

Configuration truth: [`conf/apisix.yaml`](../../conf/apisix.yaml) and
[`conf/config.yaml`](../../conf/config.yaml). User guide:
[`SPEC-GATEWAY-CORE.md`](../specifications/SPEC-GATEWAY-CORE.md).

## request-id

Sets `X-Request-Id` on all 19 routes (`include_in_response: true`).
Correlates `usage_log` and `request_log` rows. Populated by APISIX
default log fields consumed by Vector.

## limit-count

Per-route RPM (see [`PLUGIN-PIPELINE.md`](PLUGIN-PIPELINE.md) matrix).

- **keyed relay routes:** `key: http_x_key_hash` (from `key-meta`), 100/min
- **openai:** `key: http_x_gateway_key_id`, 100/min
- **llamafile:** `key: remote_addr`, 600/min
- **gateway-provider-sync:** `key: remote_addr`, 60/min

Returns 429 when exceeded. Limits are static: the per-key `rate_limit_rpm`
that `key-resolver` forwards as `X-Gateway-Rate-Limit-RPM` is not enforced.

## http-logger

POST to `http://vector:8080/ingest` on log phase.

| Setting | Value |
|---------|-------|
| `include_req_body` | true |
| `include_resp_body` | true |
| `max_req_body_bytes` | 104857600 |
| `max_resp_body_bytes` | 104857600 |
| `batch_max_size` | 1 |

Uses the APISIX default log format plus a global `log_format_extra`
(`plugin_metadata` in `conf/apisix.yaml`, seeded to etcd) that adds
`model` (`$sse_model`) and `stream` (`$sse_stream`) set by `sse-usage`.

## prometheus

Exports at `0.0.0.0:9100` path `/apisix/prometheus/metrics`. Prometheus
scrapes every 15s per [`conf/prometheus.yml`](../../conf/prometheus.yml).

[`conf/config.yaml`](../../conf/config.yaml) adds per-key `key_hash` labels
from `$http_x_key_hash` on http_status, http_latency, bandwidth, and LLM
metric families.

## proxy-buffering

`disable: true` on all routes for SSE streaming.

## proxy-rewrite

| Route | Regex | Replacement |
|-------|-------|-------------|
| opencode | `^/opencode/(.*)` | `/zen/go/$1` |
| opencode federated | `^/opencode_federated/(.*)` | `/zen/go/$1` |
| opencode zen | `^/opencode_zen/(.*)` | `/zen/$1` |
| openai | `^/openai/(.*)` | `/backend-api/codex/responses` |
| kimi, kimi-federated, kimi-key (+ `/v1` variants) | `^/<prefix>/(.*)` | `/coding/v1/$1` |
| zai-key (+ `/v1`) | `^/zai-key/(.*)` | `/api/coding/paas/v4/$1` |
| anthropic, anthropic-coding-plan | `^/<prefix>/(.*)` | `/$1` |
| grok | `^/grok/(.*)` | `/v1/$1` |
| token-plan, token-plan-cn | `^/<prefix>/(.*)` | `/$1` |
| llamafile | `^/llamafile/(.*)` | `/$1` |

## ai-rate-limiting

Listed in global `plugins` in `config.yaml` but **not** enabled on any route.