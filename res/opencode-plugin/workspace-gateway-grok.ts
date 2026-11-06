import { createServer, type Server } from "node:http"
import type { Hooks, Plugin, PluginOptions } from "@opencode-ai/plugin"

// Client-side xAI Grok OAuth engine for gateway provider ids.
//
// Mirrors OpenCode's built-in xAI auth plugin (packages/opencode/src/plugin/xai.ts)
// for the subscription path, exactly as the Anthropic wrapper re-keys the
// community Claude Pro/Max plugin. The gateway never sees xAI credentials: the
// OAuth exchange, refresh rotation, and auth store writes all happen here in
// the client. The generated wrapper supplies the gateway provider id so the
// hook and refresh writes land under that id instead of `xai`.
const CLIENT_ID = "b1a00492-073a-47ea-816f-4c329264a828"
const AUTHORIZE_URL = "https://auth.x.ai/oauth2/authorize"
const TOKEN_URL = "https://auth.x.ai/oauth2/token"
const DEVICE_AUTHORIZATION_URL = "https://auth.x.ai/oauth2/device/code"
const DEVICE_CODE_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code"
const SCOPE = "openid profile email offline_access grok-cli:access api:access"

const DEVICE_CODE_DEFAULT_INTERVAL_MS = 5_000
const DEVICE_CODE_MIN_INTERVAL_MS = 1_000
const DEVICE_CODE_SLOW_DOWN_INCREMENT_MS = 5_000
const DEVICE_CODE_DEFAULT_EXPIRES_MS = 5 * 60 * 1000
const OAUTH_POLLING_SAFETY_MARGIN_MS = 3_000

const OAUTH_HOST = "127.0.0.1"
const OAUTH_PORT = 56121
const OAUTH_REDIRECT_PATH = "/callback"
const REDIRECT_URI = `http://${OAUTH_HOST}:${OAUTH_PORT}${OAUTH_REDIRECT_PATH}`

const ACCESS_TOKEN_REFRESH_SKEW_MS = 120_000
const DUMMY_KEY = "opencode-oauth-dummy-key"
const USER_AGENT = "workspace-gateway/0.1"

type Options = PluginOptions & {
  provider?: string
  authorizeUrl?: string
  tokenUrl?: string
  deviceAuthorizationUrl?: string
}

type PkceCodes = { verifier: string; challenge: string }

export interface TokenResponse {
  access_token: string
  refresh_token: string
  id_token?: string
  token_type?: string
  expires_in?: number
  scope?: string
}

export interface DeviceCodeResponse {
  device_code: string
  user_code: string
  verification_uri: string
  verification_uri_complete?: string
  expires_in?: number
  interval?: number
}

type DeviceTokenErrorBody = { error?: string; error_description?: string }

function authHeaders() {
  return {
    "Content-Type": "application/x-www-form-urlencoded",
    Accept: "application/json",
    "User-Agent": USER_AGENT,
  }
}

export async function generatePkce(): Promise<PkceCodes> {
  const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  const verifier = Array.from(crypto.getRandomValues(new Uint8Array(64)))
    .map((b) => chars[b % chars.length])
    .join("")
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier))
  return { verifier, challenge: base64UrlEncode(hash) }
}

function base64UrlEncode(buffer: ArrayBuffer): string {
  const binary = String.fromCharCode(...new Uint8Array(buffer))
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

function generateState(): string {
  return base64UrlEncode(crypto.getRandomValues(new Uint8Array(32)).buffer)
}

export function buildAuthorizeUrl(
  pkce: PkceCodes,
  state: string,
  nonce: string,
  options: Options = {},
): string {
  const params = new URLSearchParams({
    response_type: "code",
    client_id: CLIENT_ID,
    redirect_uri: REDIRECT_URI,
    scope: SCOPE,
    code_challenge: pkce.challenge,
    code_challenge_method: "S256",
    state,
    nonce,
    plan: "generic",
    referrer: "opencode",
  })
  return `${options.authorizeUrl ?? AUTHORIZE_URL}?${params.toString()}`
}

export function accessTokenIsExpiring(
  token: string | undefined,
  skewMs: number = ACCESS_TOKEN_REFRESH_SKEW_MS,
): boolean {
  if (!token || typeof token !== "string") return false
  const parts = token.split(".")
  if (parts.length < 2) return false
  try {
    let payload = parts[1].replace(/-/g, "+").replace(/_/g, "/")
    while (payload.length % 4 !== 0) payload += "="
    const claims = JSON.parse(Buffer.from(payload, "base64").toString("utf8"))
    if (typeof claims?.exp !== "number") return false
    return claims.exp * 1000 <= Date.now() + Math.max(0, skewMs)
  } catch (error) {
    console.warn(`workspace-gateway-grok: could not parse token expiry: ${String(error)}`)
    return false
  }
}

async function exchangeCodeForTokens(
  code: string,
  pkce: PkceCodes,
  options: Options = {},
): Promise<TokenResponse> {
  const response = await fetch(options.tokenUrl ?? TOKEN_URL, {
    method: "POST",
    headers: authHeaders(),
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code,
      redirect_uri: REDIRECT_URI,
      client_id: CLIENT_ID,
      code_verifier: pkce.verifier,
    }).toString(),
  })
  if (!response.ok) {
    const detail = await response.text().catch(() => "")
    throw new Error(`xAI token exchange failed (${response.status})${detail ? `: ${detail}` : ""}`)
  }
  return response.json() as Promise<TokenResponse>
}

