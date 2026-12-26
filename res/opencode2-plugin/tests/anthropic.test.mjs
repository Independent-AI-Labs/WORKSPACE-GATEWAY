import test from "node:test"
import assert from "node:assert/strict"
import {
  anthropicAuthorizeUrl,
  mergeBetaHeaders,
  parseAnthropicCallback,
  restoreAnthropicResponse,
  rewriteAnthropicBody,
  rewriteAnthropicRequest,
} from "../dist/anthropic.js"

test("anthropic authorize URL carries PKCE and scopes", async () => {
  const started = await anthropicAuthorizeUrl("max")
  const url = new URL(started.url)
  assert.equal(url.origin, "https://claude.ai")
  assert.equal(url.searchParams.get("client_id"), "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
  assert.equal(url.searchParams.get("code_challenge_method"), "S256")
  assert.ok(url.searchParams.get("scope")?.includes("user:inference"))
  assert.equal(started.verifier.length > 20, true)
})

test("parseAnthropicCallback accepts URL, hash, and query forms", () => {
  const url = "https://platform.claude.com/oauth/code/callback?code=abc&state=xyz"
  assert.deepEqual(parseAnthropicCallback(url), { code: "abc", state: "xyz" })
  assert.deepEqual(parseAnthropicCallback("abc#xyz"), { code: "abc", state: "xyz" })
  assert.deepEqual(parseAnthropicCallback("code=abc&state=xyz"), { code: "abc", state: "xyz" })
  assert.equal(parseAnthropicCallback("only-code"), undefined)
})

test("rewriteAnthropicBody sanitizes system, identity, billing, and tool names", () => {
  const body = {
    system: "You are OpenCode. github.com/anomalyco/opencode",
    messages: [{ role: "user", content: [{ type: "text", text: "Hello" }, { type: "tool_use", name: "bash" }] }],
    tools: [{ name: "read_file" }],
  }
  const parsed = JSON.parse(rewriteAnthropicBody(JSON.stringify(body), "2.1.290"))
  assert.equal(parsed.system[0].text.startsWith("x-anthropic-billing-header:"), true)
  assert.equal(parsed.system[1].text, "You are a Claude agent, built on Anthropic's Claude Agent SDK.")
  assert.equal(parsed.system.some((block) => block.text.includes("github.com/anomalyco/opencode")), false)
  assert.equal(parsed.tools[0].name, "mcp_Read_file")
  assert.equal(parsed.messages[0].content[1].name, "mcp_Bash")
})

test("rewriteAnthropicBody keeps cache markers and drops emptied system blocks", () => {
  const cache_control = { type: "ephemeral" }
  const system = [{ type: "text", text: "You are OpenCode" }, { type: "text", text: "rules", cache_control }]
  const parsed = JSON.parse(rewriteAnthropicBody(JSON.stringify({ system, messages: [] })))
  assert.deepEqual(parsed.system.at(-1), { type: "text", text: "rules", cache_control })
  assert.equal(parsed.system.some((block) => block.text === ""), false)
})

test("restoreAnthropicResponse restores tool names in streams split at any byte", async () => {
  rewriteAnthropicBody(JSON.stringify({ tools: [{ name: "read" }, { name: "Write" }], messages: [] }))
  const event = (name) =>
    `event: content_block_start\ndata: ${JSON.stringify({ type: "content_block_start", content_block: { type: "tool_use", name } })}\n\n`
  const text = 'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"mcp_Read \u00e9"}}\n\n'
  const bytes = new TextEncoder().encode(event("mcp_Read") + text + event("mcp_Write"))
  const body = new ReadableStream({
    start(controller) {
      for (const byte of bytes) controller.enqueue(Uint8Array.of(byte))
      controller.close()
    },
  })
  const reply = await restoreAnthropicResponse(new Response(body, { headers: { "content-type": "text/event-stream" } }))
  assert.equal(await reply.text(), event("read") + text + event("Write"))
})

test("restoreAnthropicResponse restores tool names in JSON replies", async () => {
  rewriteAnthropicBody(JSON.stringify({ tools: [{ name: "read" }], messages: [] }))
  const reply = await restoreAnthropicResponse(
    Response.json({ content: [{ type: "tool_use", name: "mcp_Read" }, { type: "tool_use", name: "unknown" }] }),
  )
  assert.deepEqual((await reply.json()).content.map((block) => block.name), ["read", "unknown"])
})

test("rewriteAnthropicRequest adds beta, auth headers, and transforms JSON body", async () => {
  const request = new Request("http://gateway.test/anthropic/v1/messages", {
    method: "POST",
    headers: { "content-type": "application/json", "x-api-key": "remove-me", "anthropic-beta": "custom" },
    body: JSON.stringify({ system: "Hi", messages: [{ role: "user", content: "Hello" }] }),
  })
  const rewritten = await rewriteAnthropicRequest(request, "token-123", "2.1.290")
  const url = new URL(rewritten.url)
  assert.equal(url.searchParams.get("beta"), "true")
  assert.equal(rewritten.headers.get("authorization"), "Bearer token-123")
  assert.equal(rewritten.headers.get("x-api-key"), null)
  assert.equal(rewritten.headers.get("user-agent"), "claude-cli/2.1.290 (external, cli)")
  assert.ok(rewritten.headers.get("anthropic-beta")?.includes("oauth-2025-04-20"))
  assert.ok(rewritten.headers.get("anthropic-beta")?.includes("custom"))
  const body = await rewritten.json()
  assert.equal(body.system[0].text.startsWith("x-anthropic-billing-header:"), true)
})

test("mergeBetaHeaders deduplicates required and incoming betas", () => {
  const headers = new Headers({ "anthropic-beta": "oauth-2025-04-20, custom" })
  assert.equal(mergeBetaHeaders(headers), "oauth-2025-04-20,interleaved-thinking-2025-05-14,custom")
})
