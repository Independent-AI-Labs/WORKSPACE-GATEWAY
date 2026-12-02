local lib = require("thinking_display_lib")

local pass = 0
local fail = 0

local function check(cond, msg)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        io.stderr:write("[FAIL] " .. msg .. "\n")
    end
end

local function assert_eq(actual, expected, msg)
    check(actual == expected, msg .. " expected=" .. tostring(expected) .. " actual=" .. tostring(actual))
end

local function set_display_tests()
    local body = { model = "claude-opus-4-7", thinking = { type = "adaptive" } }
    assert_eq(lib.apply(body, {}), "set_display", "adaptive without display: action")
    assert_eq(body.thinking.display, "summarized", "adaptive without display: default summarized")
    assert_eq(body.thinking.type, "adaptive", "adaptive without display: type kept")

    body = { model = "claude-sonnet-4-5", thinking = { type = "enabled", budget_tokens = 2048 } }
    assert_eq(lib.apply(body, {}), "set_display", "enabled without display: action")
    assert_eq(body.thinking.display, "summarized", "enabled without display: summarized")
    assert_eq(body.thinking.budget_tokens, 2048, "enabled without display: budget kept")

    body = { model = "claude-opus-5-5", thinking = { type = "adaptive" } }
    assert_eq(lib.apply(body, { display = "omitted" }), "set_display", "conf display override: action")
    assert_eq(body.thinking.display, "omitted", "conf display override: value")
end

local function untouched_tests()
    local body = { model = "claude-opus-5-5", thinking = { type = "adaptive", display = "omitted" } }
    assert_eq(lib.apply(body, {}), nil, "explicit client display: no action")
    assert_eq(body.thinking.display, "omitted", "explicit client display wins")

    body = { model = "claude-haiku-5-5", thinking = { type = "disabled" } }
    assert_eq(lib.apply(body, {}), nil, "disabled: no action")
    assert_eq(body.thinking.display, nil, "disabled: display never added (API 400s)")

    body = { model = "claude-sonnet-5-5", thinking = { type = "between_tools" } }
    assert_eq(lib.apply(body, {}), nil, "between_tools: no action")
    assert_eq(body.thinking.display, nil, "between_tools: display never added (API 400s)")

    body = { model = "claude-opus-5-5", thinking = "adaptive" }
    assert_eq(lib.apply(body, {}), nil, "non-table thinking: no action")

    assert_eq(lib.apply(nil, {}), nil, "nil body: no action")
    assert_eq(lib.apply("x", {}), nil, "string body: no action")
end

local function add_thinking_tests()
    local on = {
        "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5", "claude-sonnet-5",
        "claude-haiku-5-5", "claude-fable-5-2", "claude-mythos-5-1", "claude-mythos-preview",
    }
    for _, model in ipairs(on) do
        local body = { model = model }
        assert_eq(lib.apply(body, {}), "add_thinking", model .. ": absent thinking gets adaptive")
        assert_eq(body.thinking and body.thinking.type, "adaptive", model .. ": type adaptive")
        assert_eq(body.thinking and body.thinking.display, "summarized", model .. ": display summarized")
    end

    --Default-off models: adding thinking would change behavior (or 400).
    local off = {
        "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6", "claude-sonnet-4-6",
        "claude-opus-4-5-20251101", "claude-haiku-4-5-20251001", "claude-sonnet-4-5-20250929",
    }
    for _, model in ipairs(off) do
        local body = { model = model }
        assert_eq(lib.apply(body, {}), nil, model .. ": absent thinking untouched")
        assert_eq(body.thinking, nil, model .. ": no thinking added")
    end

    local body = { model = "claude-opus-5-5" }
    assert_eq(lib.apply(body, { default_adaptive_models = { "^custom%-" } }), nil,
        "conf model list replaces defaults")
    body = { model = "custom-x" }
    assert_eq(lib.apply(body, { default_adaptive_models = { "^custom%-" } }), "add_thinking",
        "conf model list matches")

    body = {}
    assert_eq(lib.apply(body, {}), nil, "missing model: no action")
end

local function uri_tests()
    check(lib.is_messages_uri("/anthropic/v1/messages"), "uri: /anthropic messages")
    check(lib.is_messages_uri("/anthropic-coding-plan/v1/messages"), "uri: coding-plan messages")
    check(not lib.is_messages_uri("/anthropic/v1/messages/count_tokens"), "uri: count_tokens skipped")
    check(not lib.is_messages_uri("/anthropic/v1/models"), "uri: models skipped")
    check(not lib.is_messages_uri(nil), "uri: nil")
end

local function codec_tests()
    local codec = lib.codec()
    local raw = '{"model":"claude-opus-5-5","tools":[],"system":"see https://x.y/z",'
        .. '"thinking":{"type":"adaptive"},"messages":[{"role":"user","content":"hi"}]}'
    local body = codec.decode(raw)
    assert_eq(lib.apply(body, {}), "set_display", "codec: apply on decoded body")
    local out = codec.encode(body)
    check(out:find('"tools":[]', 1, true) ~= nil, "codec: empty array stays [] got " .. tostring(out))
    check(out:find("https://x.y/z", 1, true) ~= nil, "codec: forward slash unescaped")
    check(out:find('"display":"summarized"', 1, true) ~= nil, "codec: display encoded")
    local again = codec.decode(out)
    assert_eq(again.messages[1].content, "hi", "codec: messages preserved")
end

set_display_tests()
untouched_tests()
add_thinking_tests()
uri_tests()
codec_tests()

io.stderr:write(string.format("[test_thinking_display_lib] %d passed, %d failed\n", pass, fail))
if fail > 0 then
    os.exit(1)
end