async function refreshAccessToken(refreshToken: string, options: Options = {}): Promise<TokenResponse> {
  const response = await fetch(options.tokenUrl ?? TOKEN_URL, {
    method: "POST",
    headers: authHeaders(),
    body: new URLSearchParams({
      grant_type: "refresh_token",
      refresh_token: refreshToken,
      client_id: CLIENT_ID,
    }).toString(),
  })
  if (!response.ok) {
    const detail = await response.text().catch(() => "")
    throw new Error(`xAI token refresh failed (${response.status})${detail ? `: ${detail}` : ""}`)
  }
  return response.json() as Promise<TokenResponse>
}

export async function requestDeviceCode(options: Options = {}): Promise<DeviceCodeResponse> {
  const response = await fetch(options.deviceAuthorizationUrl ?? DEVICE_AUTHORIZATION_URL, {
    method: "POST",
    headers: authHeaders(),
    body: new URLSearchParams({ client_id: CLIENT_ID, scope: SCOPE }).toString(),
  })
  if (!response.ok) {
    const detail = await response.text().catch(() => "")
    throw new Error(`xAI device code request failed (${response.status})${detail ? `: ${detail}` : ""}`)
  }
  const json = (await response.json()) as DeviceCodeResponse
  if (!json.device_code || !json.user_code || !json.verification_uri) {
    throw new Error("xAI device code response is missing device_code / user_code / verification_uri")
  }
  return json
}

function positiveSecondsToMs(value: unknown, defaultMs: number): number {
  const seconds = Number(value)
  return Number.isFinite(seconds) && seconds > 0 ? seconds * 1000 : defaultMs
}

export async function pollDeviceCodeToken(
  device: DeviceCodeResponse,
  options: Options & { sleep?: (ms: number) => Promise<void>; now?: () => number } = {},
): Promise<TokenResponse> {
  const sleep = options.sleep ?? ((ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms)))
  const now = options.now ?? (() => Date.now())
  const expiresInMs = positiveSecondsToMs(device.expires_in, DEVICE_CODE_DEFAULT_EXPIRES_MS)
  const deadline = now() + expiresInMs
  let intervalMs = Math.max(
    positiveSecondsToMs(device.interval, DEVICE_CODE_DEFAULT_INTERVAL_MS),
    DEVICE_CODE_MIN_INTERVAL_MS,
  )

  while (now() < deadline) {
    const response = await fetch(options.tokenUrl ?? TOKEN_URL, {
      method: "POST",
      headers: authHeaders(),
      body: new URLSearchParams({
        grant_type: DEVICE_CODE_GRANT_TYPE,
        client_id: CLIENT_ID,
        device_code: device.device_code,
      }).toString(),
    })
    if (response.ok) return (await response.json()) as TokenResponse

    const body = (await response.json().catch(() => ({}))) as DeviceTokenErrorBody
    const remaining = Math.max(0, deadline - now())
    if (body.error === "authorization_pending") {
      await sleep(Math.min(intervalMs + OAUTH_POLLING_SAFETY_MARGIN_MS, remaining))
      continue
    }
    if (body.error === "slow_down") {
      intervalMs += DEVICE_CODE_SLOW_DOWN_INCREMENT_MS
      await sleep(Math.min(intervalMs + OAUTH_POLLING_SAFETY_MARGIN_MS, remaining))
      continue
    }
    if (body.error === "access_denied" || body.error === "authorization_denied") {
      throw new Error("xAI device authorization was denied")
    }
    if (body.error === "expired_token") {
      throw new Error("xAI device code expired - please re-run login")
    }
    const detail = body.error_description ?? body.error ?? ""
    throw new Error(`xAI device token exchange failed (${response.status})${detail ? `: ${detail}` : ""}`)
  }
  throw new Error("xAI device authorization timed out")
}

