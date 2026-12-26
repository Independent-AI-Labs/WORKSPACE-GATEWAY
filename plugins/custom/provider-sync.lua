--plugins/custom/provider-sync.lua
--Gateway-managed provider catalog and client config service.
--
--Reads static provider definitions from conf/providers/*.yaml, enriches them
--with model metadata and pricing from models.dev or provider endpoints, and
--exposes read-only HTTP endpoints for OpenCode clients.
--
--Required as: require("apisix.plugins.provider-sync")

local core = require("apisix.core")
local cjson = require("cjson.safe")

local catalog = require("apisix.plugins.provider_sync_catalog")

local plugin_name = "provider-sync"

local plugin = {
    version = 0.1,
    priority = 2570,
    name = plugin_name,
}

local M = plugin
plugin.schema = {
    type = "object",
    properties = {
        providers_dir = {
            type = "string",
            default = catalog.DEFAULT_PROVIDERS_DIR,
        },
        models_dev_url = {
            type = "string",
            default = catalog.DEFAULT_MODELS_DEV_URL,
        },
        ttl_seconds = {
            type = "integer",
            default = catalog.DEFAULT_TTL,
        },
        stale_seconds = {
            type = "integer",
            default = catalog.DEFAULT_STALE,
        },
        sync_timeout = {
            type = "integer",
            default = catalog.DEFAULT_SYNC_TIMEOUT,
        },
        warmup_on_init = {
            type = "boolean",
            default = catalog.DEFAULT_WARMUP,
        },
    },
}

function plugin.check_schema(conf)
    return core.schema.check(plugin.schema, conf)
end

local function get_gateway_base(ctx)
    local scheme = ngx.var.scheme or "http"
    local host = ngx.var.host or "localhost"
    local port = ngx.var.server_port
    local base = scheme .. "://" .. host
    if port and port ~= "" and port ~= "80" and port ~= "443" then
        base = base .. ":" .. port
    end
    return base
end

local function nonempty_string(value)
    return type(value) == "string" and value ~= ""
end

local function normalize_auth_methods(provider)
    local normalized = {}
    for _, raw in ipairs(provider.auth.methods) do
        local id = type(raw) == "table" and raw.id or nil
        if not nonempty_string(id) then
            core.log.warn("provider_sync: dropping auth method without id for provider ", provider.id or "?")
        else
            local flow = raw.flow
            if flow == "authorization_code" then
                flow = "authorization_code_pkce"
            end
            local valid_flow = flow == "device_authorization"
                or flow == "authorization_code_pkce"
                or flow == "client_oauth"
            local route = nonempty_string(raw.route) and raw.route or nil
            local valid = valid_flow
            local reason = nil
            if not valid then
                reason = "unsupported flow " .. tostring(flow)
            elseif flow ~= "client_oauth" and not route then
                valid = false
                reason = "missing route"
            end
            local engine = nil
            if valid and nonempty_string(raw.engine) then
                if flow ~= "client_oauth" then
                    valid = false
                    reason = "engine on non-client_oauth flow"
                elseif raw.engine == "grok" then
                    engine = raw.engine
                else
                    valid = false
                    reason = "unsupported engine " .. raw.engine
                end
            end
            if not valid then
                core.log.warn("provider_sync: dropping auth method ", id,
                    " for provider ", provider.id or "?", ": ", reason)
            else
                local method = {
                    id = id,
                    flow = flow,
                    label = nonempty_string(raw.label) and raw.label or id,
                }
                if route then
                    method.route = route
                end
                if engine then
                    method.engine = engine
                end
                table.insert(normalized, method)
            end
        end
    end
    return normalized
end

local function build_opencode_block(provider, gateway_base)
    local base_url = gateway_base .. provider.route
    local options = {
        baseURL = base_url,
    }
    if provider.options and provider.options.headers and type(provider.options.headers) == "table" then
        options.headers = {}
        for k, v in pairs(provider.options.headers) do
            options.headers[k] = v
        end
    end

    --Gateway-internal provenance is not part of the OpenCode model schema.
    local models = {}
    for model_id, model in pairs(provider.models or {}) do
        local copy = {}
        for k, v in pairs(model) do
            if k ~= "pricing" then
                copy[k] = v
            end
        end
        models[model_id] = copy
    end

    local auth_route = nil
    local auth_methods = nil
    local has_declared_methods = provider.auth
        and type(provider.auth.methods) == "table"
        and #provider.auth.methods > 0
    if has_declared_methods then
        --Declared methods are authoritative and may be route-less: a
        --client_oauth flow runs entirely in the OpenCode client (no gateway
        --auth route), so auth_route is emitted only when a method declares one.
        local normalized = normalize_auth_methods(provider)
        if #normalized > 0 then
            auth_methods = normalized
            auth_route = auth_methods[1].route
        end
    elseif provider.auth and provider.auth.type == "oauth" then
        auth_methods = {
            {
                id = provider.id .. "-headless",
                flow = "device_authorization",
                label = provider.id .. "-headless",
                route = provider.route .. "/auth",
            },
        }
        auth_route = auth_methods[1].route
    end

    return {
        provider_id = provider.id,
        provider = {
            name = provider.name,
            npm = provider.npm,
            options = options,
            models = models,
        },
        auth_type = provider.auth and provider.auth.type or "none",
        auth_route = auth_route,
        auth_methods = auth_methods,
        metadata = provider.metadata or {},
        oc2 = {
            config_version = 2,
            plugin_id = "workspace-gateway-oc2-auth",
            plugin_entry = {
                package = "workspace-gateway-oc2-auth",
                options = {
                    provider = provider.id,
                    gateway = gateway_base,
                },
            },
        },
    }
end

local function list_providers(enriched)
    local list = {}
    for id, provider in pairs(enriched or {}) do
        table.insert(list, {
            id = id,
            name = provider.name or id,
            auth_type = provider.auth and provider.auth.type or "none",
        })
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

local function json_response(status, body)
    core.response.set_header("Content-Type", "application/json")
    core.response.exit(status, cjson.encode(body))
end

function plugin.init()
    --APISIX calls plugin.init() during initialization. Warm up the cache
    --in the background so the first client request is fast.
    if not ngx or not ngx.timer then
        return
    end
    local default_conf = {}
    for k, v in pairs(plugin.schema.properties) do
        default_conf[k] = v.default
    end
    local ok, err = ngx.timer.at(0, function(premature)
        if premature then
            return
        end
        M.sync(default_conf)
    end)
    if not ok then
        core.log.warn("provider_sync: failed to spawn warmup timer: ", err or "unknown")
    end
end

function plugin.access(conf, ctx)
    local uri = ctx.var.uri or ""

    --POST /gateway/providers/sync
    if uri == "/gateway/providers/sync" then
        local result, err = M.sync(conf)
        if result then
            return json_response(200, {
                ok = true,
                providers_loaded = result.providers_loaded,
                models_enriched = result.models_enriched,
            })
        elseif err == "sync already in progress" then
            return json_response(202, { ok = true, status = "sync already in progress" })
        else
            core.log.error("provider_sync: sync failed: ", err or "unknown")
            return json_response(503, { error = "sync failed", details = err or "unknown" })
        end
    end

    local enriched, err = M.get_enriched(conf)
    if not enriched then
        core.log.error("provider_sync: cannot load enriched catalog: ", err or "unknown")
        return json_response(503, { error = "provider catalog unavailable", details = err or "unknown" })
    end

    --GET /gateway/providers
    if uri == "/gateway/providers" then
        return json_response(200, list_providers(enriched))
    end

    --GET /gateway/providers/{id}
    local id_only = uri:match("^/gateway/providers/([^/]+)$")
    if id_only then
        local provider = enriched[id_only]
        if not provider then
            return json_response(404, { error = "provider not found" })
        end
        return json_response(200, provider)
    end

    --GET /gateway/providers/{id}/opencode
    local id_opencode = uri:match("^/gateway/providers/([^/]+)/opencode$")
    if id_opencode then
        local provider = enriched[id_opencode]
        if not provider then
            return json_response(404, { error = "provider not found" })
        end
        local gateway_base = get_gateway_base(ctx)
        return json_response(200, build_opencode_block(provider, gateway_base))
    end

    return json_response(404, { error = "not found" })
end

M.sync = catalog.sync
M.get_enriched = catalog.get_enriched
return plugin
