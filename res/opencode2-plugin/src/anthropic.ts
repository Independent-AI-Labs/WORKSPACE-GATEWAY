import { createHash } from "node:crypto"

export const ANTHROPIC_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
export const ANTHROPIC_CALLBACK_URI = "https://platform.claude.com/oauth/code/callback"
export const ANTHROPIC_TOKEN_URL = "https://platform.claude.com/v1/oauth/token"
export const ANTHROPIC_SCOPES = [
  "org:create_api_key",
  "user:profile",
  "user:inference",
  "user:sessions:claude_code",
  "user:mcp_servers",
  "user:file_upload",
]
export const CLAUDE_CODE_ENTRYPOINT = "sdk-cli"
export const CLAUDE_CODE_IDENTITY = "You are a Claude agent, built on Anthropic's Claude Agent SDK."
const OAUTH_BETA = "oauth-2025-04-20"
const THINKING_BETA = "interleaved-thinking-2025-05-14"
export const REQUIRED_BETAS = [OAUTH_BETA, THINKING_BETA]
const CCH_SALT = "59cf53e54c78"
const CCH_POSITIONS = [4, 7, 20]
const MIN_CLAUDE_CODE_VERSION = "2.1.290"

export function claudeCodeVersion(): string {
  const override = process.env.ANTHROPIC_CLAUDE_CODE_VERSION
  return override && override.length > 0 ? override : MIN_CLAUDE_CODE_VERSION
}

function base64Url(bytes: Uint8Array): string {
  let binary = ""
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

export async function generatePkce(): Promise<{ verifier: string; challenge: string }> {
  const bytes = new Uint8Array(64)
  crypto.getRandomValues(bytes)
  const verifier = base64Url(bytes)
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier))
  return { verifier, challenge: base64Url(new Uint8Array(digest)) }
}

export function generateState(): string {
  return crypto.randomUUID().replace(/-/g, "")
}

export async function anthropicAuthorizeUrl(mode: "max" | "console"): Promise<{
  url: string
  verifier: string
  state: string
  redirectUri: string
}> {
  const pkce = await generatePkce()
  const state = generateState()
  const authorizeBase =
    mode === "console" ? "https://platform.claude.com/oauth/authorize" : "https://claude.ai/oauth/authorize"
  const url = new URL(authorizeBase)
  url.searchParams.set("code", "true")
  url.searchParams.set("client_id", ANTHROPIC_CLIENT_ID)
  url.searchParams.set("response_type", "code")
  url.searchParams.set("redirect_uri", ANTHROPIC_CALLBACK_URI)
  url.searchParams.set("scope", ANTHROPIC_SCOPES.join(" "))
  url.searchParams.set("code_challenge", pkce.challenge)
  url.searchParams.set("code_challenge_method", "S256")
  url.searchParams.set("state", state)
  return { url: url.toString(), verifier: pkce.verifier, state, redirectUri: ANTHROPIC_CALLBACK_URI }
}

export function parseAnthropicCallback(input: string): { code: string; state: string } | undefined {
  const trimmed = input.trim()
  try {
    const url = new URL(trimmed)
    const code = url.searchParams.get("code")
    const state = url.searchParams.get("state")
    if (code && state) return { code, state }
  } catch {
    const hashParts = trimmed.split("#")
    if (hashParts.length === 2 && hashParts[0] && hashParts[1]) return { code: hashParts[0], state: hashParts[1] }
    const params = new URLSearchParams(trimmed)
    const code = params.get("code")
    const state = params.get("state")
    if (code && state) return { code, state }
  }
  return undefined
}

export interface AnthropicTokens {
  access_token?: string
  refresh_token?: string
  expires_in?: number
  error?: string
}

export async function exchangeAnthropicCode(
  input: string,
  verifier: string,
  expectedState: string,
  redirectUri: string,
): Promise<AnthropicTokens> {
  const callback = parseAnthropicCallback(input)
  if (!callback) throw new Error("Anthropic OAuth callback could not be parsed")
  if (callback.state !== expectedState) throw new Error("Anthropic OAuth state mismatch")
  return postToken({
    code: callback.code,
    state: callback.state,
    grant_type: "authorization_code",
    client_id: ANTHROPIC_CLIENT_ID,
    redirect_uri: redirectUri,
    code_verifier: verifier,
  })
}

export async function refreshAnthropicToken(refreshToken: string): Promise<AnthropicTokens> {
  return postToken({
    grant_type: "refresh_token",
    refresh_token: refreshToken,
    client_id: ANTHROPIC_CLIENT_ID,
  })
}

