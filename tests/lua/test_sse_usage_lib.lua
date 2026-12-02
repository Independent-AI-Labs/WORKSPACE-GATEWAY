local sse_lib = require("sse_usage_lib")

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
    if type(expected) == "string" and type(actual) == "string" then
        check(actual == expected, msg .. " expected=[" .. expected .. "] actual=[" .. actual .. "]")
    else
        check(actual == expected, msg .. " expected=" .. tostring(expected) .. " actual=" .. tostring(actual))
    end
end

local function buffer_chunk_tests()
    do
        local complete, remainder = sse_lib.buffer_chunk(nil, "data: hello\n")
        assert_eq(complete, "data: hello\n", "buffer[1] simple line")
        assert_eq(remainder, "", "buffer[1] no remainder")
    end

    do
        local complete, remainder = sse_lib.buffer_chunk("data: partial", " world\n")
        assert_eq(complete, "data: partial world\n", "buffer[2] joined across chunks")
        assert_eq(remainder, "", "buffer[2] no remainder")
    end

    do
        local complete, remainder = sse_lib.buffer_chunk(nil, "data: no newline")
        assert_eq(complete, "", "buffer[3] no complete line")
        assert_eq(remainder, "data: no newline", "buffer[3] remainder kept")
    end

    do
        local complete, remainder = sse_lib.buffer_chunk("data: line1\npartial", "data: line2\n")
        assert_eq(complete, "data: line1\npartialdata: line2\n", "buffer[4] two lines joined")
        assert_eq(remainder, "", "buffer[4] no remainder")
    end

    do
        local complete, remainder = sse_lib.buffer_chunk(nil, "")
        assert_eq(complete, "", "buffer[5] empty chunk")
        assert_eq(remainder, "", "buffer[5] no remainder")
    end

    do
        local complete, remainder = sse_lib.buffer_chunk("keep", nil)
        assert_eq(complete, "", "buffer[6] nil chunk")
        assert_eq(remainder, "keep", "buffer[6] existing preserved")
    end
end

local function scan_sse_tests()
    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"content":"hi"}}],"usage":null}\n')
        check(usage == nil, "scan[1] null usage returns nil")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage(
            'data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15},"model":"minimax-m3"}\n')
        check(usage ~= nil, "scan[2] usage found")
        if usage then
            assert_eq(usage.prompt_tokens, 10, "scan[2] prompt_tokens")
            assert_eq(usage.completion_tokens, 5, "scan[2] completion_tokens")
            assert_eq(usage.total_tokens, 15, "scan[2] total_tokens")
        end
        assert_eq(model, "minimax-m3", "scan[2] model")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage("data: [DONE]\n")
        check(usage == nil, "scan[3] DONE returns nil")
        check(done == true, "scan[3] done flag set")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"content":"a"}}],"usage":null}\n' ..
            'data: {"choices":[{"delta":{"content":"b"}}],"usage":null}\n' ..
            'data: {"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":10,"total_tokens":30},"model":"gpt-5"}\n' ..
            'data: [DONE]\n')
        check(usage ~= nil, "scan[4] usage found in multi-line")
        if usage then
            assert_eq(usage.total_tokens, 30, "scan[4] total_tokens")
        end
        assert_eq(model, "gpt-5", "scan[4] model")
        check(done == true, "scan[4] done flag set")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage("")
        check(usage == nil, "scan[5] empty string returns nil")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage("event: ping\ndata: not json\n")
        check(usage == nil, "scan[6] non-data lines ignored")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage("data: {bad json}\n")
        check(usage == nil, "scan[7] bad json returns nil")
    end

    do
        local usage, model, done, cost = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"reasoning_content":"Therefore,"}}],"usage":null}\n' ..
            'data: {"choices":[{"delta":{"reasoning_content":" we conclude"}}],"usage":null}\n' ..
            'data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15,"reasoning_tokens":3},"model":"glm-5.2"}\n')
        check(usage ~= nil, "scan[8] reasoning usage found")
        assert_eq(usage.reasoning_tokens, 3, "scan[8] reasoning_tokens")
    end

    do
        local usage, model = sse_lib.scan_sse_for_usage(
            'event: response.completed\n' ..
            'data: {"type":"response.completed","response":{"model":"gpt-5.6-luna","usage":{"input_tokens":120,"output_tokens":30,"total_tokens":150,"input_tokens_details":{"cached_tokens":12},"output_tokens_details":{"reasoning_tokens":8}}}}\n')
        check(usage ~= nil, "scan[9] Responses usage found")
        if usage then
            assert_eq(usage.prompt_tokens, 120, "scan[9] input tokens")
            assert_eq(usage.completion_tokens, 30, "scan[9] output tokens")
            assert_eq(usage.total_tokens, 150, "scan[9] total tokens")
            assert_eq(usage.prompt_tokens_details.cached_tokens, 12, "scan[9] cached tokens")
            assert_eq(usage.completion_tokens_details.reasoning_tokens, 8, "scan[9] reasoning tokens")
        end
        assert_eq(model, "gpt-5.6-luna", "scan[9] model")
    end
