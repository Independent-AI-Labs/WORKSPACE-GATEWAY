import test from "node:test"
import assert from "node:assert/strict"
import {
  anthropicMessagePath,
  normalizeBases,
  oauthCredential,
  selectEngine,
} from "../dist/gateway.js"
import { grokDeviceRegistration, importedOAuthRegistration, methodRegistration, validateAuthMethods } from "../dist/index.js"

test("selectEngine maps client_oauth metadata", () => {
  assert.equal(selectEngine({ id: "a", flow: "device_authorization", route: "/d" }), "gateway")
  assert.equal(selectEngine({ id: "a", flow: "client_oauth", route: "/a" }), "anthropic")
  assert.equal(selectEngine({ id: "a", flow: "client_oauth", engine: "grok" }), "grok")
  assert.throws(() => selectEngine({ id: "a", flow: "client_oauth", engine: "other" }), /unsupported engine/)
  assert.throws(() => selectEngine({ id: "a", flow: "device_authorization", route: "/d", engine: "grok" }), /non-client_oauth/)
})

test("anthropicMessagePath appends beta to prefixed messages route", () => {
  assert.equal(anthropicMessagePath("/gateway/anthropic/v1/messages"), "/gateway/anthropic/v1/messages?beta=true")
  assert.equal(anthropicMessagePath("/gateway/anthropic/v1/models"), "/gateway/anthropic/v1/models")
})

test("oauthCredential requires access token", () => {
  const credential = oauthCredential("device", { access_token: "tok", refresh_token: "ref", expires_in: 60 }, 1000)
  assert.equal(credential.type, "oauth")
  assert.equal(credential.access, "tok")
  assert.equal(credential.expires, 61000)
  assert.throws(() => oauthCredential("device", {}), /access_token/)
})

test("normalizeBases requires provider", () => {
  assert.deepEqual(normalizeBases({ provider: "p", gateway: "http://gw/" }), { provider: "p", gateway: "http://gw" })
  assert.throws(() => normalizeBases({}), /provider/)
  assert.throws(() => normalizeBases({ provider: "p", gateway: "ftp://gw" }), /http or https/)
})

test("validateAuthMethods accepts route-less client_oauth and rejects invalid methods", () => {
  const methods = validateAuthMethods("p", [{ id: "claude", flow: "client_oauth" }])
  assert.equal(methods.length, 1)
  assert.throws(() => validateAuthMethods("p", []), /no auth methods/)
  assert.throws(() => validateAuthMethods("p", [{ id: "gw", flow: "device_authorization" }]), /no gateway route/)
  assert.throws(() => validateAuthMethods("p", [{ id: "x", flow: "client_oauth", engine: "other" }]), /unsupported engine/)
  assert.throws(() => validateAuthMethods("p", [{ id: "x", flow: "unknown" }]), /unsupported flow/)
})

test("methodRegistration selects anthropic and grok client engines", () => {
  const options = { provider: "p", gateway: "http://gw" }
  const anthropic = methodRegistration(options, { id: "claude", flow: "client_oauth", route: "" })
  assert.equal(anthropic.integrationID, "p")
  assert.equal(typeof anthropic.authorize, "function")
  assert.equal(typeof anthropic.refresh, "function")
  const grok = methodRegistration(options, { id: "grok", flow: "client_oauth", route: "", engine: "grok" })
  assert.equal(typeof grok.authorize, "function")
  assert.equal(typeof grok.refresh, "function")
  const device = grokDeviceRegistration(options, { id: "grok", flow: "client_oauth", route: "", engine: "grok" })
  assert.equal(device.method.id, "grok-device")
  const gatewayDevice = methodRegistration(options, { id: "gw", flow: "device_authorization", route: "/gw" })
  assert.equal(typeof gatewayDevice.authorize, "function")
  assert.equal(typeof gatewayDevice.refresh, "function")
  const imported = importedOAuthRegistration(options, { id: "claude", flow: "client_oauth" })
  assert.equal(imported.method.id, "oauth")
  assert.equal(typeof imported.refresh, "function")
  const same = importedOAuthRegistration(options, { id: "oauth", flow: "client_oauth" })
  assert.equal(same, undefined)
  const gatewayImported = importedOAuthRegistration(options, { id: "gw", flow: "device_authorization", route: "/gw" })
  assert.equal(gatewayImported, undefined)
})

function replaceFetch(t, handler) {
  const original = globalThis.fetch
  globalThis.fetch = handler
  t.after(() => {
    globalThis.fetch = original
  })
}

const GATEWAY_OPTIONS = { provider: "p", gateway: "http://gw" }

test("gateway refresh keeps the issued token and extends the expiry", async () => {
  const { refresh } = methodRegistration(GATEWAY_OPTIONS, { id: "gw", flow: "device_authorization", route: "/gw" })
  const renewed = await refresh({ type: "oauth", methodID: "gw", access: "issued", refresh: "", expires: 1 })
  assert.equal(renewed.access, "issued")
  assert.ok(renewed.expires > Date.now())
})

test("device sign-in reports the gateway's reason when a poll fails", async (t) => {
  replaceFetch(t, async (url) =>
    String(url).endsWith("/poll")
      ? Response.json({ error: "token exchange failed" }, { status: 502 })
      : Response.json({ device_code: "d", verification_uri: "http://verify" }),
  )
  const { authorize } = methodRegistration(GATEWAY_OPTIONS, { id: "gw", flow: "device_authorization", route: "/gw" })
  const started = await authorize()
  await assert.rejects(started.callback, /HTTP 502 .*token exchange failed/)
})

test("browser sign-in frees the callback port when it cannot start", async (t) => {
  replaceFetch(t, async () => Response.json({ error: "store down" }, { status: 503 }))
  const { authorize } = methodRegistration(GATEWAY_OPTIONS, { id: "gw", flow: "authorization_code_pkce", route: "/gw" })
  await assert.rejects(authorize(), /store down/)
  await assert.rejects(authorize(), /store down/)
})