async function postToken(payload: Record<string, string>): Promise<AnthropicTokens> {
  const response = await fetch(ANTHROPIC_TOKEN_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json, text/plain, */*",
      "User-Agent": "axios/1.13.6",
    },
    body: JSON.stringify(payload),
  })
  const body = (await response.json().catch(() => ({}))) as AnthropicTokens
  if (!response.ok) throw new Error(`Anthropic token request failed: HTTP ${response.status}`)
  if (!body.access_token) throw new Error("Anthropic token response has no access_token")
  return body
}

function sanitizeSystemText(text: string): string {
  const paragraphs = text.split(/\n\n+/)
  const filtered = paragraphs.filter(
    (paragraph) =>
      !paragraph.includes("You are OpenCode") &&
      !paragraph.includes("github.com/anomalyco/opencode") &&
      !paragraph.includes("opencode.ai/docs"),
  )
  return filtered
    .join("\n\n")
    .replaceAll("if OpenCode honestly", "if the assistant honestly")
    .replaceAll(
      "Here is some useful information about the environment you are running in:",
      "Environment context you are running in:",
    )
    .trim()
}

interface SystemBlock {
  type: string
  text: string
  cache_control?: unknown
}

function prependClaudeIdentity(system: unknown): SystemBlock[] {
  const identity: SystemBlock = { type: "text", text: CLAUDE_CODE_IDENTITY }
  if (system == null) return [identity]
  if (typeof system === "string") {
    const sanitized = sanitizeSystemText(system)
    if (sanitized === "" || sanitized === CLAUDE_CODE_IDENTITY) return [identity]
    return [identity, { type: "text", text: sanitized }]
  }
  if (Array.isArray(system)) {
    // Keep the other block fields: cache_control marks the prompt cache breakpoints.
    // Anthropic rejects empty text blocks, so blocks emptied by sanitizing are dropped.
    const sanitized = system
      .map((item): SystemBlock => {
        if (typeof item === "string") return { type: "text", text: sanitizeSystemText(item) }
        if (item && typeof item === "object") {
          const record = item as SystemBlock
          if (record.type === "text" && typeof record.text === "string") {
            return { ...record, text: sanitizeSystemText(record.text) }
          }
        }
        return { type: "text", text: String(item) }
      })
      .filter((block) => block.text !== "")
    if (sanitized[0]?.text === CLAUDE_CODE_IDENTITY) return sanitized
    return [identity, ...sanitized]
  }
  if (typeof system === "object") {
    const record = system as { type?: string; text?: string }
    const type = typeof record.type === "string" ? record.type : "text"
    const text = typeof record.text === "string" ? record.text : ""
    return [identity, { type, text: sanitizeSystemText(text) }]
  }
  return [identity]
}

// Prefixed tool name -> original name. Prefixing changes the first letter's case,
// so the original cannot be derived from the prefixed name alone.
const originalToolNames = new Map<string, string>()

function prefixName(name: string): string {
  const prefixed = `mcp_${name.charAt(0).toUpperCase()}${name.slice(1)}`
  originalToolNames.set(prefixed, name)
  return prefixed
}

function restoreToolBlock(block: unknown): boolean {
  if (!block || typeof block !== "object") return false
  const record = block as { type?: string; name?: string }
  if (record.type !== "tool_use" || typeof record.name !== "string") return false
  const original = originalToolNames.get(record.name)
  if (original === undefined) return false
  record.name = original
  return true
}

function restoreEventLine(line: string): string {
  if (!line.startsWith("data:") || !line.includes('"tool_use"')) return line
  const event = JSON.parse(line.slice(5)) as { content_block?: unknown }
  return restoreToolBlock(event.content_block) ? `data: ${JSON.stringify(event)}` : line
}

function restoreEventStream(body: ReadableStream<Uint8Array>): ReadableStream<Uint8Array> {
  const decoder = new TextDecoder()
  const encoder = new TextEncoder()
  let pending = ""
  return body.pipeThrough(
    new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) {
        pending += decoder.decode(chunk, { stream: true })
        const lines = pending.split("\n")
        pending = lines.pop() ?? ""
        for (const line of lines) controller.enqueue(encoder.encode(`${restoreEventLine(line)}\n`))
      },
      flush(controller) {
        pending += decoder.decode()
        if (pending !== "") controller.enqueue(encoder.encode(restoreEventLine(pending)))
      },
    }),
  )
}

/** Puts the original tool names back into a reply to a request changed by rewriteAnthropicRequest. */
export async function restoreAnthropicResponse(response: Response): Promise<Response> {
  if (!response.ok || !response.body) return response
  const contentType = response.headers.get("content-type") ?? ""
  const headers = new Headers(response.headers)
  headers.delete("content-length")
  headers.delete("content-encoding")
  const init = { status: response.status, statusText: response.statusText, headers }
  if (contentType.includes("text/event-stream")) return new Response(restoreEventStream(response.body), init)
  if (!contentType.includes("application/json")) return response
  const message = (await response.json()) as { content?: unknown }
  if (Array.isArray(message.content)) message.content.forEach(restoreToolBlock)
  return new Response(JSON.stringify(message), init)
}

function buildBillingHeader(messages: unknown, version: string): string | undefined {
  if (!Array.isArray(messages)) return undefined
  const firstUser = messages.find(
    (message) => message && typeof message === "object" && (message as { role?: string }).role === "user",
  ) as { content?: string | Array<{ type?: string; text?: string }> } | undefined
  if (!firstUser) return undefined
  let text = ""
  if (typeof firstUser.content === "string") text = firstUser.content
  else if (Array.isArray(firstUser.content)) {
    const block = firstUser.content.find((item) => item?.type === "text")
    if (block?.text) text = block.text
  }
  const cch = createHash("sha256").update(text).digest("hex").slice(0, 5)
  const chars = CCH_POSITIONS.map((index) => text[index] ?? "0").join("")
  const suffix = createHash("sha256")
    .update(`${CCH_SALT}${chars}${version}`)
    .digest("hex")
    .slice(0, 3)
  return `x-anthropic-billing-header: cc_version=${version}.${suffix}; cc_entrypoint=${CLAUDE_CODE_ENTRYPOINT}; cch=${cch};`
}

export function rewriteAnthropicBody(body: string, version = claudeCodeVersion()): string {
  let parsed: Record<string, unknown>
  try {
    parsed = JSON.parse(body) as Record<string, unknown>
  } catch {
    return body
  }
  const billing = buildBillingHeader(parsed.messages, version)
  const system = prependClaudeIdentity(parsed.system)
  if (billing) system.unshift({ type: "text", text: billing })
  parsed.system = system
  if (Array.isArray(parsed.tools)) {
    parsed.tools = parsed.tools.map((tool) => {
      if (!tool || typeof tool !== "object") return tool
      const record = tool as { name?: string }
      return record.name ? { ...record, name: prefixName(record.name) } : record
    })
  }
  if (Array.isArray(parsed.messages)) {
    parsed.messages = parsed.messages.map((message) => {
      if (!message || typeof message !== "object") return message
      const record = message as { content?: unknown }
      if (!Array.isArray(record.content)) return record
      return {
        ...record,
        content: record.content.map((block) => {
          if (!block || typeof block !== "object") return block
          const item = block as { type?: string; name?: string }
          return item.type === "tool_use" && item.name ? { ...item, name: prefixName(item.name) } : block
        }),
      }
    })
  }
  return JSON.stringify(parsed)
}

export function mergeBetaHeaders(headers: Headers): string {
  const incoming = headers.get("anthropic-beta") ?? ""
  const merged = [...REQUIRED_BETAS, ...incoming.split(",").map((item) => item.trim()).filter(Boolean)]
  return [...new Set(merged)].join(",")
}

export async function rewriteAnthropicRequest(request: Request, accessToken: string, version = claudeCodeVersion()): Promise<Request> {
  const url = new URL(request.url)
  if (url.pathname.endsWith("/v1/messages") && !url.searchParams.has("beta")) {
    url.searchParams.set("beta", "true")
  }
  const headers = new Headers(request.headers)
  headers.set("authorization", `Bearer ${accessToken}`)
  headers.set("anthropic-beta", mergeBetaHeaders(headers))
  headers.set("user-agent", `claude-cli/${version} (external, cli)`)
  headers.delete("x-api-key")
  const method = request.method.toUpperCase()
  let body: string | undefined
  if (method !== "GET" && method !== "HEAD") {
    const original = await request.clone().text()
    if (original.length > 0 && headers.get("content-type")?.includes("application/json")) {
      body = rewriteAnthropicBody(original, version)
      headers.delete("content-length")
    } else if (original.length > 0) {
      body = original
    }
  }
  return new Request(url.toString(), { method, headers, body })
}
