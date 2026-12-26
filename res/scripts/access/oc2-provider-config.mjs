#!/usr/bin/env node
import { chmodSync, copyFileSync, existsSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs"
import { dirname, join, resolve, sep } from "node:path"
import { homedir } from "node:os"

const PLUGIN_ID = "workspace-gateway-oc2-auth"
const PLUGIN_PACKAGE = "workspace-gateway-oc2-auth"
const FLOWS = new Set(["device_authorization", "authorization_code_pkce", "client_oauth"])
const GATEWAY_FLOWS = new Set(["device_authorization", "authorization_code_pkce"])

function isObject(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function isNonEmptyString(value) {
  return typeof value === "string" && value.length > 0
}

function isWithin(root, target) {
  return target === root || target.startsWith(`${root}${sep}`)
}

function parseArgs(argv) {
  const args = {}
  const booleans = new Set(["all", "sync", "help", "remove-plugin"])
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (!arg.startsWith("--")) throw new Error(`unknown argument: ${arg}`)
    const eq = arg.indexOf("=")
    const key = arg.slice(2, eq === -1 ? undefined : eq)
    if (booleans.has(key)) {
      if (eq !== -1) throw new Error(`option --${key} takes no value`)
      args[key] = true
      continue
    }
    if (eq !== -1) {
      args[key] = arg.slice(eq + 1)
      continue
    }
    const value = argv[i + 1]
    if (value === undefined || value.startsWith("--")) throw new Error(`option --${key} requires a value`)
    args[key] = value
    i += 1
  }
  return args
}

export function stripJsonc(text) {
  let output = ""
  let string = false
  let line = false
  let block = false
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    const next = text[i + 1]
    if (string) {
      output += ch
      if (ch === "\\") {
        output += next ?? ""
        i += 1
      } else if (ch === '"') string = false
      continue
    }
    if (line) {
      output += ch
      if (ch === "\n") line = false
      continue
    }
    if (block) {
      if (ch === "*" && next === "/") {
        i += 1
        block = false
      }
      continue
    }
    if (ch === '"') {
      string = true
      output += ch
    } else if (ch === "/" && next === "/") {
      line = true
      i += 1
    } else if (ch === "/" && next === "*") {
      block = true
      i += 1
    } else output += ch
  }
  return output
}

export function mergeProviderConfig(existing, providerID, providerBlock, pluginEntry) {
  if (!isObject(existing)) throw new Error("OC2 config root must be a JSON object")
  if (existing.provider !== undefined && !isObject(existing.provider)) {
    throw new Error("OC2 config provider field must be an object")
  }
  if (existing.plugins !== undefined && !Array.isArray(existing.plugins)) {
    throw new Error("OC2 config plugins field must be an array")
  }
  const next = { ...existing }
  next.provider = { ...(existing.provider ?? {}), [providerID]: providerBlock }
  const plugins = Array.isArray(existing.plugins) ? [...existing.plugins] : []
  const filtered = plugins.filter((entry) => {
    if (typeof entry !== "object" || entry === null) return true
    const options = entry.options
    if (typeof options !== "object" || options === null) return true
    return options.provider !== providerID
  })
  if (pluginEntry) filtered.push(pluginEntry)
  next.plugins = filtered
  return next
}

export function validateGateway(value) {
  if (!isNonEmptyString(value)) throw new Error("gateway URL is required")
  let url
  try {
    url = new URL(value)
  } catch (error) {
    throw new Error(`invalid gateway URL: ${value}`)
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new Error(`gateway URL must use http or https: ${value}`)
  }
  if (url.username || url.password) {
    throw new Error(`gateway URL must not contain credentials: ${value}`)
  }
  return value.replace(/\/+$/, "")
}

export function resolveOc2Home(cliHome) {
  return resolve(cliHome ?? process.env.OC2_HOME ?? join(homedir(), ".opencode2"))
}

function v1Roots() {
  const home = resolve(homedir())
  const configBase = process.env.XDG_CONFIG_HOME ? resolve(process.env.XDG_CONFIG_HOME) : join(home, ".config")
  const dataBase = process.env.XDG_DATA_HOME ? resolve(process.env.XDG_DATA_HOME) : join(home, ".local", "share")
  const stateBase = process.env.XDG_STATE_HOME ? resolve(process.env.XDG_STATE_HOME) : join(home, ".local", "state")
  const cacheBase = process.env.XDG_CACHE_HOME ? resolve(process.env.XDG_CACHE_HOME) : join(home, ".cache")
  const roots = [
    join(configBase, "opencode"),
    join(dataBase, "opencode"),
    join(stateBase, "opencode"),
    join(cacheBase, "opencode"),
    join(home, ".config", "opencode"),
    join(home, ".local", "share", "opencode"),
    join(home, ".local", "state", "opencode"),
    join(home, ".cache", "opencode"),
  ]
  return [...new Set(roots.map((item) => resolve(item)))]
}

