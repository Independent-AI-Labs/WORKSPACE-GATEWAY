#!/bin/bash
set -euo pipefail

_SELF="${BASH_SOURCE[0]}"
if [ -n "${SHG_SCRIPT_PATH:-}" ]; then
    _SELF="$SHG_SCRIPT_PATH"
fi
SCRIPT_DIR="$(cd "$(dirname "$_SELF")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$SCRIPT_DIR/yaml_helpers.sh" || exit 1

pass=0
fail=0

assert_eq() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "[PASS] $desc"
        pass=$((pass + 1))
    else
        echo "[FAIL] $desc -- expected: $expected, actual: $actual"
        fail=$((fail + 1))
    fi
}

summary() {
    echo ""
    echo "test_config_yaml.sh: $pass passed, $fail failed"
    if [ "$fail" -gt 0 ]; then
        exit 1
    fi
}

CONFIG_YAML="$REPO_ROOT/conf/config.yaml"

JSON_DATA=$(yaml_to_json "$CONFIG_YAML")
ret=$?
if [ "$ret" -ne 0 ]; then
    echo "[FAIL] Valid YAML"
    fail=$((fail + 1))
    summary
fi

assert_eq "Valid YAML" "ok" "ok"

REUSEPORT=$(echo "$JSON_DATA" | jq -r '.apisix.enable_reuseport')
assert_eq "apisix.enable_reuseport is false (controlled restart safety)" "false" "$REUSEPORT"

DEPLOY_ROLE=$(echo "$JSON_DATA" | jq -r '.deployment.role')
assert_eq "deployment.role is traditional" "traditional" "$DEPLOY_ROLE"

DEPLOY_PROVIDER=$(echo "$JSON_DATA" | jq -r '.deployment.role_traditional.config_provider')
assert_eq "deployment.role_traditional.config_provider is etcd" "etcd" "$DEPLOY_PROVIDER"

HAS_ADMIN_KEY=$(echo "$JSON_DATA" | jq -r '.deployment.admin.admin_key[0].key')
assert_eq "deployment.admin.admin_key[0].key uses env var syntax" '${{ADMIN_KEY}}' "$HAS_ADMIN_KEY"

HAS_ADMIN_UI=$(echo "$JSON_DATA" | jq '.deployment.admin.enable_admin_ui == true')
assert_eq "deployment.admin.enable_admin_ui is true" "true" "$HAS_ADMIN_UI"

HAS_ETCD=$(echo "$JSON_DATA" | jq '.deployment.etcd.host | index("http://etcd:2379") != null')
assert_eq "deployment.etcd.host contains http://etcd:2379" "true" "$HAS_ETCD"

PLUGINS_REDACT=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "redact")] | length')
assert_eq "redact in plugins list" "1" "$PLUGINS_REDACT"

PLUGINS_THINKING=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "thinking-display")] | length')
assert_eq "thinking-display in plugins list" "1" "$PLUGINS_THINKING"

PLUGINS_KEY_RESOLVER=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "key-resolver")] | length')
assert_eq "key-resolver in plugins list" "1" "$PLUGINS_KEY_RESOLVER"

PLUGINS_KEY_META=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "key-meta")] | length')
assert_eq "key-meta in plugins list" "1" "$PLUGINS_KEY_META"

PLUGINS_OAUTH_AUTH=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "provider-oauth")] | length')
assert_eq "provider-oauth in plugins list" "1" "$PLUGINS_OAUTH_AUTH"

PLUGINS_PROVIDER_SYNC=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "provider-sync")] | length')
assert_eq "provider-sync in plugins list" "1" "$PLUGINS_PROVIDER_SYNC"

PLUGINS_COST_CALC=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "cost_calc")] | length')
assert_eq "cost_calc intentionally NOT in plugins list (library, not plugin)" "0" "$PLUGINS_COST_CALC"

PLUGINS_SSE_USAGE=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "sse-usage")] | length')
assert_eq "sse-usage in plugins list" "1" "$PLUGINS_SSE_USAGE"

PLUGINS_GATEWAY_AUTH=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "gateway-auth")] | length')
assert_eq "gateway-auth removed from plugins list" "0" "$PLUGINS_GATEWAY_AUTH"

