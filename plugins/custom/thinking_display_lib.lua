--Decision core for the thinking-display plugin (no ngx; cjson only in codec).
--
--Claude 4.7+ models default Messages API `thinking.display` to "omitted":
--thinking blocks stream an empty `thinking` string plus the signature only.
--The gateway restores the readable summary by setting `display` when the
--client left it unset. An explicit client `display` always wins.
local M = {}

--Only these thinking types accept `display`; "disabled" and "between_tools"
--reject it with a 400.
local DISPLAY_TYPES = { adaptive = true, enabled = true }

--Models whose thinking is on by default (adaptive) with no `thinking` field.
--Adding an explicit adaptive config there is behavior-neutral; on default-off
--models (Opus 4.6-4.8, Sonnet 4.6, 4.5 family) it would turn thinking on, so
--those are never matched.
M.DEFAULT_ADAPTIVE_MODELS = {
    "^claude%-opus%-5",
    "^claude%-sonnet%-5",
    "^claude%-haiku%-5",
    "^claude%-fable%-",
    "^claude%-mythos%-",
}

M.DEFAULT_DISPLAY = "summarized"

local function matches_any(value, patterns)
    if type(value) ~= "string" then return false end
    for _, pattern in ipairs(patterns or {}) do
        if value:find(pattern) then return true end
    end
    return false
end

--Mutates `body` in place. Returns the action taken:
--  "set_display"   existing adaptive/enabled config gained `display`
--  "add_thinking"  default-on model gained {type="adaptive", display=...}
--  nil             body left unchanged
function M.apply(body, conf)
    if type(body) ~= "table" then return nil end
    conf = conf or {}
    local display = conf.display or M.DEFAULT_DISPLAY
    local thinking = body.thinking

    if thinking == nil then
        local patterns = conf.default_adaptive_models or M.DEFAULT_ADAPTIVE_MODELS
        if not matches_any(body.model, patterns) then return nil end
        body.thinking = { type = "adaptive", display = display }
        return "add_thinking"
    end

    if type(thinking) ~= "table" then return nil end
    if not DISPLAY_TYPES[thinking.type] then return nil end
    if thinking.display ~= nil then return nil end
    thinking.display = display
    return "set_display"
end

--True for Messages API create calls (`/v1/messages`, query excluded).
--`count_tokens` and other paths are left untouched.
function M.is_messages_uri(uri)
    return type(uri) == "string" and uri:find("/v1/messages$") ~= nil
end

--Private cjson instance for the body round-trip: keep `[]` as arrays (an
--empty `tools: []` must not become `{}`) and leave `/` unescaped, so the
--re-encoded body stays semantically identical to the client's.
function M.codec()
    local codec = require("cjson.safe").new()
    codec.decode_array_with_array_mt(true)
    codec.encode_escape_forward_slash(false)
    return codec
end

return M
