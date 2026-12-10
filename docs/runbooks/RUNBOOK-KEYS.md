# RUNBOOK-KEYS: Gateway Virtual Key and Upstream Pool Lifecycle

**Date:** 2026-07-17
**Status:** Active
**Type:** Runbook

---

## Purpose

Issue, list, and revoke virtual gateway keys (`vgw-*`), and manage named
upstream key pools, used on the federated routes. Keys are stored in OpenBao
KV v2 at `secret/data/gateway/keys/<key_id>` and resolved at request time by
the `key-resolver` plugin (cached in the `key_cache` shared dict). Upstream
pools are stored at `secret/data/gateway/upstream-pools/<pool>` and provide
automatic key rotation on quota/rate-limit exhaustion. Architecture and KV
record schema: [KEY-MANAGEMENT](../architecture/KEY-MANAGEMENT.md).

## Prerequisites

- Stack running, OpenBao reachable. OpenBao publishes no host port
  (REQ-SECURITY-HARDENING FR-6.2); the key scripts exec into the container
  by default (`gw-openbao`, loopback `:8200` inside).
- `OPENBAO_TOKEN` set in repo-root `.env` (all scripts source `.env`
  automatically; `ENV_FILE` env var overrides the path).
- `curl` and `jq` installed.
- Environment variables honored by all four scripts:
  - `OPENBAO_ADDR` (default: exec into `gw-openbao`; set only for a remote
    OpenBao with a published endpoint)
  - `OPENBAO_TOKEN` (required; the scripts exit if it is unset)
  - `ENV_FILE` (default `<repo>/.env`)

The unified dispatcher `make key ARGS='...'` wraps all four scripts plus
`show` and `map`; see sections 5 and 6.

## Procedures

### 1. Issue a key

Script: [`res/scripts/access/issue-key.sh`](../../res/scripts/access/issue-key.sh).
Make target: `make issue-key`.

```bash
bash res/scripts/access/issue-key.sh \
  --key-id vgw-alice-01 \
  --tenant acme \
  --user alice \
  --rate-limit-rpm 100 \
  --token-budget 0
```

| Flag | Default | Meaning |
|------|---------|---------|
| `--key-id ID` | `vgw-<random 16-byte hex>` | Key identifier (the Bearer token clients send) |
| `--tenant ID` | `default` | Tenant ID |
| `--user ID` | `agent` | User ID |
| `--upstream-key KEY` | empty | Upstream API key; empty = gateway uses `OPENCODE_API_KEY` env |
| `--pool NAME` | empty | Named upstream key pool; takes precedence over `--upstream-key` |
| `--rate-limit-rpm N` | `100` | Per-key requests per window (stored and forwarded as a header; not enforced yet, see OPEN-ISSUES) |
| `--rate-limit-window S` | `60` | RPM window seconds |
| `--token-budget N` | `0` (unlimited) | Token budget per window |
| `--cost-budget N` | `0` (unlimited) | Cost budget in cents per window |
| `--budget-window S` | `86400` | Budget window seconds |
| `--budget-type TYPE` | `tokens` | `tokens` or `cost` |

The script POSTs the record to
`$OPENBAO_ADDR/v1/secret/data/gateway/keys/<key_id>` with `active: true` and a
`created_at` UTC timestamp.

### 2. List keys

Script: [`res/scripts/access/list-keys.sh`](../../res/scripts/access/list-keys.sh).
Make target: `make list-keys`.

```bash
bash res/scripts/access/list-keys.sh
```

Prints a table of `KEY_ID / TENANT / USER / ACTIVE / CREATED` by LISTing
`secret/metadata/gateway/keys/` and reading each record. Exits 0 with
"No keys found" when OpenBao is unreachable or the list is empty.

### 3. Revoke a key

Script: [`res/scripts/access/revoke-key.sh`](../../res/scripts/access/revoke-key.sh).
Make target: `make revoke-key KEY_ID=vgw-xxx`.

```bash
bash res/scripts/access/revoke-key.sh vgw-alice-01
```

Revocation is soft: the script reads the record, sets `active: false`, adds a
`revoked_at` ISO-8601 timestamp, and writes it back. The record is preserved
for audit; the key is never deleted. Fails (exit 1) if the key does not exist
or OpenBao is unreachable.

### 4. Manage upstream key pools

Script: [`res/scripts/access/pool-key.sh`](../../res/scripts/access/pool-key.sh).
Make target: `make pool-key ARGS='...'`.

Upstream pools are collections of API keys that can be shared by multiple
virtual keys. The gateway rotates automatically when a key returns a
cooldown status (default 429) or disable status (default 402/403). See
[KEY-MANAGEMENT](../architecture/KEY-MANAGEMENT.md) for the rotation
semantics and OpenBao record schema.

#### 4.1 Create a pool

```bash
bash res/scripts/access/pool-key.sh create kimi
```

Optional flags:

| Flag | Default | Meaning |
|------|---------|---------|
| `--cooldown-s N` | `3600` | Seconds a key stays in cooldown after a cooldown status |
| `--cooldown-on LIST` | `429` | Comma-separated statuses that trigger cooldown |
| `--disable-on LIST` | `402,403` | Comma-separated statuses that permanently disable a key |