const CORS_ALLOWED_ORIGINS = new Set(["https://accounts.x.ai", "https://auth.x.ai"])

interface PendingOAuth {
  pkce: PkceCodes
  state: string
  resolve: (tokens: TokenResponse) => void
  reject: (error: Error) => void
}

let oauthServer: ReturnType<typeof createServer> | undefined
let pendingOAuth: PendingOAuth | undefined

async function startOAuthServer(): Promise<void> {
  if (oauthServer) return

  const server: Server = createServer((req, res) => {
    const url = new URL(req.url || "/", `http://${OAUTH_HOST}:${OAUTH_PORT}`)

    const origin = req.headers["origin"]
    const allowOrigin = typeof origin === "string" && CORS_ALLOWED_ORIGINS.has(origin) ? origin : ""
    if (allowOrigin) {
      res.setHeader("Access-Control-Allow-Origin", allowOrigin)
      res.setHeader("Access-Control-Allow-Methods", "GET, OPTIONS")
      res.setHeader("Access-Control-Allow-Headers", "Content-Type")
      res.setHeader("Access-Control-Allow-Private-Network", "true")
      res.setHeader("Vary", "Origin")
    }

    if (req.method === "OPTIONS") {
      res.writeHead(204)
      res.end()
      return
    }

    if (url.pathname === OAUTH_REDIRECT_PATH) {
      const code = url.searchParams.get("code")
      const state = url.searchParams.get("state")
      const error = url.searchParams.get("error")
      const errorDescription = url.searchParams.get("error_description")

      if (error) {
        const errorMsg = errorDescription || error
        pendingOAuth?.reject(new Error(errorMsg))
        pendingOAuth = undefined
        res.writeHead(200, { "Content-Type": "text/html" })
        res.end(`<html><body>xAI authorization failed: ${errorMsg}</body></html>`)
        return
      }
      if (!code) {
        pendingOAuth?.reject(new Error("Missing authorization code"))
        pendingOAuth = undefined
        res.writeHead(400, { "Content-Type": "text/html" })
        res.end("<html><body>Missing authorization code</body></html>")
        return
      }
      if (!pendingOAuth || state !== pendingOAuth.state) {
        pendingOAuth?.reject(new Error("Invalid state - potential CSRF attack"))
        pendingOAuth = undefined
        res.writeHead(400, { "Content-Type": "text/html" })
        res.end("<html><body>Invalid state</body></html>")
        return
      }

      const current = pendingOAuth
      pendingOAuth = undefined
      exchangeCodeForTokens(code, current.pkce)
        .then((tokens) => current.resolve(tokens))
        .catch((err) => current.reject(err))

      res.writeHead(200, { "Content-Type": "text/html" })
      res.end("<html><body>Authentication received. You may close this tab.</body></html>")
      return
    }

    if (url.pathname === "/cancel") {
      pendingOAuth?.reject(new Error("Login cancelled"))
      pendingOAuth = undefined
      res.writeHead(200)
      res.end("Login cancelled")
      return
    }

    res.writeHead(404)
    res.end("Not found")
  })

  await new Promise<void>((resolve, reject) => {
    const onError = (err: Error) => {
      oauthServer = undefined
      reject(err)
    }
    server.once("error", onError)
    server.listen(OAUTH_PORT, OAUTH_HOST, () => {
      server.removeListener("error", onError)
      resolve()
    })
    oauthServer = server
  })
}

function stopOAuthServer() {
  if (oauthServer) {
    oauthServer.close()
    oauthServer = undefined
  }
}

function waitForOAuthCallback(pkce: PkceCodes, state: string): Promise<TokenResponse> {
  if (pendingOAuth) {
    pendingOAuth.reject(new Error("Superseded by a newer xAI authorize request"))
    pendingOAuth = undefined
  }
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      if (pendingOAuth) {
        pendingOAuth = undefined
        reject(new Error("OAuth callback timeout - authorization took too long"))
      }
    }, 5 * 60 * 1000)

    pendingOAuth = {
      pkce,
      state,
      resolve: (tokens) => {
        clearTimeout(timeout)
        resolve(tokens)
      },
      reject: (error) => {
        clearTimeout(timeout)
        reject(error)
      },
    }
  })
}