end

local function parse_json_usage_tests()
    do
        local usage, model = sse_lib.parse_json_usage(
            '{"model":"minimax-m3","choices":[{"message":{"content":"hi"}}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}')
        check(usage ~= nil, "json[1] usage found")
        if usage then
            assert_eq(usage.prompt_tokens, 5, "json[1] prompt_tokens")
            assert_eq(usage.total_tokens, 8, "json[1] total_tokens")
        end
        assert_eq(model, "minimax-m3", "json[1] model")
    end

    do
        local usage = sse_lib.parse_json_usage('{"error":"bad request"}')
        check(usage == nil, "json[2] no usage field returns nil")
    end

    do
        local usage = sse_lib.parse_json_usage("not json at all")
        check(usage == nil, "json[3] invalid json returns nil")
    end

    do
        local usage = sse_lib.parse_json_usage("")
        check(usage == nil, "json[4] empty string returns nil")
    end

    do
        local usage = sse_lib.parse_json_usage(nil)
        check(usage == nil, "json[5] nil returns nil")
    end

    do
        local usage, model = sse_lib.parse_json_usage(
            '{"model":"gpt-5.6-luna","usage":{"input_tokens":11,"output_tokens":4,"total_tokens":15}}')
        check(usage ~= nil, "json[6] Responses usage found")
        assert_eq(usage.prompt_tokens, 11, "json[6] input tokens")
        assert_eq(usage.completion_tokens, 4, "json[6] output tokens")
        assert_eq(model, "gpt-5.6-luna", "json[6] model")
    end
end

local function extract_tokens_tests()
    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = 100, completion_tokens = 50, total_tokens = 150})
        assert_eq(pt, 100, "tokens[1] prompt")
        assert_eq(ct, 50, "tokens[1] completion")
        assert_eq(tt, 150, "tokens[1] total")
        assert_eq(cached, 0, "tokens[1] cached")
        assert_eq(reasoning, 0, "tokens[1] reasoning")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(nil)
        assert_eq(pt, 0, "tokens[2] nil prompt")
        assert_eq(ct, 0, "tokens[2] nil completion")
        assert_eq(tt, 0, "tokens[2] nil total")
        assert_eq(cached, 0, "tokens[2] cached")
        assert_eq(reasoning, 0, "tokens[2] reasoning")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens({})
        assert_eq(pt, 0, "tokens[3] empty prompt")
        assert_eq(ct, 0, "tokens[3] empty completion")
        assert_eq(tt, 0, "tokens[3] empty total")
        assert_eq(cached, 0, "tokens[3] cached")
        assert_eq(reasoning, 0, "tokens[3] reasoning")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = "42", completion_tokens = "17", total_tokens = "59"})
        assert_eq(pt, 42, "tokens[4] string prompt")
        assert_eq(ct, 17, "tokens[4] string completion")
        assert_eq(tt, 59, "tokens[4] string total")
        assert_eq(cached, 0, "tokens[4] cached")
        assert_eq(reasoning, 0, "tokens[4] reasoning")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = 10, completion_tokens = 20, total_tokens = 30,
             cached_tokens = 5, reasoning_tokens = 3})
        assert_eq(cached, 5, "tokens[5] cached from top-level")
        assert_eq(reasoning, 3, "tokens[5] reasoning from top-level")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = 10, completion_tokens = 20, total_tokens = 30,
             prompt_tokens_details = {cached_tokens = 7}})
        assert_eq(cached, 7, "tokens[6] cached from details")
    end

    do
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = 10, completion_tokens = 20, total_tokens = 30,
             completion_tokens_details = {reasoning_tokens = 4}})
        assert_eq(reasoning, 4, "tokens[7] reasoning from details")
    end

    do
        --No upstream-reported reasoning field: value is explicitly 0, never
        --estimated from reasoning_content text.
        local pt, ct, tt, cached, reasoning = sse_lib.extract_tokens(
            {prompt_tokens = 10, completion_tokens = 20, total_tokens = 30})
        assert_eq(reasoning, 0, "tokens[8] unreported reasoning is zero")
    end