export function assertConfigAllowed(oc2Home, configPath) {
  const root = resolve(oc2Home)
  const target = resolve(configPath)
  if (!isWithin(root, target)) {
    throw new Error(`OC2 config must stay under OC2_HOME ${root}: ${target}`)
  }
  for (const v1 of v1Roots()) {
    if (isWithin(v1, target)) {
      throw new Error(`OC2 config must not target V1 path ${v1}: ${target}`)
    }
  }
  return target
}

function assertNoConflictingSiblings(configPath) {
  const dir = dirname(configPath)
  for (const name of ["config.json", "opencode.json"]) {
    const sibling = join(dir, name)
    if (existsSync(sibling) && statSync(sibling).size > 0) {
      throw new Error(`refusing to write with non-empty sibling config: ${sibling}; rm -f ${sibling}`)
    }
  }
}

function resolvePluginDir(pluginPackage, oc2Home) {
  const candidate = pluginPackage ?? join(resolve(oc2Home), "config", "opencode", "plugins", "gateway-auth")
  const pluginDir = resolve(candidate)
  if (!existsSync(pluginDir) || !statSync(pluginDir).isDirectory()) {
    throw new Error(`OC2 plugin directory not found: ${pluginDir}`)
  }
  const entry = join(pluginDir, "index.js")
  if (!existsSync(entry) || !statSync(entry).isFile()) {
    throw new Error(`OC2 plugin entry not found: ${entry}`)
  }
  return pluginDir
}

async function requestJSON(url, init, fetchImpl, context) {
  let response
  try {
    response = await fetchImpl(url, init)
  } catch (error) {
    throw new Error(`${context}: request failed for ${url}: ${error instanceof Error ? error.message : String(error)}`)
  }
  const text = await response.text()
  let body
  if (text.length > 0) {
    try {
      body = JSON.parse(text)
    } catch (error) {
      throw new Error(`${context}: invalid JSON from ${url} (HTTP ${response.status})`)
    }
  }
  if (!response.ok) {
    throw new Error(`${context}: HTTP ${response.status} from ${url}`)
  }
  return { status: response.status, body }
}

export async function syncGateway(gateway, fetchImpl = fetch) {
  const url = `${gateway}/gateway/providers/sync`
  let response
  try {
    response = await fetchImpl(url, { method: "POST", headers: { Accept: "application/json" } })
  } catch (error) {
    throw new Error(`gateway provider sync failed: request failed for ${url}: ${error instanceof Error ? error.message : String(error)}`)
  }
  if (response.status === 200 || response.status === 202) {
    return { status: response.status }
  }
  throw new Error(`gateway provider sync failed: HTTP ${response.status} from ${url}`)
}

export async function listProviders(gateway, fetchImpl = fetch) {
  const url = `${gateway}/gateway/providers`
  const { body } = await requestJSON(url, { method: "GET", headers: { Accept: "application/json" } }, fetchImpl, "gateway provider discovery")
  if (!Array.isArray(body)) throw new Error(`gateway provider discovery: response from ${url} is not an array`)
  const ids = body.map((item) => {
    if (!isObject(item) || !isNonEmptyString(item.id)) {
      throw new Error(`gateway provider discovery: entry without id from ${url}`)
    }
    return item.id
  })
  const sorted = [...new Set(ids)].sort()
  if (sorted.length === 0) throw new Error(`gateway provider discovery: no providers from ${url}`)
  return sorted
}

function validateAuthMethods(methods, providerID) {
  if (methods === undefined || methods === null) return []
  if (!Array.isArray(methods)) {
    throw new Error(`gateway provider ${providerID}: auth_methods must be an array`)
  }
  const normalized = []
  for (const method of methods) {
    if (!isObject(method) || !isNonEmptyString(method.id)) {
      throw new Error(`gateway provider ${providerID}: auth method missing id`)
    }
    if (!FLOWS.has(method.flow)) {
      throw new Error(`gateway provider ${providerID}: auth method ${method.id} has unsupported flow ${method.flow}`)
    }
    const context = `gateway provider ${providerID}: auth method ${method.id}`
    if (GATEWAY_FLOWS.has(method.flow) && !isNonEmptyString(method.route)) {
      throw new Error(`${context} requires route`)
    }
    if (method.route !== undefined && !isNonEmptyString(method.route)) {
      throw new Error(`${context} has invalid route`)
    }
    if (method.engine !== undefined) {
      if (method.flow !== "client_oauth") throw new Error(`${context} has engine on non-client_oauth flow`)
      if (method.engine !== "grok") throw new Error(`${context} has unsupported engine ${method.engine}`)
    }
    if (method.label !== undefined && typeof method.label !== "string") {
      throw new Error(`${context} has invalid label`)
    }
    normalized.push({ ...method })
  }
  return normalized
}

