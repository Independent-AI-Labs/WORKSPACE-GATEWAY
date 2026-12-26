export function gatewayUrl(options, path) {
    let gateway = options.gateway;
    if (!gateway)
        gateway = process.env.WORKSPACE_GATEWAY_URL;
    if (!gateway)
        gateway = "http://localhost:9080";
    return `${gateway.replace(/\/$/, "")}${path}`;
}
export async function gatewayRequest(options, path, init, acceptedStatuses = []) {
    const headers = new Headers(init.headers);
    headers.set("Accept", "application/json");
    headers.set("Content-Type", "application/json");
    const response = await fetch(gatewayUrl(options, path), { ...init, headers });
    const body = (await response.json().catch(() => ({})));
    if (!response.ok && !acceptedStatuses.includes(response.status)) {
        const reason = body?.error;
        const detail = typeof reason === "string" ? `: ${reason}` : "";
        throw new Error(`Workspace gateway OAuth request failed: HTTP ${response.status} ${path}${detail}`);
    }
    return body;
}
export function oauthCredential(methodID, token, now = Date.now()) {
    if (!token.access_token)
        throw new Error("gateway token response has no access_token");
    return {
        type: "oauth",
        methodID: methodID,
        access: token.access_token,
        refresh: token.refresh_token ?? "",
        expires: now + (token.expires_in ?? 3600) * 1000,
    };
}
export function selectEngine(method) {
    if (method.flow !== "client_oauth") {
        if (method.engine !== undefined)
            throw new Error(`auth method ${method.id} has engine on non-client_oauth flow`);
        return "gateway";
    }
    if (method.engine === undefined)
        return "anthropic";
    if (method.engine === "grok")
        return "grok";
    throw new Error(`auth method ${method.id} has unsupported engine ${method.engine}`);
}
export function anthropicMessagePath(path) {
    if (!path.endsWith("/v1/messages"))
        return path;
    const url = new URL(path, "http://localhost");
    url.searchParams.set("beta", "true");
    return `${url.pathname}${url.search}`;
}
export function normalizeBases(options) {
    if (!options.provider)
        throw new Error("workspace-gateway-oc2-auth requires a provider option");
    const gateway = (options.gateway ?? process.env.WORKSPACE_GATEWAY_URL ?? "http://localhost:9080").replace(/\/+$/, "");
    let url;
    try {
        url = new URL(gateway);
    }
    catch {
        throw new Error(`workspace-gateway-oc2-auth invalid gateway URL: ${gateway}`);
    }
    if (url.protocol !== "http:" && url.protocol !== "https:") {
        throw new Error(`workspace-gateway-oc2-auth gateway must use http or https: ${gateway}`);
    }
    return { provider: options.provider, gateway };
}
export async function fetchProviderDetail(options) {
    const { provider } = normalizeBases(options);
    const detail = await gatewayRequest(options, `/gateway/providers/${provider}/opencode`, { method: "GET" });
    if (typeof detail !== "object" || detail === null || Array.isArray(detail)) {
        throw new Error(`provider ${provider} returned invalid metadata`);
    }
    if (detail.provider_id !== undefined && detail.provider_id !== provider) {
        throw new Error(`provider ${provider} metadata provider_id mismatch`);
    }
    if (detail.auth_methods !== undefined && !Array.isArray(detail.auth_methods)) {
        throw new Error(`provider ${provider} auth_methods must be an array`);
    }
    return detail;
}