end

local function content_detection_tests()
    -- FR-1.2: has_content flags the first content-bearing event so
    -- sse-usage can stamp ttft_content_ms.
    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"content":"Hello"}}]}\n\n')
        assert_eq(has_content, true, "content[1] delta.content")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"reasoning_content":"thinking"}}]}\n\n')
        assert_eq(has_content, true, "content[2] delta.reasoning_content")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"response.output_text.delta","delta":"hi"}\n\n')
        assert_eq(has_content, true, "content[3] responses-api text delta")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"response.reasoning_text.delta","delta":"hm"}\n\n')
        assert_eq(has_content, true, "content[4] responses-api reasoning delta")
    end

    do
        --Lifecycle events carry no content: created/role frames, empty deltas.
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"response.created","response":{}}\n\n' ..
            'data: {"choices":[{"delta":{"role":"assistant","content":""}}]}\n\n')
        assert_eq(has_content, false, "content[5] created/empty frames")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: [DONE]\n\n')
        assert_eq(has_content, false, "content[6] done only")
    end

    do
        --Content and usage can appear in the same scan batch; both surface.
        local usage, _, done, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"choices":[{"delta":{"content":"x"}}]}\n' ..
            'data: {"usage":{"prompt_tokens":5,"completion_tokens":1,"total_tokens":6}}\n' ..
            'data: [DONE]\n\n')
        assert_eq(has_content, true, "content[7] mixed batch content")
        assert_eq(done, true, "content[7] mixed batch done")
        assert_eq(usage ~= nil, true, "content[7] mixed batch usage")
    end

    do
        --Anthropic extended-thinking delta counts as generated output, so a
        --reasoning model stamps TTFT at its first token instead of the answer
        --tail (which collapsed the decode window).
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}\n\n')
        assert_eq(has_content, true, "content[9] anthropic thinking_delta")
    end

    do
        --Anthropic tool-call input streams as input_json_delta/partial_json;
        --tool-only turns must also stamp TTFT.
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"a\\":"}}\n\n')
        assert_eq(has_content, true, "content[10] anthropic input_json_delta")
    end

    do
        --Empty thinking/partial_json frames are lifecycle, not content.
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}\n\n')
        assert_eq(has_content, false, "content[11] empty thinking_delta")
    end

    do
        --content_block_start opens a generated block before any delta. With
        --display "omitted" the thinking deltas stay empty, so the block open
        --is the first observable generation signal under both display modes.
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}\n\n')
        assert_eq(has_content, true, "content[12] thinking block start (omitted display)")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n')
        assert_eq(has_content, true, "content[13] text block start")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"edit","input":{}}}\n\n')
        assert_eq(has_content, true, "content[14] tool_use block start")
    end

    do
        local _, _, _, _, has_content = sse_lib.scan_sse_for_usage(
            'data: {"type":"content_block_start","index":0}\n\n')
        assert_eq(has_content, false, "content[15] block start without content_block")
    end

    do
        --Fifth return value is additive: old four-value contract unchanged.
        local usage, model, done, cost = sse_lib.scan_sse_for_usage(
            'data: {"model":"m","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2,"estimated_cost":0.01}}\n\n')
        assert_eq(usage ~= nil, true, "content[8] usage still first")
        assert_eq(model, "m", "content[8] model still second")
        assert_eq(done, false, "content[8] done still third")
        assert_eq(cost, 0.01, "content[8] cost still fourth")
    end
end

