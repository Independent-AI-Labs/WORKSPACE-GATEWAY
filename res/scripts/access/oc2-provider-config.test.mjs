import test from "node:test"
import assert from "node:assert/strict"
import { createServer } from "node:http"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { generate, generateSetup, mergeProviderConfig, removePluginEntries } from "./oc2-provider-config.mjs"

function makePlugin(root) {
  const dir = join(root, "plugin")
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "index.js"), "export default {}\n")
  return dir
}

function detail(id, overrides = {}) {
  return {
    provider_id: id,
    provider: {
      name: `Provider ${id}`,
      npm: "@ai-sdk/openai-compatible",
      options: { baseURL: `http://127.0.0.1:9080/${id}`, headers: {} },
      models: { m: { name: "M" } },
    },
    auth_type: "oauth",
    auth_methods: [{ id: "device", flow: "device_authorization", label: "Device", route: `/${id}/auth` }],
    oc2: {
      config_version: 2,
      plugin_id: "workspace-gateway-oc2-auth",
      plugin_entry: {
        package: "workspace-gateway-oc2-auth",
        options: { provider: id, gateway: "http://127.0.0.1:9080" },
      },
    },
    ...overrides,
  }
}

async function withServer(handler, fn) {
  const server = createServer(handler)
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  const address = server.address()
  const gateway = `http://127.0.0.1:${address.port}`
  try {
    return await fn(gateway)
  } finally {
    await new Promise((resolve) => server.close(resolve))
  }
}

function json(res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json" })
  res.end(JSON.stringify(body))
}

test("mergeProviderConfig preserves unrelated fields and replaces provider plugin", () => {
  const existing = {
    instructions: ["./x.md"],
    provider: { other: { name: "Other" }, keep: { name: "Keep" } },
    plugins: [
      { package: "pkg-a", options: { provider: "other" } },
      { package: "old", options: { provider: "p" } },
    ],
  }
  const merged = mergeProviderConfig(existing, "p", { name: "P" }, { package: "new", options: { provider: "p" } })
  assert.deepEqual(merged.instructions, ["./x.md"])
  assert.equal(merged.provider.keep.name, "Keep")
  assert.equal(merged.provider.p.name, "P")
  assert.equal(merged.plugins.filter((item) => item.options?.provider === "p").length, 1)
  assert.equal(merged.plugins.some((item) => item.package === "pkg-a"), true)
})