#### 4.2 Add a key to a pool

```bash
bash res/scripts/access/pool-key.sh add kimi k1 sk-xxxxxxxxxxxxxxxx
```

`k1` is an arbitrary identifier for the key inside the pool. The same pool
can be attached to many virtual keys; each virtual key gets the same
rotation behavior.

#### 4.3 List pools or a pool's keys

```bash
bash res/scripts/access/pool-key.sh list          # all pool names
bash res/scripts/access/pool-key.sh list kimi     # keys inside pool "kimi"
```

#### 4.4 Enable or disable a key in a pool

```bash
bash res/scripts/access/pool-key.sh disable kimi k1
bash res/scripts/access/pool-key.sh enable kimi k1
```

Disabling sets `active: false` in OpenBao and namespaces the gateway's
in-memory cooldown markers by bumping the pool epoch. Enabling does the
same in reverse.

#### 4.5 Reset a pool

```bash
bash res/scripts/access/pool-key.sh reset kimi
```

Re-enables every key in the pool. Use this after an incident to clear
all hard disables and cooldowns.

#### 4.6 Attach a pool to a virtual key

```bash
bash res/scripts/access/issue-key.sh --key-id vgw-kimi-pool --pool kimi
# or
make issue-key KEY_ID=vgw-kimi-pool POOL=kimi
```

`--pool` takes precedence over `--upstream-key`. If the pool is empty or
all keys are disabled, requests on that virtual key return `503 pool
exhausted`.

### 5. Show a key record (with its upstream mapping)

Script: `res/scripts/access/gateway-key.sh show`.
Make target: `make key ARGS='show vgw-alice-01'`.

```bash
make key ARGS='show vgw-alice-01'
```

Prints tenant, user, active, created/revoked timestamps, the upstream mapping
(`upstream_pool` and a masked `upstream_key`), and the rate-limit and budget
fields. Prints `(gateway OPENCODE_API_KEY)` when both mapping fields are empty.

### 6. Change a key's upstream mapping

Script: `res/scripts/access/gateway-key.sh map`.
Make target: `make key ARGS='map ...'`.

```bash
make key ARGS='map vgw-alice-01 --upstream-key sk-xxxxxxxx'
make key ARGS='map vgw-alice-01 --pool kimi'
make key ARGS='map vgw-alice-01 --none'
```

`--pool` sets `upstream_pool`, which wins at request time. `--upstream-key`
sets `upstream_key` and clears any pool. `--none` clears both so the key uses
the gateway-wide `OPENCODE_API_KEY`. Other record fields are preserved. The
change applies to new requests within the `key_cache` TTL (5s in dev).

### 7. Inspect a key record directly

```bash
podman exec gw-openbao curl -sS -H "X-Vault-Token: $OPENBAO_TOKEN" \
  http://127.0.0.1:8200/v1/secret/data/gateway/keys/vgw-alice-01 | jq .data.data
```

## Verification

1. Issue a test key, then `bash res/scripts/access/list-keys.sh` shows it with
   `ACTIVE=true`.
2. Send a request on a federated route with
   `Authorization: Bearer vgw-<id>`; expect a non-401 response.
3. Revoke it; repeat the request; expect 401 once the `key_cache` TTL
   (route-configured, 5s in dev) expires.
4. The record still exists in OpenBao with `active: false` and `revoked_at`
   set.
5. For pools: create a pool, add two keys, issue a virtual key with
   `--pool <name>`, and trigger a 429 from the upstream. Verify the pool
   list shows the first key on cooldown (`active=true` but in
   `pool_state`) and the next request uses the second key.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| `ERROR: OpenBao write failed` | OpenBao down or sealed | Check stack health; see [RUNBOOK-DEPLOYMENT](RUNBOOK-DEPLOYMENT.md) |
| `curl exit 22` / 403 on any script | Wrong `OPENBAO_TOKEN` | Re-export from `.env`; token must match `conf/openbao.hcl` provisioning |
| list-keys prints "No keys found" but keys exist | `OPENBAO_ADDR` points at the wrong endpoint (default is exec into `gw-openbao`; OpenBao publishes no host port) | Unset `OPENBAO_ADDR` or point it at a real remote endpoint |
| Revoked key still works | `key_cache` shared dict TTL not yet expired | Wait for TTL or `make gw-restart-service SVC=apisix` |
| `unknown option` from issue-key.sh | Unsupported flag | Only the flags in the table above are accepted |
| revoke-key: `key not found` | Key ID typo or never issued | Verify with list-keys |
| `pool not found` from pool-key.sh | Wrong pool name or OpenBao path | Use `pool-key.sh list` to see existing pools |
| `key id already exists in pool` | Duplicate key id in the same pool | Choose a unique key id or remove the existing one |
| `503 pool exhausted` on requests | All keys in the pool are disabled or the pool is empty | Check `pool-key.sh list <pool>`; run `pool-key.sh reset <pool>` or add keys |
| Rotated key still receiving traffic after reset | In-memory `pool_state` cache still namespaced by old epoch | Wait for cache TTL or `make gw-restart-service SVC=apisix` |