local function anthropic_stream_tests()
    -- Anthropic /v1/messages SSE: message_start carries the input-side
    -- usage under obj.message.usage with EXCLUSIVE cache counts;
    -- content_block_delta carries text in a delta TABLE; message_delta
    -- carries the final output count; the stream ends with message_stop
    -- (no [DONE] sentinel).
    do
        local stream = table.concat({
            'event: message_start',
            'data: {"type":"message_start","message":{"id":"msg_1","model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":1,"cache_creation_input_tokens":50,"cache_read_input_tokens":400}}}',
            '',
            'event: content_block_delta',
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}',
            '',
            'event: message_delta',
            'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}',
            '',
            'event: message_stop',
            'data: {"type":"message_stop"}',
            '',
        }, "\n")
        local usage, model, done, cost, has_content = sse_lib.scan_sse_for_usage(stream)
        assert_eq(model, "claude-sonnet-4-5", "anthropic[1] model from message_start")
        assert_eq(done, true, "anthropic[1] message_stop completes stream")
        assert_eq(has_content, true, "anthropic[1] text delta table counts as content")
        check(usage ~= nil, "anthropic[1] usage found")
        if usage then
            --Inclusive convention: 100 plain + 400 read + 50 write = 550 in.
            assert_eq(usage.prompt_tokens, 550, "anthropic[1] input folded with cache")
            assert_eq(usage.completion_tokens, 42, "anthropic[1] final output from message_delta")
            assert_eq(usage.total_tokens, 592, "anthropic[1] total recomputed")
            local pt, ct, tt, cached, reasoning, cache_write = sse_lib.extract_tokens(usage)
            assert_eq(pt, 550, "anthropic[1] extract prompt_tokens")
            assert_eq(ct, 42, "anthropic[1] extract completion_tokens")
            assert_eq(cached, 400, "anthropic[1] extract cached = cache_read only")
            assert_eq(reasoning, 0, "anthropic[1] no reasoning dimension")
            assert_eq(cache_write, 50, "anthropic[1] extract cache_write separately")
        end
        assert_eq(cost, 0, "anthropic[1] no upstream cost field")
    end

    do
        --No cache usage: plain input passes through unchanged.
        local stream = table.concat({
            'data: {"type":"message_start","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":7,"output_tokens":2}}}',
            'data: {"type":"message_delta","delta":{},"usage":{"output_tokens":9}}',
            'data: {"type":"message_stop"}',
            '',
        }, "\n")
        local usage, _, done = sse_lib.scan_sse_for_usage(stream)
        assert_eq(done, true, "anthropic[2] done")
        check(usage ~= nil, "anthropic[2] usage found")
        if usage then
            assert_eq(usage.prompt_tokens, 7, "anthropic[2] input without cache")
            assert_eq(usage.completion_tokens, 9, "anthropic[2] output merged")
        end
    end

    do
        --message_delta WITHOUT a later message_stop: provider-aborted look
        --(done stays false, partial usage still surfaces).
        local stream = table.concat({
            'data: {"type":"message_start","message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":1}}}',
            'data: {"type":"message_delta","delta":{},"usage":{"output_tokens":5}}',
            '',
        }, "\n")
        local usage, _, done = sse_lib.scan_sse_for_usage(stream)
        assert_eq(done, false, "anthropic[3] no message_stop keeps stream open")
        if usage then
            assert_eq(usage.completion_tokens, 5, "anthropic[3] partial output kept")
        end
    end

    do
        --Non-stream JSON: Anthropic puts usage and model at the top level.
        local usage, model, cost = sse_lib.parse_json_usage(
            '{"id":"msg_2","model":"claude-opus-4-6","usage":{"input_tokens":30,"output_tokens":12,"cache_read_input_tokens":10}}')
        check(usage ~= nil, "anthropic[4] json usage found")
        assert_eq(model, "claude-opus-4-6", "anthropic[4] json model")
        if usage then
            assert_eq(usage.prompt_tokens, 40, "anthropic[4] json input folded")
            assert_eq(usage.completion_tokens, 12, "anthropic[4] json output")
        end
        assert_eq(cost, 0, "anthropic[4] json no cost")
    end

    do
        --Cost math over the inclusive numbers: sonnet-4.5 at $3/M input,
        --$15/M output, $0.3/M cache read. 150 uncached + 400 cached in,
        --42 out => 150*3/1e6 + 400*0.3/1e6 + 42*15/1e6.
        local usage = sse_lib.normalize_usage({
            input_tokens = 150, output_tokens = 42,
            cache_read_input_tokens = 400,
        })
        local pt, ct, _, cached = sse_lib.extract_tokens(usage)
        local cost = (pt - cached) * 3 / 1e6 + cached * 0.3 / 1e6 + ct * 15 / 1e6
        assert_eq(pt - cached, 150, "anthropic[5] uncached input is plain input")
        assert_eq(math.floor(cost * 1e9), 1200000, "anthropic[5] computed cost usd*1e9")
    end