const plugin: Plugin = async (input, rawOptions) => {
  const options = rawOptions as Options
  const provider = options.provider
  if (!provider) throw new Error("workspace-gateway-grok requires a provider option")

  const methods: NonNullable<Hooks["auth"]>["methods"] = [
    {
      label: "xAI Grok OAuth (SuperGrok Subscription)",
      type: "oauth",
      authorize: async () => {
        await startOAuthServer()
        const pkce = await generatePkce()
        const state = generateState()
        const nonce = generateState()
        const authUrl = buildAuthorizeUrl(pkce, state, nonce, options)
        const callbackPromise = waitForOAuthCallback(pkce, state)

        return {
          url: authUrl,
          instructions: "Complete authorization in your browser. This window will close automatically.",
          method: "auto" as const,
          callback: async () => {
            try {
              const tokens = await callbackPromise
              return {
                type: "success" as const,
                refresh: tokens.refresh_token,
                access: tokens.access_token,
                expires: Date.now() + (tokens.expires_in ?? 3600) * 1000,
              }
            } catch {
              return { type: "failed" as const }
            } finally {
              stopOAuthServer()
            }
          },
        }
      },
    },
    {
      label: "xAI Grok OAuth (Headless / Remote / VPS)",
      type: "oauth",
      authorize: async () => {
        const device = await requestDeviceCode(options)
        const browserUrl = device.verification_uri_complete ?? device.verification_uri
        return {
          url: browserUrl,
          instructions: `Open ${device.verification_uri} on any device and enter code: ${device.user_code}`,
          method: "auto" as const,
          callback: async () => {
            try {
              const tokens = await pollDeviceCodeToken(device, options)
              return {
                type: "success" as const,
                refresh: tokens.refresh_token,
                access: tokens.access_token,
                expires: Date.now() + (tokens.expires_in ?? 3600) * 1000,
              }
            } catch {
              return { type: "failed" as const }
            }
          },
        }
      },
    },
  ]

  const loader: NonNullable<NonNullable<Hooks["auth"]>["loader"]> = async (getAuth) => {
    const auth = await getAuth()
    if (auth.type !== "oauth") return {}

    let refreshPromise: Promise<{ access: string; refresh: string; expires: number }> | undefined

    return {
      apiKey: DUMMY_KEY,
      async fetch(requestInput: RequestInfo | URL, init?: RequestInit) {
        let currentAuth = await getAuth()
        if (currentAuth.type !== "oauth") return fetch(requestInput, init)

        const expiresSoon =
          !currentAuth.expires ||
          currentAuth.expires - Date.now() <= ACCESS_TOKEN_REFRESH_SKEW_MS ||
          accessTokenIsExpiring(currentAuth.access)
        if (expiresSoon) {
          if (!refreshPromise) {
            const refreshToken = currentAuth.refresh
            refreshPromise = refreshAccessToken(refreshToken, options)
              .then(async (tokens) => {
                const expires = Date.now() + (tokens.expires_in ?? 3600) * 1000
                const refresh = tokens.refresh_token || refreshToken
                await input.client.auth
                  .set({
                    path: { id: provider },
                    body: { type: "oauth", access: tokens.access_token, refresh, expires },
                  })
                  .catch((error: unknown) => {
                    console.warn(`workspace-gateway-grok: failed to persist refreshed token: ${String(error)}`)
                  })
                return { access: tokens.access_token, refresh, expires }
              })
              .finally(() => {
                refreshPromise = undefined
              })
          }
          const refreshed = await refreshPromise
          currentAuth = { ...currentAuth, ...refreshed }
        }

        const headers = new Headers(requestInput instanceof Request ? requestInput.headers : undefined)
        if (init?.headers) {
          const entries =
            init.headers instanceof Headers
              ? init.headers.entries()
              : Array.isArray(init.headers)
                ? init.headers
                : Object.entries(init.headers as Record<string, string | undefined>)
          for (const [key, value] of entries) {
            if (value !== undefined) headers.set(key, String(value))
          }
        }
        headers.set("authorization", `Bearer ${currentAuth.access}`)
        headers.set("User-Agent", USER_AGENT)

        return fetch(requestInput, { ...init, headers })
      },
    }
  }

  return {
    auth: {
      provider,
      loader,
      methods,
    },
  }
}

export default plugin