export function validateProviderDetail(detail, providerID) {
  if (!isObject(detail)) throw new Error(`gateway provider ${providerID}: response is not an object`)
  if (detail.provider_id !== providerID) {
    throw new Error(`gateway provider ${providerID}: response provider_id mismatch (${detail.provider_id})`)
  }
  const provider = detail.provider
  if (!isObject(provider)) throw new Error(`gateway provider ${providerID}: missing provider block`)
  for (const key of ["name", "npm"]) {
    if (!isNonEmptyString(provider[key])) throw new Error(`gateway provider ${providerID}: provider.${key} is required`)
  }
  if (!isObject(provider.options)) throw new Error(`gateway provider ${providerID}: provider.options must be an object`)
  if (!isObject(provider.models)) throw new Error(`gateway provider ${providerID}: provider.models must be an object`)
  if (detail.auth_type !== undefined && !isNonEmptyString(detail.auth_type)) {
    throw new Error(`gateway provider ${providerID}: auth_type is invalid`)
  }
  const oc2 = detail.oc2
  if (!isObject(oc2)) throw new Error(`gateway provider ${providerID}: missing oc2 metadata`)
  if (oc2.config_version !== 2) throw new Error(`gateway provider ${providerID}: oc2.config_version must be 2`)
  if (oc2.plugin_id !== PLUGIN_ID) throw new Error(`gateway provider ${providerID}: oc2.plugin_id must be ${PLUGIN_ID}`)
  if (!isObject(oc2.plugin_entry) || oc2.plugin_entry.package !== PLUGIN_PACKAGE) {
    throw new Error(`gateway provider ${providerID}: oc2.plugin_entry.package must be ${PLUGIN_PACKAGE}`)
  }
  if (!isObject(oc2.plugin_entry.options)) {
    throw new Error(`gateway provider ${providerID}: oc2.plugin_entry.options is required`)
  }
  if (oc2.plugin_entry.options.provider !== providerID) {
    throw new Error(`gateway provider ${providerID}: oc2.plugin_entry.options.provider mismatch`)
  }
  try {
    validateGateway(oc2.plugin_entry.options.gateway)
  } catch (error) {
    throw new Error(`gateway provider ${providerID}: oc2.plugin_entry.options.gateway invalid: ${error instanceof Error ? error.message : String(error)}`)
  }
  const authMethods = validateAuthMethods(detail.auth_methods, providerID)
  return { detail, authMethods }
}

export async function fetchProviderDetail(gateway, providerID, fetchImpl = fetch) {
  const url = `${gateway}/gateway/providers/${encodeURIComponent(providerID)}/opencode`
  const { body } = await requestJSON(url, { method: "GET", headers: { Accept: "application/json" } }, fetchImpl, `gateway provider ${providerID}`)
  return validateProviderDetail(body, providerID)
}

function readConfig(configPath) {
  if (!existsSync(configPath)) return {}
  let parsed
  try {
    parsed = JSON.parse(stripJsonc(readFileSync(configPath, "utf8")))
  } catch (error) {
    throw new Error(`invalid OC2 config ${configPath}: ${error instanceof Error ? error.message : String(error)}`)
  }
  if (!isObject(parsed)) throw new Error(`OC2 config ${configPath} must contain a JSON object`)
  return parsed
}

