import { createServer } from "node:http";
import { Plugin } from "@opencode/plugin";
import { anthropicAuthorizeUrl, exchangeAnthropicCode, refreshAnthropicToken, restoreAnthropicResponse, rewriteAnthropicRequest, } from "./anthropic.js";
import { buildGrokAuthorizeUrl, exchangeGrokCode, generatePkce, generateState, GROK_OAUTH_PORT, GROK_REDIRECT_PATH, pollGrokDeviceToken, refreshGrokToken, requestGrokDeviceCode, rewriteGrokRequest, } from "./grok.js";
import { fetchProviderDetail, gatewayRequest, normalizeBases, oauthCredential, selectEngine, } from "./gateway.js";
const CALLBACK_PORT = 1455;
const CALLBACK_URI = `http://localhost:${CALLBACK_PORT}/auth/callback`;
const CALLBACK_TIMEOUT_MS = 600_000;
const GATEWAY_CREDENTIAL_TTL_MS = 3_600_000;
function callbackServer(port, path) {
    let timer;
    let resolveCallback;
    const callback = new Promise((resolve, reject) => {
        resolveCallback = resolve;
        timer = setTimeout(() => reject(new Error("browser authorization timed out")), CALLBACK_TIMEOUT_MS);
    });
    const server = createServer((request, response) => {
        const url = new URL(request.url ?? "/", `http://localhost:${port}`);
        if (url.pathname !== path) {
            response.writeHead(404).end("Not found");
            return;
        }
        const value = {
            code: url.searchParams.get("code") ?? undefined,
            state: url.searchParams.get("state") ?? undefined,
            error: url.searchParams.get("error") ?? undefined,
        };
        resolveCallback?.(value);
        response.writeHead(value.error ? 400 : 200, { "Content-Type": "text/plain" });
        response.end(value.error ? value.error : "Authentication received. You may close this tab.");
    });
    const ready = new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, "127.0.0.1", resolve);
    });
    return {
        callback,
        ready,
        close() {
            clearTimeout(timer);
            server.close();
        },
    };
}
function requireRoute(method) {
    if (!method.route)
        throw new Error(`auth method ${method.id} has no gateway route`);
    return method.route;
}
function deviceAuthorize(options, method) {
    return async () => {
        const route = requireRoute(method);
        const started = await gatewayRequest(options, `${route}/device`, { method: "POST" });
        const intervalSeconds = Math.max(started.interval ?? 5, 1);
        const expiresInSeconds = started.expires_in ?? 900;
        const deadline = Date.now() + expiresInSeconds * 1000;
        let url = "";
        if (started.verification_uri_complete)
            url = started.verification_uri_complete;
        else if (started.verification_uri)
            url = started.verification_uri;
        const callback = (async () => {
            while (Date.now() < deadline) {
                const result = await gatewayRequest(options, `${route}/device/poll`, { method: "POST", body: JSON.stringify({ device_code: started.device_code }) }, [202]);
                if (result.access_token)
                    return oauthCredential(method.id, result);
                const error = result.error_code ?? result.error;
                if (error !== "authorization_pending" && error !== "slow_down")
                    throw new Error(`device authorization failed: ${error}`);
                await new Promise((resolve) => setTimeout(resolve, (error === "slow_down" ? intervalSeconds + 5 : intervalSeconds) * 1000));
            }
            throw new Error("device authorization timed out");
        })();
        return { url, instructions: "Complete authorization in your browser.", mode: "auto", callback };
    };
}
function browserAuthorize(options, method) {
    return async () => {
        const route = requireRoute(method);
        const callback = callbackServer(CALLBACK_PORT, "/auth/callback");
        let started;
        try {
            await callback.ready;
            started = await gatewayRequest(options, `${route}/browser`, {
                method: "POST",
                body: JSON.stringify({ redirect_uri: CALLBACK_URI }),
            });
        }
        catch (error) {
            callback.close();
            throw error;
        }
        const settled = (async () => {
            try {
                const value = await callback.callback;
                if (value.error || !value.code || value.state !== started.state)
                    throw new Error("browser authorization failed");
                const token = await gatewayRequest(options, `${route}/browser/callback`, {
                    method: "POST",
                    body: JSON.stringify({ code: value.code, state: value.state, redirect_uri: CALLBACK_URI }),
                });
                return oauthCredential(method.id, token);
            }
            finally {
                callback.close();
            }
        })();
        return {
            url: started.authorization_url,
            instructions: "Complete authorization in your browser.",
            mode: "auto",
            callback: settled,
        };
    };
}
function anthropicAuthorize(method) {
    return async () => {
        const started = await anthropicAuthorizeUrl("max");
        return {
            url: started.url,
            instructions: "Paste the authorization code here:",
            mode: "code",
            callback: async (code) => {
                const tokens = await exchangeAnthropicCode(code, started.verifier, started.state, started.redirectUri);
                return oauthCredential(method.id, tokens);
            },
        };
    };
}
function grokBrowserAuthorize(method) {
    return async () => {
        const callback = callbackServer(GROK_OAUTH_PORT, GROK_REDIRECT_PATH);
        try {
            await callback.ready;
        }
        catch (error) {
            callback.close();
            throw error;
        }
        const pkce = await generatePkce();
        const state = generateState();
        const nonce = generateState();
        const url = buildGrokAuthorizeUrl(pkce, state, nonce);
        const settled = (async () => {
            try {
                const value = await callback.callback;
                if (value.error || !value.code || value.state !== state)
                    throw new Error("xAI authorization failed");
                const tokens = await exchangeGrokCode(value.code, pkce.verifier);
                return oauthCredential(method.id, tokens);
            }
            finally {
                callback.close();
            }
        })();
        return {
            url,
            instructions: "Complete authorization in your browser.",
            mode: "auto",
            callback: settled,
        };
    };
}
function grokDeviceAuthorize(method) {
    return async () => {
        const device = await requestGrokDeviceCode();
        const url = device.verification_uri_complete ?? device.verification_uri;
        return {
            url,
            instructions: `Open ${device.verification_uri} on any device and enter code: ${device.user_code}`,
            mode: "auto",
            callback: pollGrokDeviceToken(device).then((tokens) => oauthCredential(method.id, tokens)),
        };
    };
}
function refreshFor(method) {
    const engine = selectEngine(method);
    if (engine === "anthropic") {
        return async (credential) => {
            const tokens = await refreshAnthropicToken(credential.refresh);
            return {
                ...credential,
                type: "oauth",
                access: tokens.access_token ?? credential.access,
                refresh: tokens.refresh_token ?? credential.refresh,
                expires: Date.now() + (tokens.expires_in ?? 3600) * 1000,
            };
        };
    }
    if (engine === "grok") {
        return async (credential) => {
            const tokens = await refreshGrokToken(credential.refresh);
            return {
                ...credential,
                type: "oauth",
                access: tokens.access_token ?? credential.access,
                refresh: tokens.refresh_token ?? credential.refresh,
                expires: Date.now() + (tokens.expires_in ?? 3600) * 1000,
            };
        };
    }
    // The gateway finds the session by the token it first issued and refreshes the
    // upstream token itself. The client keeps that token and only extends its expiry.
    return async (credential) => ({
        ...credential,
        expires: Date.now() + GATEWAY_CREDENTIAL_TTL_MS,
    });
}
export function validateAuthMethods(provider, methods) {
    if (methods.length === 0)
        throw new Error(`provider ${provider} advertises no auth methods`);
    for (const method of methods) {
        if (!method || typeof method.id !== "string" || method.id.length === 0) {
            throw new Error(`provider ${provider} has an auth method without id`);
        }
        if (method.flow !== "client_oauth" && method.flow !== "device_authorization" && method.flow !== "authorization_code_pkce") {
            throw new Error(`auth method ${method.id} has unsupported flow ${method.flow}`);
        }
        const engine = selectEngine(method);
        if (engine === "gateway" && !method.route) {
            throw new Error(`auth method ${method.id} has no gateway route`);
        }
    }
    return methods;
}
export function methodRegistration(options, method) {
    const engine = selectEngine(method);
    const integrationID = normalizeBases(options).provider;
    const base = { integrationID, method: { id: method.id, type: "oauth", label: method.id } };
    const refresh = refreshFor(method);
    if (engine === "gateway" && method.flow === "device_authorization") {
        return { ...base, authorize: deviceAuthorize(options, method), refresh };
    }
    if (engine === "anthropic") {
        return { ...base, authorize: anthropicAuthorize(method), refresh };
    }
    if (engine === "grok") {
        return { ...base, authorize: grokBrowserAuthorize(method), refresh };
    }
    return { ...base, authorize: browserAuthorize(options, method), refresh };
}
export function grokDeviceRegistration(options, method) {
    return {
        integrationID: normalizeBases(options).provider,
        method: { id: `${method.id}-device`, type: "oauth", label: `${method.id} (headless)` },
        authorize: grokDeviceAuthorize(method),
        refresh: refreshFor(method),
    };
}
/** Serves OAuth records imported from OpenCode 1.x, which carry the method ID "oauth". */
export function importedOAuthRegistration(options, method) {
    if (selectEngine(method) === "gateway" || method.id === "oauth")
        return undefined;
    const registration = methodRegistration(options, method);
    return { ...registration, method: { ...registration.method, id: "oauth", label: "oauth" } };
}
export default Plugin.define({
    id: "workspace-gateway-oc2-auth",
    async setup(ctx) {
        const options = ctx.options;
        const { provider } = normalizeBases(options);
        const detail = await fetchProviderDetail(options);
        const methods = validateAuthMethods(provider, detail.auth_methods ?? []);
        const registrations = [];
        registrations.push(await ctx.integration.transform((editor) => {
            for (const method of methods) {
                editor.method.update(methodRegistration(options, method));
                const imported = importedOAuthRegistration(options, method);
                if (imported) {
                    editor.method.update(imported);
                }
                if (selectEngine(method) === "grok") {
                    editor.method.update(grokDeviceRegistration(options, method));
                }
            }
        }));
        const engineMethods = methods.filter((method) => selectEngine(method) !== "gateway");
        if (engineMethods.length > 0) {
            registrations.push(await ctx.session.hook("http.request", async (input) => {
                if (input.model.providerID !== provider)
                    return;
                const active = await ctx.integration.connection.active(provider);
                if (!active || active.type !== "credential")
                    return;
                const credential = await ctx.integration.connection.resolve(active);
                if (!credential || credential.type !== "oauth")
                    return;
                const method = engineMethods.find((item) => item.id === credential.methodID) ?? engineMethods[0];
                const engine = selectEngine(method);
                if (engine === "anthropic") {
                    const rewritten = await rewriteAnthropicRequest(input.request, credential.access);
                    input.request = rewritten;
                }
                else if (engine === "grok") {
                    const rewritten = await rewriteGrokRequest(input.request, credential.access);
                    input.request = rewritten;
                }
            }));
        }
        if (engineMethods.some((method) => selectEngine(method) === "anthropic")) {
            registrations.push(await ctx.session.hook("http.response", async (input) => {
                if (input.model.providerID !== provider)
                    return;
                const restored = await restoreAnthropicResponse(input.response);
                input.response = restored;
            }));
        }
        return async () => {
            for (const registration of registrations) {
                await registration.dispose();
            }
        };
    },
});