test("generate writes V2 plugins and provider blocks", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const plugin = makePlugin(dir)
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers/demo/opencode") {
          const body = detail("demo")
          body.provider.options.baseURL = "http://127.0.0.1:9080/demo"
          body.auth_methods[0].route = "/demo/auth"
          json(res, 200, body)
          return
        }
        res.writeHead(404).end("missing")
      },
      async (gateway) => {
        const result = await generate({
          providerID: "demo",
          gateway,
          configPath,
          pluginPackage: plugin,
          oc2Home,
        })
        assert.equal(result.authMethods.length, 1)
        assert.equal(result.authMethods[0].id, "device")
        const written = JSON.parse(readFileSync(configPath, "utf8"))
        assert.equal(written.provider.demo.name, "Provider demo")
        assert.equal(written.plugins[0].package, plugin)
        assert.equal(written.plugins[0].options.provider, "demo")
        assert.equal(written.plugins[0].options.gateway, "http://127.0.0.1:9080")
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("generate rejects invalid oc2 metadata without changing config", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const plugin = makePlugin(dir)
  mkdirSync(join(oc2Home, "config", "opencode"), { recursive: true })
  writeFileSync(configPath, '{"keep":true}\n')
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers/demo/opencode") {
          const body = detail("demo")
          body.oc2.config_version = 1
          json(res, 200, body)
          return
        }
        json(res, 404, { error: "not found" })
      },
      async (gateway) => {
        await assert.rejects(
          () => generate({ providerID: "demo", gateway, configPath, pluginPackage: plugin, oc2Home }),
          /config_version must be 2/,
        )
        assert.equal(readFileSync(configPath, "utf8"), '{"keep":true}\n')
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("generate accepts route-less client_oauth and rejects route-less gateway flow", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const plugin = makePlugin(dir)
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers/claude/opencode") {
          const body = detail("claude", {
            auth_type: "passthrough",
            auth_methods: [{ id: "claude-oauth", flow: "client_oauth", label: "Claude" }],
          })
          json(res, 200, body)
          return
        }
        if (req.url === "/gateway/providers/device/opencode") {
          const body = detail("device")
          body.auth_methods = [{ id: "device", flow: "device_authorization" }]
          json(res, 200, body)
          return
        }
        json(res, 404, { error: "not found" })
      },
      async (gateway) => {
        const result = await generate({ providerID: "claude", gateway, configPath, pluginPackage: plugin, oc2Home })
        assert.equal(result.authMethods[0].flow, "client_oauth")
        assert.equal(result.authMethods[0].route, undefined)
        await assert.rejects(
          () => generate({ providerID: "device", gateway, configPath, pluginPackage: plugin, oc2Home }),
          /requires route/,
        )
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("generateSetup syncs and installs sorted --all providers", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const plugin = makePlugin(dir)
  mkdirSync(join(oc2Home, "config", "opencode"), { recursive: true })
  writeFileSync(configPath, '{"instructions":["./x.md"],"plugins":[{"package":"other","options":{"provider":"other"}}]}\n')
  let syncCalls = 0
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers/sync" && req.method === "POST") {
          syncCalls += 1
          json(res, 202, { ok: true, status: "sync already in progress" })
          return
        }
        if (req.url === "/gateway/providers") {
          json(res, 200, [
            { id: "beta", name: "Beta", auth_type: "none" },
            { id: "alpha", name: "Alpha", auth_type: "none" },
          ])
          return
        }
        if (req.url === "/gateway/providers/alpha/opencode") {
          json(res, 200, detail("alpha", { auth_type: "api_key", auth_methods: [] }))
          return
        }
        if (req.url === "/gateway/providers/beta/opencode") {
          json(res, 200, detail("beta", { auth_type: "none", auth_methods: [] }))
          return
        }
        json(res, 404, { error: "not found" })
      },
      async (gateway) => {
        const result = await generateSetup({
          all: true,
          sync: true,
          gateway,
          oc2Home,
          pluginPackage: plugin,
        })
        assert.equal(syncCalls, 1)
        assert.deepEqual(result.providers.map((item) => item.provider), ["alpha", "beta"])
        const written = JSON.parse(readFileSync(configPath, "utf8"))
        assert.deepEqual(written.instructions, ["./x.md"])
        assert.equal(written.provider.alpha.name, "Provider alpha")
        assert.equal(written.provider.beta.name, "Provider beta")
        assert.equal(written.plugins.length, 1)
        assert.equal(written.plugins[0].package, "other")
        assert.equal(existsSync(`${configPath}.bak`), true)
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("generateSetup rejects conflicting sibling config unless explicit", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const sibling = join(oc2Home, "config", "opencode", "opencode.json")
  const plugin = makePlugin(dir)
  mkdirSync(join(oc2Home, "config", "opencode"), { recursive: true })
  writeFileSync(sibling, '{"provider":{"stale":{}}}\n')
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers/demo/opencode") {
          json(res, 200, detail("demo"))
          return
        }
        json(res, 404, { error: "not found" })
      },
      async (gateway) => {
        await assert.rejects(
          () => generateSetup({ providerID: "demo", gateway, oc2Home, pluginPackage: plugin }),
          /non-empty sibling config/,
        )
        assert.equal(existsSync(configPath), false)
        await generateSetup({
          providerID: "demo",
          gateway,
          oc2Home,
          configPath,
          pluginPackage: plugin,
          explicitConfig: true,
        })
        assert.equal(existsSync(configPath), true)
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("removePluginEntries drops only gateway auth plugin entries", () => {
  const oc2Home = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const dir = join(oc2Home, "config", "opencode")
  const configPath = join(dir, "opencode.jsonc")
  const other = { package: "other", options: { provider: "p" } }
  const config = { keep: true, plugins: ["plain", other, { package: join(dir, "plugins", "gateway-auth"), options: { provider: "p" } }] }
  try {
    assert.equal(removePluginEntries(oc2Home), 0)
    assert.equal(existsSync(configPath), false)
    mkdirSync(dir, { recursive: true })
    writeFileSync(configPath, JSON.stringify(config))
    assert.equal(removePluginEntries(oc2Home), 1)
    assert.deepEqual(JSON.parse(readFileSync(configPath, "utf8")), { keep: true, plugins: ["plain", other] })
  } finally {
    rmSync(oc2Home, { recursive: true, force: true })
  }
})

test("generateSetup rejects targets outside OC2_HOME", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const outside = join(dir, "outside-opencode.jsonc")
  const plugin = makePlugin(dir)
  try {
    await assert.rejects(
      () =>
        generateSetup({
          providerID: "demo",
          gateway: "http://127.0.0.1:1",
          configPath: outside,
          oc2Home,
          pluginPackage: plugin,
          explicitConfig: true,
        }),
      /must stay under OC2_HOME/,
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("generateSetup leaves existing config unchanged when one --all provider fails", async () => {
  const dir = mkdtempSync(join(tmpdir(), "oc2-provider-"))
  const oc2Home = join(dir, "oc2")
  const configPath = join(oc2Home, "config", "opencode", "opencode.jsonc")
  const plugin = makePlugin(dir)
  mkdirSync(join(oc2Home, "config", "opencode"), { recursive: true })
  writeFileSync(configPath, '{"keep":true}\n')
  try {
    await withServer(
      (req, res) => {
        if (req.url === "/gateway/providers") {
          json(res, 200, [{ id: "alpha" }, { id: "beta" }])
          return
        }
        if (req.url === "/gateway/providers/alpha/opencode") {
          json(res, 200, detail("alpha"))
          return
        }
        if (req.url === "/gateway/providers/beta/opencode") {
          json(res, 500, { error: "failed" })
          return
        }
        json(res, 404, { error: "not found" })
      },
      async (gateway) => {
        await assert.rejects(
          () => generateSetup({ all: true, gateway, oc2Home, pluginPackage: plugin }),
          /provider beta/,
        )
        assert.equal(readFileSync(configPath, "utf8"), '{"keep":true}\n')
      },
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