PLUGINS_KEYAUTH=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "key-auth")] | length')
assert_eq "key-auth removed from plugins list" "0" "$PLUGINS_KEYAUTH"

HAS_REDACT_DICT=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("redact_state")')
assert_eq "custom_lua_shared_dict has redact_state" "true" "$HAS_REDACT_DICT"

HAS_KEY_CACHE=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("key_cache")')
assert_eq "custom_lua_shared_dict has key_cache" "true" "$HAS_KEY_CACHE"

HAS_GATEWAY_CACHE=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("gateway-cache")')
assert_eq "custom_lua_shared_dict has gateway-cache" "true" "$HAS_GATEWAY_CACHE"

GATEWAY_CACHE_SIZE=$(echo "$JSON_DATA" | jq -r '.nginx_config.http.custom_lua_shared_dict["gateway-cache"]')
assert_eq "gateway-cache shared dict size is 2m" "2m" "$GATEWAY_CACHE_SIZE"

HAS_QUOTA_DICT=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("quota_counters")')
assert_eq "custom_lua_shared_dict has quota_counters" "true" "$HAS_QUOTA_DICT"

HAS_POOL_DICT=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("pool_state")')
assert_eq "custom_lua_shared_dict has pool_state" "true" "$HAS_POOL_DICT"

PLUGINS_RATE=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "limit-count")] | length')
assert_eq "limit-count in plugins list" "1" "$PLUGINS_RATE"

PLUGINS_PROM=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "prometheus")] | length')
assert_eq "prometheus in plugins list" "1" "$PLUGINS_PROM"

PLUGINS_LOGGER=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "http-logger")] | length')
assert_eq "http-logger in plugins list" "1" "$PLUGINS_LOGGER"

PLUGINS_REQUEST_ID=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "request-id")] | length')
assert_eq "request-id in plugins list (populates X-Request-Id for Vector)" "1" "$PLUGINS_REQUEST_ID"

PLUGINS_BUFFER=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "proxy-buffering")] | length')
assert_eq "proxy-buffering in plugins list" "1" "$PLUGINS_BUFFER"

NO_SEMCACHE=$(echo "$JSON_DATA" | jq '.nginx_config.http.custom_lua_shared_dict | has("semcache_state")')
assert_eq "semcache_state removed from shared dict" "false" "$NO_SEMCACHE"

NO_AI_PROXY=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "ai-proxy")] | length')
assert_eq "ai-proxy removed from plugins list" "0" "$NO_AI_PROXY"

NO_AI_PROXY_MULTI=$(echo "$JSON_DATA" | jq '[.plugins[] | select(. == "ai-proxy-multi")] | length')
assert_eq "ai-proxy-multi removed from plugins list" "0" "$NO_AI_PROXY_MULTI"

PROM_EXPORT_IP=$(echo "$JSON_DATA" | jq -r '.plugin_attr.prometheus.export_addr.ip')
assert_eq "prometheus export_addr ip is 0.0.0.0" "0.0.0.0" "$PROM_EXPORT_IP"

PROM_EXPORT_PORT=$(echo "$JSON_DATA" | jq -r '.plugin_attr.prometheus.export_addr.port')
assert_eq "prometheus export_addr port is 9100" "9100" "$PROM_EXPORT_PORT"

# http-logger log_format_extra is global plugin_metadata seeded from
# conf/apisix.yaml by seed-routes.sh (see test_apisix_yaml.sh), NOT config.yaml
# plugin_attr, because APISIX reads metadata from etcd, so plugin_attr is a
# no-op here.
NO_PLUGIN_ATTR_HTTP_LOGGER=$(echo "$JSON_DATA" | jq '.plugin_attr | has("http-logger")')
assert_eq "http-logger not configured via inert plugin_attr" "false" "$NO_PLUGIN_ATTR_HTTP_LOGGER"

HAS_ENVS=$(echo "$JSON_DATA" | jq '.nginx_config.envs | index("OPENCODE_API_KEY") != null')
assert_eq "nginx_config.envs contains OPENCODE_API_KEY" "true" "$HAS_ENVS"

HAS_OPENBAO_ENV=$(echo "$JSON_DATA" | jq '.nginx_config.envs | index("OPENBAO_TOKEN") != null')
assert_eq "nginx_config.envs contains OPENBAO_TOKEN" "true" "$HAS_OPENBAO_ENV"

summary