end

local function buffered_delivery_tests()
    --Real stream: chunks spread over seconds, content early.
    check(not sse_lib.is_buffered_delivery(true, 500, 8000, 600, 8500),
        "buffered[1] spread stream not buffered")
    --Whole-body burst: first byte and last chunk within the window at EOF.
    check(sse_lib.is_buffered_delivery(true, 7900, 7950, 7900, 7960),
        "buffered[2] whole-body burst")
    --Tail burst: headers early, all content in the final burst.
    check(sse_lib.is_buffered_delivery(true, 100, 8000, 7950, 8000),
        "buffered[3] tail burst")
    --Very short answer delivered in one burst still classifies as burst.
    check(sse_lib.is_buffered_delivery(true, 50, 90, 60, 95),
        "buffered[4] short burst")
    --Cancel before any content: nothing delivered, never classified.
    check(not sse_lib.is_buffered_delivery(true, 100, 100, 0, 5000),
        "buffered[5] no content not buffered")
    --JSON rows are non-stream via is_stream, never via this flag.
    check(not sse_lib.is_buffered_delivery(false, 900, 900, 900, 900),
        "buffered[6] json not flagged")
    --Missing/nil inputs stay false.
    check(not sse_lib.is_buffered_delivery(true, nil, nil, nil, nil),
        "buffered[7] nil inputs")
    check(not sse_lib.is_buffered_delivery(true, 0, 0, 100, 5000),
        "buffered[8] no first byte, content mid-stream")
    --Boundary: exactly the window is not a burst.
    check(not sse_lib.is_buffered_delivery(true, 1000, 1100, 1000, 5000),
        "buffered[9] span == window not burst")
    check(not sse_lib.is_buffered_delivery(true, 100, 5000, 4900, 5000),
        "buffered[10] tail gap == window not burst")
end

local function refusal_tests()
    -- Anthropic message_delta stop_reason refusal.
    local _, _, _, _, _, refused = sse_lib.scan_sse_for_usage(
        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"refusal"}}\n')
    assert_eq(refused, true, "refusal[1] anthropic stop_reason refusal flagged")
    -- OpenAI finish_reason content_filter.
    local _, _, _, _, _, refused2 = sse_lib.scan_sse_for_usage(
        'data: {"choices":[{"finish_reason":"content_filter","delta":{}}]}\n')
    assert_eq(refused2, true, "refusal[2] openai finish_reason content_filter flagged")
    -- OpenAI message.refusal non-null.
    local _, _, _, _, _, refused3 = sse_lib.scan_sse_for_usage(
        'data: {"choices":[{"message":{"refusal":"blocked"}}]}\n')
    assert_eq(refused3, true, "refusal[3] openai message.refusal flagged")
    -- Normal completion is not a refusal.
    local _, _, _, _, _, refused4 = sse_lib.scan_sse_for_usage(
        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\ndata: [DONE]\n')
    assert_eq(refused4, false, "refusal[4] end_turn not flagged")
    -- JSON error body carrying content_filter type.
    local _, _, _, jref = sse_lib.parse_json_usage(
        '{"error":{"type":"content_filter","message":"blocked"}}')
    assert_eq(jref, true, "refusal[5] json content_filter error flagged")
    -- event_is_refusal direct.
    assert_eq(sse_lib.event_is_refusal({stop_reason = "refusal"}), true, "refusal[6] helper top-level stop_reason")
    assert_eq(sse_lib.event_is_refusal({type = "message_delta", delta = {stop_reason = "end_turn"}}), false, "refusal[7] helper end_turn")
    assert_eq(sse_lib.event_is_refusal(nil), false, "refusal[8] helper nil safe")
end

local function main()
    buffer_chunk_tests()
    scan_sse_tests()
    parse_json_usage_tests()
    extract_tokens_tests()
    content_detection_tests()
    anthropic_stream_tests()
    buffered_delivery_tests()
    refusal_tests()

    io.write(string.format("\n==== SSE usage lib tests: %d passed, %d failed ====\n", pass, fail))
    if fail > 0 then
        io.stderr:write(string.format("FAILED: %d test(s) failed\n", fail))
        os.exit(1)
    end
end

main()
