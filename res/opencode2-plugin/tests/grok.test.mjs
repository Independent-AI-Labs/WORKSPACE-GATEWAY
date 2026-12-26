import test from "node:test"
import assert from "node:assert/strict"
import {
  buildGrokAuthorizeUrl,
  generatePkce,
  GROK_REDIRECT_URI,
  pollGrokDeviceToken,
  rewriteGrokRequest,
} from "../dist/grok.js"

test("grok authorize URL carries PKCE, state, nonce, and scope", async () => {
  const pkce = await generatePkce()
  const url = new URL(buildGrokAuthorizeUrl(pkce, "state-1", "nonce-1"))
  assert.equal(url.origin, "https://auth.x.ai")
  assert.equal(url.searchParams.get("redirect_uri"), GROK_REDIRECT_URI)
  assert.equal(url.searchParams.get("code_challenge_method"), "S256")
  assert.equal(url.searchParams.get("state"), "state-1")
  assert.ok(url.searchParams.get("scope")?.includes("grok-cli:access"))
})

test("rewriteGrokRequest injects bearer and user agent for JSON bodies", async () => {
  const request = new Request("http://gateway.test/grok/v1/chat/completions", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ model: "grok", messages: [] }),
  })
  const rewritten = await rewriteGrokRequest(request, "grok-token")
  assert.equal(rewritten.headers.get("authorization"), "Bearer grok-token")
  assert.equal(rewritten.headers.get("user-agent"), "workspace-gateway/0.1")
  assert.equal((await rewritten.json()).model, "grok")
})

test("pollGrokDeviceToken retries pending then returns tokens", async () => {
  const originalFetch = globalThis.fetch
  const calls = []
  const replies = [
    { error: "authorization_pending" },
    { access_token: "tok", refresh_token: "ref", expires_in: 120 },
  ]
  globalThis.fetch = async (url, init) => {
    calls.push({ url: String(url), body: String(init.body) })
    const payload = replies.shift() ?? { error: "expired_token" }
    return new Response(JSON.stringify(payload), { status: 200, headers: { "content-type": "application/json" } })
  }
  try {
    const tokens = await pollGrokDeviceToken(
      { device_code: "dev", user_code: "user", verification_uri: "https://auth.x.ai/device", interval: 0.001, expires_in: 5 },
      async () => undefined,
    )
    assert.equal(tokens.access_token, "tok")
    assert.equal(calls.length, 2)
    assert.ok(calls[0].body.includes("device_code=dev"))
  } finally {
    globalThis.fetch = originalFetch
  }
})