function writeConfig(configPath, next) {
  const dir = dirname(configPath)
  mkdirSync(dir, { recursive: true, mode: 0o700 })
  chmodSync(dir, 0o700)
  if (existsSync(configPath)) copyFileSync(configPath, `${configPath}.bak`)
  const temp = `${configPath}.${process.pid}.tmp`
  writeFileSync(temp, `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 })
  renameSync(temp, configPath)
}

/** Drops every config entry that points at the installed gateway auth plugin. */
export function removePluginEntries(oc2Home) {
  const configPath = join(resolveOc2Home(oc2Home), "config", "opencode", "opencode.jsonc")
  const config = readConfig(configPath)
  if (!Array.isArray(config.plugins)) return 0
  const installed = join("config", "opencode", "plugins", "gateway-auth")
  const plugins = config.plugins.filter((entry) => !(isObject(entry) && String(entry.package).endsWith(installed)))
  const removed = config.plugins.length - plugins.length
  if (removed > 0) writeConfig(configPath, { ...config, plugins })
  return removed
}

export async function generateSetup({
  providerID,
  all = false,
  gateway,
  configPath,
  pluginPackage,
  oc2Home,
  explicitConfig = false,
  sync = false,
  fetchImpl = fetch,
}) {
  const base = validateGateway(gateway ?? process.env.WORKSPACE_GATEWAY_URL ?? "http://localhost:9080")
  const home = resolveOc2Home(oc2Home)
  const target = resolve(configPath ?? join(home, "config", "opencode", "opencode.jsonc"))
  assertConfigAllowed(home, target)
  if (!explicitConfig) assertNoConflictingSiblings(target)
  if (sync) await syncGateway(base, fetchImpl)
  let ids
  if (all) {
    ids = await listProviders(base, fetchImpl)
  } else {
    if (!isNonEmptyString(providerID)) throw new Error("provider ID is required unless --all is set")
    ids = [providerID]
  }
  let config = readConfig(target)
  const fetchedProviders = []
  for (const id of ids) {
    try {
      fetchedProviders.push({ id, ...(await fetchProviderDetail(base, id, fetchImpl)) })
    } catch (error) {
      throw new Error(`OC2 config generation failed for provider ${id}: ${error instanceof Error ? error.message : String(error)}`)
    }
  }
  const needsPlugin = fetchedProviders.some((item) => item.authMethods.length > 0)
  const pluginPath = needsPlugin ? resolvePluginDir(pluginPackage, home) : null
  const providers = []
  for (const item of fetchedProviders) {
    const pluginEntry = item.authMethods.length > 0
      ? {
          package: pluginPath,
          options: { ...item.detail.oc2.plugin_entry.options },
        }
      : null
    config = mergeProviderConfig(config, item.id, item.detail.provider, pluginEntry)
    providers.push({ provider: item.id, authMethods: item.authMethods })
  }
  try {
    writeConfig(target, config)
  } catch (error) {
    throw new Error(`OC2 config write failed for ${target}: ${error instanceof Error ? error.message : String(error)}`)
  }
  return {
    gateway: base,
    configPath: target,
    pluginPath,
    providers,
    config,
  }
}

export async function generate({
  providerID,
  gateway,
  configPath,
  pluginPackage,
  oc2Home,
  explicitConfig = true,
  sync = false,
  fetchImpl = fetch,
}) {
  const result = await generateSetup({
    providerID,
    gateway,
    configPath,
    pluginPackage,
    oc2Home,
    explicitConfig,
    sync,
    fetchImpl,
  })
  return {
    authMethods: result.providers[0]?.authMethods ?? [],
    config: result.config,
  }
}

async function main() {
  let args
  try {
    args = parseArgs(process.argv.slice(2))
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`)
    return 2
  }
  if (args.help) {
    process.stdout.write(
      "usage: oc2-provider-config.mjs (--provider-id ID | --all) [--gateway URL] [--oc2-home PATH] [--config-file PATH] [--plugin-package PATH] [--sync]\n",
    )
    return 0
  }
  if (args["remove-plugin"]) {
    process.stdout.write(`removed plugin entries: ${removePluginEntries(args["oc2-home"])}\n`)
    return 0
  }
  const all = args.all === true
  const providerID = args["provider-id"]
  if (all && providerID) {
    process.stderr.write("options --all and --provider-id are mutually exclusive\n")
    return 2
  }
  if (!all && !providerID) {
    process.stderr.write("usage: oc2-provider-config.mjs (--provider-id ID | --all) [options]\n")
    return 2
  }
  const configArg = args["config-file"] ?? args.config
  try {
    const result = await generateSetup({
      providerID,
      all,
      gateway: args.gateway ?? process.env.WORKSPACE_GATEWAY_URL ?? "http://localhost:9080",
      oc2Home: args["oc2-home"],
      configPath: configArg,
      pluginPackage: args["plugin-package"],
      explicitConfig: configArg !== undefined,
      sync: args.sync === true,
    })
    const authMethods = {}
    for (const item of result.providers) {
      authMethods[item.provider] = item.authMethods.map((method) => method.id)
    }
    process.stdout.write(
      `${JSON.stringify(
        {
          providers: result.providers.map((item) => item.provider),
          config: result.configPath,
          plugin: result.pluginPath,
          authMethods,
        },
        null,
        2,
      )}\n`,
    )
    return 0
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`)
    return 1
  }
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(new URL(import.meta.url).pathname)) {
  main().then((code) => {
    process.exitCode = code
  })
}
