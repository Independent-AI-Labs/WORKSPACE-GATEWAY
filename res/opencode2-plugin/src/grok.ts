export const GROK_CLIENT_ID = "b1a00492-073a-47ea-816f-4c329264a828"
export const GROK_AUTHORIZE_URL = "https://auth.x.ai/oauth2/authorize"
export const GROK_TOKEN_URL = "https://auth.x.ai/oauth2/token"
export const GROK_DEVICE_URL = "https://auth.x.ai/oauth2/device/code"
export const GROK_DEVICE_GRANT = "urn:ietf:params:oauth:grant-type:device_code"
export const GROK_SCOPE = "openid profile email offline_access grok-cli:access api:access"
export const GROK_OAUTH_HOST = "127.0.0.1"
export const GROK_OAUTH_PORT = 56121
export const GROK_REDIRECT_PATH = "/callback"
export const GROK_REDIRECT_URI = `http://${GROK_OAUTH_HOST}:${GROK_OAUTH_PORT}${GROK_REDIRECT_PATH}`
export const GROK_USER_AGENT = "workspace-gateway/0.1"
const DEVICE_DEFAULT_INTERVAL_MS = 5000
const DEVICE_MIN_INTERVAL_MS = 1000
const DEVICE_SLOW_DOWN_MS = 5000
const DEVICE_DEFAULT_EXPIRES_MS = 300000
const POLL_MARGIN_MS = 3000

export interface GrokTokens {
  access_token?: string
  refresh_token?: string
  expires_in?: number
  error?: string
  error_description?: string
}

export interface GrokDeviceStart {
  device_code: string
  user_code: string
  verification_uri: string
  verification_uri_complete?: string
  expires_in?: number
  interval?: number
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
  return base64Url(crypto.getRandomValues(new Uint8Array(32)))
}

export function buildGrokAuthorizeUrl(pkce: { challenge: string }, state: string, nonce: string): string {
  const params = new URLSearchParams({
    response_type: "code",
    client_id: GROK_CLIENT_ID,
    redirect_uri: GROK_REDIRECT_URI,
    scope: GROK_SCOPE,
    code_challenge: pkce.challenge,
    code_challenge_method: "S256",
    state,
    nonce,
    plan: "generic",
    referrer: "opencode",
  })
  return `${GROK_AUTHORIZE_URL}?${params.toString()}`
}

function formHeaders(): Record<string, string> {
  return {
    "Content-Type": "application/x-www-form-urlencoded",
    Accept: "application/json",
    "User-Agent": GROK_USER_AGENT,
  }
}

export async function exchangeGrokCode(code: string, verifier: string): Promise<GrokTokens> {
  const response = await fetch(GROK_TOKEN_URL, {
    method: "POST",
    headers: formHeaders(),
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code,
      redirect_uri: GROK_REDIRECT_URI,
      client_id: GROK_CLIENT_ID,
      code_verifier: verifier,
    }).toString(),
  })
  const body = (await response.json().catch(() => ({}))) as GrokTokens
  if (!response.ok) throw new Error(`xAI token exchange failed: HTTP ${response.status}`)
  if (!body.access_token) throw new Error("xAI token response has no access_token")
  return body
}

export async function refreshGrokToken(refreshToken: string): Promise<GrokTokens> {
  const response = await fetch(GROK_TOKEN_URL, {
    method: "POST",
    headers: formHeaders(),
    body: new URLSearchParams({
      grant_type: "refresh_token",
      refresh_token: refreshToken,
      client_id: GROK_CLIENT_ID,
    }).toString(),
  })
  const body = (await response.json().catch(() => ({}))) as GrokTokens
  if (!response.ok) throw new Error(`xAI token refresh failed: HTTP ${response.status}`)
  if (!body.access_token) throw new Error("xAI refresh response has no access_token")
  return body
}

export async function requestGrokDeviceCode(): Promise<GrokDeviceStart> {
  const response = await fetch(GROK_DEVICE_URL, {
    method: "POST",
    headers: formHeaders(),
    body: new URLSearchParams({ client_id: GROK_CLIENT_ID, scope: GROK_SCOPE }).toString(),
  })
  const body = (await response.json().catch(() => ({}))) as GrokDeviceStart
  if (!response.ok) throw new Error(`xAI device code request failed: HTTP ${response.status}`)
  if (!body.device_code || !body.verification_uri) throw new Error("xAI device response is incomplete")
  return body
}

export async function pollGrokDeviceToken(
  device: GrokDeviceStart,
  sleep: (ms: number) => Promise<void> = (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
): Promise<GrokTokens> {
  const expiresIn = device.expires_in && device.expires_in > 0 ? device.expires_in * 1000 : DEVICE_DEFAULT_EXPIRES_MS
  const deadline = Date.now() + expiresIn
  let interval = Math.max((device.interval ?? 5) * 1000, DEVICE_MIN_INTERVAL_MS)
  while (Date.now() < deadline) {
    const response = await fetch(GROK_TOKEN_URL, {
      method: "POST",
      headers: formHeaders(),
      body: new URLSearchParams({
        grant_type: GROK_DEVICE_GRANT,
        client_id: GROK_CLIENT_ID,
        device_code: device.device_code,
      }).toString(),
    })
    const body = (await response.json().catch(() => ({}))) as GrokTokens
    if (response.ok && body.access_token) return body
    const remaining = Math.max(0, deadline - Date.now())
    if (body.error === "authorization_pending") {
      await sleep(Math.min(interval + POLL_MARGIN_MS, remaining))
      continue
    }
    if (body.error === "slow_down") {
      interval += DEVICE_SLOW_DOWN_MS
      await sleep(Math.min(interval + POLL_MARGIN_MS, remaining))
      continue
    }
    throw new Error(`xAI device token failed: ${body.error_description ?? body.error ?? response.status}`)
  }
  throw new Error("xAI device authorization timed out")
}

export async function rewriteGrokRequest(request: Request, accessToken: string): Promise<Request> {
  const headers = new Headers(request.headers)
  headers.set("authorization", `Bearer ${accessToken}`)
  headers.set("user-agent", GROK_USER_AGENT)
  const method = request.method.toUpperCase()
  if (method === "GET" || method === "HEAD") {
    return new Request(request.url, { method, headers })
  }
  const body = await request.clone().arrayBuffer()
  return new Request(request.url, { method, headers, body: body.byteLength > 0 ? body : undefined })
}
