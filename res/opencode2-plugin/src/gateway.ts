import type { Credential } from "@opencode/plugin"

export interface AuthMethod {
  id: string
  flow: string
  route?: string
  label?: string
  engine?: string
}

export interface ProviderDetail {
  provider_id?: string
  auth_type?: string
  auth_methods?: AuthMethod[]
}

export interface PluginOptions {
  gateway?: string
  provider?: string
  timeoutMs?: number
}

export interface TokenResponse {
  access_token?: string
  refresh_token?: string
  expires_in?: number
  error?: string
  error_code?: string
}

export interface DeviceStart {
  device_code: string
  verification_uri?: string
  verification_uri_complete?: string
  interval?: number
  expires_in?: number
}

export interface BrowserStart {
  authorization_url: string
  state: string
}

export function gatewayUrl(options: PluginOptions, path: string): string {
  let gateway = options.gateway
  if (!gateway) gateway = process.env.WORKSPACE_GATEWAY_URL
  if (!gateway) gateway = "http://localhost:9080"
  return `${gateway.replace(/\/$/, "")}${path}`
}

export async function gatewayRequest<T>(
  options: PluginOptions,
  path: string,
  init: RequestInit,
  acceptedStatuses: readonly number[] = [],
): Promise<T> {
  const headers = new Headers(init.headers)
  headers.set("Accept", "application/json")
  headers.set("Content-Type", "application/json")
  const response = await fetch(gatewayUrl(options, path), { ...init, headers })
  const body = (await response.json().catch(() => ({}))) as T
  if (!response.ok && !acceptedStatuses.includes(response.status)) {
    const reason = (body as { error?: unknown } | null)?.error
    const detail = typeof reason === "string" ? `: ${reason}` : ""
    throw new Error(`Workspace gateway OAuth request failed: HTTP ${response.status} ${path}${detail}`)
  }
  return body
}

export function oauthCredential(methodID: string, token: TokenResponse, now = Date.now()): Credential.OAuth {
  if (!token.access_token) throw new Error("gateway token response has no access_token")
  return {
    type: "oauth",
    methodID: methodID as Credential.OAuth["methodID"],
    access: token.access_token,
    refresh: token.refresh_token ?? "",
    expires: now + (token.expires_in ?? 3600) * 1000,
  }
}

export function selectEngine(method: AuthMethod): "gateway" | "anthropic" | "grok" {
  if (method.flow !== "client_oauth") {
    if (method.engine !== undefined) throw new Error(`auth method ${method.id} has engine on non-client_oauth flow`)
    return "gateway"
  }
  if (method.engine === undefined) return "anthropic"
  if (method.engine === "grok") return "grok"
  throw new Error(`auth method ${method.id} has unsupported engine ${method.engine}`)
}

export function anthropicMessagePath(path: string): string {
  if (!path.endsWith("/v1/messages")) return path
  const url = new URL(path, "http://localhost")
  url.searchParams.set("beta", "true")
  return `${url.pathname}${url.search}`
}

export function normalizeBases(options: PluginOptions): { provider: string; gateway: string } {
  if (!options.provider) throw new Error("workspace-gateway-oc2-auth requires a provider option")
  const gateway = (options.gateway ?? process.env.WORKSPACE_GATEWAY_URL ?? "http://localhost:9080").replace(/\/+$/, "")
  let url: URL
  try {
    url = new URL(gateway)
  } catch {
    throw new Error(`workspace-gateway-oc2-auth invalid gateway URL: ${gateway}`)
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new Error(`workspace-gateway-oc2-auth gateway must use http or https: ${gateway}`)
  }
  return { provider: options.provider, gateway }
}

export async function fetchProviderDetail(options: PluginOptions): Promise<ProviderDetail> {
  const { provider } = normalizeBases(options)
  const detail = await gatewayRequest<ProviderDetail>(options, `/gateway/providers/${provider}/opencode`, { method: "GET" })
  if (typeof detail !== "object" || detail === null || Array.isArray(detail)) {
    throw new Error(`provider ${provider} returned invalid metadata`)
  }
  if (detail.provider_id !== undefined && detail.provider_id !== provider) {
    throw new Error(`provider ${provider} metadata provider_id mismatch`)
  }
  if (detail.auth_methods !== undefined && !Array.isArray(detail.auth_methods)) {
    throw new Error(`provider ${provider} auth_methods must be an array`)
  }
  return detail
}
