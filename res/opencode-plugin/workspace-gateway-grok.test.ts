import { afterEach, describe, expect, it } from "bun:test"
import plugin, { buildAuthorizeUrl, generatePkce, pollDeviceCodeToken } from "./workspace-gateway-grok"

const OUR_ID = "workspace-gw-grok-passthrough"
const originalFetch = globalThis.fetch

type SetCall = { path?: { id?: string }; body?: { type?: string; refresh?: string } }

function makeInput(captured: { set?: SetCall } = {}) {
  return {
    client: {
      auth: {
        set: (args: SetCall) => {
          captured.set = args
          return Promise.resolve({})
        },
      },
      app: { log: () => Promise.resolve({}) },
    },
  } as unknown as Parameters<typeof plugin>[0]
}

function oauthAuth(overrides: Record<string, unknown> = {}) {
  return () =>
    Promise.resolve({
      type: "oauth",
      access: "access-token",
      refresh: "refresh-token",
      expires: Date.now() + 3_600_000,
      ...overrides,
    }) as never
}

afterEach(() => {
  globalThis.fetch = originalFetch
})

describe("workspace gateway grok plugin", () => {
  it("re-keys the auth hook to the gateway provider id", async () => {
    const hooks = await plugin(makeInput(), { provider: OUR_ID })
    expect(hooks.auth?.provider).toBe(OUR_ID)
    expect(hooks.auth?.methods.map((method) => method.label)).toEqual([
      "xAI Grok OAuth (SuperGrok Subscription)",
      "xAI Grok OAuth (Headless / Remote / VPS)",
    ])
  })

  it("requires a provider option", async () => {
    await expect(plugin(makeInput(), {})).rejects.toThrow("requires a provider option")
  })

  it("builds the xAI authorize URL with PKCE and subscription plan", async () => {
    const pkce = await generatePkce()
    const url = new URL(buildAuthorizeUrl(pkce, "state-1", "nonce-1"))
    expect(url.origin + url.pathname).toBe("https://auth.x.ai/oauth2/authorize")
    expect(url.searchParams.get("client_id")).toBe("b1a00492-073a-47ea-816f-4c329264a828")
    expect(url.searchParams.get("redirect_uri")).toBe("http://127.0.0.1:56121/callback")
    expect(url.searchParams.get("code_challenge")).toBe(pkce.challenge)
    expect(url.searchParams.get("code_challenge_method")).toBe("S256")
    expect(url.searchParams.get("scope")).toContain("grok-cli:access")
    expect(url.searchParams.get("plan")).toBe("generic")
    expect(url.searchParams.get("referrer")).toBe("opencode")
  })

  it("runs the device flow entirely client-side", async () => {
    const requested: string[] = []
    globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input)
      requested.push(url)
      if (url === "http://xai.test/device") {
        return Response.json({
          device_code: "DC-1",
          user_code: "ABCD-1234",
          verification_uri: "https://x.ai/device",
          verification_uri_complete: "https://x.ai/device?user_code=ABCD-1234",
          expires_in: 600,
          interval: 1,
        })
      }
      if (url === "http://xai.test/token") {
        return Response.json({ access_token: "AT", refresh_token: "RT", expires_in: 3600 })
      }
      return new Response("unexpected", { status: 500 })
    }) as typeof globalThis.fetch

    const hooks = await plugin(makeInput(), {
      provider: OUR_ID,
      deviceAuthorizationUrl: "http://xai.test/device",
      tokenUrl: "http://xai.test/token",
    })
    const device = hooks.auth!.methods.find((method) => method.type === "oauth" && method.label.includes("Headless"))
    const result = (await device!.authorize!()) as {
      url: string
      method: string
      callback: () => Promise<unknown>
    }
    expect(result.url).toBe("https://x.ai/device?user_code=ABCD-1234")
    expect(result.method).toBe("auto")
    expect(await result.callback()).toMatchObject({ type: "success", access: "AT", refresh: "RT" })
    expect(requested).toEqual(["http://xai.test/device", "http://xai.test/token"])
  })

  it("persists refreshed tokens under the gateway provider id and replaces the bearer", async () => {
    const captured: { set?: SetCall } = {}
    const seen: string[] = []
    globalThis.fetch = (async (input: RequestInfo | URL) => {
      const url = String(input)
      if (url === "http://xai.test/token") {
        return Response.json({ access_token: "new-access", refresh_token: "new-refresh", expires_in: 3600 })
      }
      seen.push(url)
      return new Response("{}", { status: 200 })
    }) as typeof globalThis.fetch

    const hooks = await plugin(makeInput(captured), { provider: OUR_ID, tokenUrl: "http://xai.test/token" })
    const options = (await hooks.auth!.loader!(oauthAuth({ expires: 0 }), { models: {} } as never)) as {
      apiKey: string
      fetch: (input: unknown, init?: unknown) => Promise<unknown>
    }
    await options.fetch("http://gateway.test/grok/chat/completions", {
      headers: { Authorization: `Bearer ${options.apiKey}`, "x-keep": "yes" },
    })

    expect(seen).toEqual(["http://gateway.test/grok/chat/completions"])
    expect(captured.set?.path?.id).toBe(OUR_ID)
    expect(captured.set?.body?.type).toBe("oauth")
    expect(captured.set?.body?.refresh).toBe("new-refresh")
  })

  it("honors device authorization_pending before success", async () => {
    let calls = 0
    globalThis.fetch = (async () => {
      calls++
      if (calls === 1) return Response.json({ error: "authorization_pending" }, { status: 400 })
      return Response.json({ access_token: "AT", refresh_token: "RT", expires_in: 3600 })
    }) as unknown as typeof globalThis.fetch

    const tokens = await pollDeviceCodeToken(
      { device_code: "DC", user_code: "UC", verification_uri: "https://x.ai/device", interval: 1, expires_in: 600 },
      { tokenUrl: "http://xai.test/token", sleep: async () => {} },
    )
    expect(tokens.access_token).toBe("AT")
    expect(calls).toBe(2)
  })
})
