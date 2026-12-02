--thinking-display: make Anthropic thinking summaries visible by default.
--
--Claude 4.7+ models default `thinking.display` to "omitted", so clients that
--never set it (OpenCode, Claude Code) receive empty thinking blocks. This
--plugin sets `display` on POST /v1/messages bodies that leave it unset; the
--decision lives in thinking_display_lib.lua. Bodies that are not JSON, already
--carry `display`, or use a thinking type that rejects it pass through
--unchanged and are never re-encoded.
local core = require("apisix.core")
local lib = require("apisix.plugins.thinking_display_lib")

local cjson = lib.codec()

local plugin_name = "thinking-display"

local plugin = {
    version = 0.1,
    --After key-meta (2530), before redact (2500) so redaction sees the
    --final body and re-encodes it once more with its own walker.
    priority = 2510,
    name = plugin_name,
}

plugin.schema = {
    type = "object",
    properties = {
        display = {
            type = "string",
            enum = { "summarized", "omitted" },
            default = lib.DEFAULT_DISPLAY,
        },
        default_adaptive_models = {
            type = "array",
            items = { type = "string", minLength = 1 },
        },
    },
}

function plugin.check_schema(conf)
    return core.schema.check(plugin.schema, conf)
end

function plugin.access(conf, ctx)
    if ngx.req.get_method() ~= "POST" then return end
    if not lib.is_messages_uri(ctx.var.uri) then return end

    local raw = core.request.get_body()
    if type(raw) ~= "string" or raw == "" then return end

    local body, decode_err = cjson.decode(raw)
    if type(body) ~= "table" then
        core.log.warn(plugin_name, ": body is not a JSON object, forwarding unchanged: ",
            decode_err or type(body))
        return
    end

    local action = lib.apply(body, conf)
    if not action then return end

    local encoded, err = cjson.encode(body)
    if not encoded then
        core.log.error(plugin_name, ": re-encode failed, forwarding original body: ", err)
        return
    end
    ngx.req.set_body_data(encoded)
    ctx.thinking_display_action = action
end

return plugin
