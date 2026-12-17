# SPEC-USEFULNESS-TELEMETRY: Practical-Usefulness Metrics Implementation

**Date:** 2026-09-16
**Status:** Active
**Type:** Specification
**Requirements:** [REQ-USEFULNESS-TELEMETRY](../requirements/REQ-USEFULNESS-TELEMETRY.md)

> Implementation design for TTFT/duration capture, the idempotent batch
> rejection-language cruncher (Lua core + shell orchestrator), dictionary
> handling, the `request_signals` table, and the `gateway-model-experience` / `gateway-model-performance`
> dashboard. All components below are implemented; see §8.

---

**Cross-references:**
- [REQ-USEFULNESS-TELEMETRY](../requirements/REQ-USEFULNESS-TELEMETRY.md): requirements owned by this spec
- [SPEC-BILLING-TELEMETRY.md](SPEC-BILLING-TELEMETRY.md): existing sse-usage → usage_log write path being extended
- [SPEC-DASHBOARD.md](SPEC-DASHBOARD.md): dashboard conventions this dashboard follows
- `res/scripts/backfill/backfill-reasoning-tokens.sh`: the batch-script precedent mirrored here

---

## 1. Architecture

```
request path (Lua, µs-scale work only)
  sse-usage.lua ── body_filter: stamp ttft_first_byte_ms (first non-empty chunk)
                 ├─ sse_usage_lib: flag first content-bearing SSE event
                 │                → stamp ttft_content_ms
                 └─ log phase: duration_ms → usage_log (new cols, migration 000008)

batch (periodic, idempotent; no request-path involvement)
  crunch-usefulness.sh
    1. SELECT aligned window from request_log
       (ClickHouse JSON-extracts last user msg + is_followup → TSV)
    2. podman exec apisix luajit cruncher.lua < tsv > tsv'
       (fuzzy profanity + phrase matching, dedup, canonicalize)
    3. DELETE window FROM request_signals; INSERT tsv'
   dictionaries: conf/profanity/{en.txt, frustration-phrases.txt,
   vader-negative.txt, fuzzy-blocklist.txt} (vendored; make
   gw-update-dictionaries refreshes, blocklist auto-generated)

dashboards
  gateway-model-{experience,performance}.json → usage_log (speed/abort/cost) +
  request_signals (rejection): never scans req_body at refresh
```

Rationale: TTFT is only observable in the gateway (C-5: no Prometheus
first-byte metric); rejection language is derivable from stored `req_body`
history, so it is crunched offline: 13 months of backfill in one run, zero
per-refresh body scanning.

## 2. TTFT and Duration Capture

### 2.1 `plugins/custom/sse_usage_lib.lua`

`scan_sse_for_usage(complete)` currently returns `usage, model, done, cost`.
Extended contract: `usage, model, done, cost, has_content` where `has_content`
is true when the scanned batch contains any event with non-empty generated
delta: OpenAI chat format `choices[0].delta.{content,reasoning_content}`,
Responses-API frames with type `response.output_text.delta` (or
`reasoning_text.delta`) carrying non-empty text, and Anthropic
`content_block_delta` carrying non-empty `delta.{text,thinking,partial_json}`
(visible text, extended-thinking text, and streamed tool-call input are all
generated output), plus any Anthropic `content_block_start` with a typed
`content_block`. The block open is the first observable generation signal
when `thinking.display` is `"omitted"` (thinking deltas are empty strings),
so TTFT stays at the first generated token under both display modes.
Boolean-or across the batch; the caller stamps time once.
Pure string scanning, no new allocations beyond existing per-event parsing.

Counting Anthropic `thinking`/`partial_json` is essential: Anthropic
reports no separate reasoning-token count, so `completion_tokens`
(`output_tokens`) includes thinking tokens. If `has_content` ignored
`delta.thinking`, `ttft_content_ms` would be stamped at the first *answer*
token (after thinking finished), and `completion_tokens / (duration_ms −
ttft_content_ms)` would divide the whole generation's tokens by the answer
tail only, inflating decode speed by an order of magnitude (claude-opus-5-5:
234.76 tok/s measured vs ~100 over the real generation) and zeroing coverage
for thinking-only/tool-only turns (75% of its streams).

### 2.2 `plugins/custom/sse-usage.lua`

```lua
-- body_filter, on every non-empty chunk, before buffering:
if chunk and chunk ~= "" then
    local ms = math.floor((ngx.now() - ngx.req.start_time()) * 1000)
    if not ctx.sse_first_byte_ms then ctx.sse_first_byte_ms = ms end
    ctx.sse_last_chunk_ms = ms
end
-- wherever a scan returns has_content and not ctx.sse_content_ms:
    ctx.sse_content_ms = math.floor((ngx.now() - ngx.req.start_time()) * 1000)

-- log phase:
local duration_ms = math.floor((ngx.now() - ngx.req.start_time()) * 1000)
local ttft_fb = ctx.sse_first_byte_ms or 0
local ttft_c  = ctx.sse_content_ms or 0
if not ctx.sse_is_stream then            -- JSON: body arrives whole
    ttft_fb, ttft_c = duration_ms, duration_ms
end
local buffered = sse_lib.is_buffered_delivery(
    is_stream == 1, ttft_fb, ctx.sse_last_chunk_ms, ttft_c, duration_ms) and 1 or 0
```

Entry JSON gains `ttft_first_byte_ms`, `ttft_content_ms`, `duration_ms`,
`buffered`. Client-cancel-before-first-byte is representable: `aborted=1` with
`ttft_first_byte_ms = 0 < duration_ms`.

### 2.4 Buffered delivery: `buffered` flag (migration 000018)

Some upstreams accept `stream=true` but deliver the whole response in one
burst at the end (observed on the Anthropic coding-plan upstream when
`thinking.display: "summarized"` is requested). No incremental timing exists
on the wire for those rows, so they are classified explicitly at capture:
`sse_usage_lib.is_buffered_delivery` marks `buffered=1` when the whole body
arrived within `BURST_WINDOW_MS` (100 ms) of the first byte, or the first
content token arrived within 100 ms of EOF. Rows with no content (cancel
before first token) and JSON rows stay `buffered=0` (`is_stream=0` already
marks them non-stream). The classification uses delivery stamps only, never
token counts.

Schema: migration 000018 adds `buffered UInt8 DEFAULT 0` after `duration_ms`
(see `conf/sql/migrations/000018_add_buffered_flag.up.sql` and the same column
in `conf/sql/clickhouse-init.sql`; the migration is an idempotent add-column).
The MV is untouched (it does not select
`buffered`).

Historical rows are classified by `res/scripts/backfill/buffered.sh`
(`make gw-backfill-buffered`, dry-run unless `APPLY=1`), SQL in
`conf/sql/ops/backfill-buffered/`. The last-chunk stamp is not persisted, so
the whole-body branch uses `duration_ms` (an upper bound on the last chunk)
and fires only when even that bound is inside the window; the tail branch is
identical to the live rule. Migrated `ocm_` rows keep real per-message timing
and are never reclassified. Idempotent: `buffered=0` rows only.

Panel cohorts (performance dashboard): prefill (p30), decode (p44) and TTFT
(p48) read `buffered=0` rows only; p48 also reports `Buffered (%)` over all
streams so the excluded share is visible. Non-stream deliveries
(`buffered=1 OR is_stream=0`) get p49 "Request Throughput":
`completion_tokens / duration_ms * 1000`, a whole-request rate that includes
prompt processing. It is a lower bound on decode speed and is never labeled
as one. No panel derives a decode window for a buffered row.

### 2.5 Request purpose: moderation + benchmark + utility exclusion (migration 000019)

Moderation/classification calls (the workspace moderator's verdict requests),
synthetic benchmark traffic and synthetic utility traffic (thread-title
generation) are not agent experience and must not enter the
experience/performance metrics or the retention label. Identification is
deterministic, never a model or key heuristic: the moderator tags every
classifier call with `x-gateway-purpose: moderation`
(`workspace/moderator/src/generate.ts`, `classificationHeaders`), vector
persists the header into `request_log.purpose`, and `sse-usage.lua` copies it
into `usage_log.purpose` (`LowCardinality(String) DEFAULT ''`, migration
000019 on both tables + `clickhouse-init.sql`). Empty means untagged agent
traffic. The taxonomy is open: any `x-gateway-purpose` value is persisted;
`benchmark` and `utility` are the other excluded values (synthetic callers
SHOULD send the matching header).

Every experience panel (p34/p37/p40/p42/p43/p47) and performance panel
(p30/p31/p36/p44/p45/p48/p49) filters `purpose NOT IN ('moderation',
'benchmark', 'utility')` on its `usage_log`/`request_log` scans, including
the session/switch CTEs; the cruncher's `fetch-window.sql` excludes tagged
requests so `request_signals` never contains them; the score-v2 fact build
applies the same filter. Cost/billing dashboards are untouched: moderation
spend is real spend. Shared template variables stay byte-identical across
the five dashboards (no variable-level exclusion).

Historical rows predate the header and are tagged by
`res/scripts/backfill/moderation-purpose.sh` (`make
gw-backfill-moderation-purpose`, dry-run unless `APPLY=1`), SQL in
`conf/sql/ops/backfill-moderation-purpose/`. The marker is the moderator's
wire protocol: every classifier request declares the `moderator_verdict`
tool in its persisted body, so `request_bodies.req_body LIKE
'%moderator_verdict%'` identifies exactly the moderator's requests;
`usage_log` joins by `request_id`. Idempotent: `purpose=''` rows only.

Benchmark history is tagged by `res/scripts/backfill/benchmark-purpose.sh`
(`make gw-backfill-benchmark-purpose`, dry-run unless `APPLY=1`), SQL in
`conf/sql/ops/backfill-benchmark-purpose/`. Deterministic markers: the
transcript-classifier task prompt (`req_body LIKE '%You judge one completed
response from an autonomous coding agent%'`) and the benchmark-only
`/llamafile/v1/chat/completions/input_tokens` probe URI. The script also
drops the tagged requests' `request_signals` rows with a targeted
lightweight delete (no re-crunch of unaffected windows). Applied
2026-11-29: 22,719 request_log + 10,322 usage_log rows tagged,
signals_left=0, remaining=0.

Utility history is tagged by `res/scripts/backfill/utility-purpose.sh`
(`make gw-backfill-utility-purpose`, dry-run unless `APPLY=1`), SQL in
`conf/sql/ops/backfill-utility-purpose/`. Deterministic marker: the
opencode thread-title-generator system prompt (`req_body LIKE '%You are a
title generator%'`). Same targeted signal delete as benchmark. Applied
2026-11-29: 546 request_log + 473 usage_log rows tagged, signals_left=0.
Title generation faked the retention label (a bot "returns" every
conversation): minicpm5-1b's 90 "sessions" at 98.9% return were title
calls. `res/scripts/telemetry/refit-score.sh` runs the utility + benchmark backfills
before every fact rebuild so new synthetic rows converge weekly.

### 2.3 Schema: `conf/sql/migrations/000008_add_ttft_duration.{up,down}.sql`

```sql
-- up
ALTER TABLE llm_gateway.usage_log
    ADD COLUMN IF NOT EXISTS ttft_first_byte_ms UInt32 DEFAULT 0 AFTER is_stream,
    ADD COLUMN IF NOT EXISTS ttft_content_ms   UInt32 DEFAULT 0 AFTER ttft_first_byte_ms,
    ADD COLUMN IF NOT EXISTS duration_ms       UInt32 DEFAULT 0 AFTER ttft_content_ms;
DROP TABLE IF EXISTS llm_gateway.billing_ledger_mv;   -- SELECT is frozen at CREATE
CREATE MATERIALIZED VIEW llm_gateway.billing_ledger_mv
TO llm_gateway.billing_ledger AS
SELECT ... (existing columns unchanged) ...,
    ttft_content_ms AS ttft_ms,
    duration_ms     AS llm_latency_ms,
    ...
FROM llm_gateway.usage_log;
```

`conf/sql/clickhouse-init.sql` gains the three columns in both the `CREATE TABLE`
and the MV, plus the idempotent `ADD COLUMN IF NOT EXISTS` ALTER block
(house style). Down migration drops the columns and restores the old MV
SELECT (zeros).

## 3. Cruncher

### 3.1 Orchestrator `res/scripts/telemetry/crunch-usefulness.sh`

Mirrors `backfill-reasoning-tokens.sh` (curl + ClickHouse HTTP, `set -euo
pipefail`, flags `--dry-run --rebuild --days N --since TS --limit N`, env
`CLICKHOUSE_HOST/PORT`, `PODMAN_BIN`/`PODMAN_PATH`, `APISIX_CONTAINER`,
`FLUSH_WINDOWS`).

Window math: default `--days 1`; windows are aligned hours with a 1h safety
lag (late inserts excluded by design). Efficiency and idempotency mechanics:

1. One prequery fetches the DISTINCT non-empty hourly windows in range; the
   loop never touches an empty window (no month-of-nulls churn).
2. `--rebuild` drops + recreates `request_signals` from the canonical DDL
   extracted out of `conf/sql/clickhouse-init.sql` (single source of truth -
   never hand-written SQL).
3. Rows are fetched and crunched in blocks of `FLUSH_WINDOWS` (default 12):
   ONE span fetch query and ONE luajit exec per block (dictionaries load
   once per block), streamed through temp files; then one lightweight
   `DELETE FROM` of the block span + one INSERT. Per-window inserts
   tripped ClickHouse's inactive-parts guard (TOO_MANY_PARTS at 1002) on the
   706-window backfill; blocking keeps parts bounded and block-aligned spans
   keep runs idempotent. The block delete MUST stay a lightweight delete -
   the former `ALTER ... DELETE SETTINGS mutations_sync = 2` ran a
   synchronous full-table mutation per block and saturated the merge pool
   (AUDIT-GATEWAY-FULL-2026-11-29 section 2).
4. Insert errors capture and print the ClickHouse response body (no `-f`
   swallowing).
5. A `flock` guards concurrent runs; the apisix container is resolved via
   compose labels so a stale `gw-prod-apisix` is never picked.

Per window, the fetch (TSV) pre-extracts in ClickHouse:
```sql
SELECT request_id, model, toString(timestamp),
       if(length(arr) > 1, 1, 0),
       if(last_usr = '', '', last_usr)
FROM (
  SELECT request_id, model, timestamp,
         arrayFilter(m -> JSONExtractString(m, 'role') = 'user',
             JSONExtractArrayRaw(req_body, 'messages')) AS usr_msgs,
         arrayFilter(m -> JSONExtractString(m, 'role') = 'assistant',
             JSONExtractArrayRaw(req_body, 'messages')) AS asst_msgs,
         usr_msgs[length(usr_msgs)] AS last_raw,
         -- content is a string (chat) or array of parts (Responses API)
         if(typeOf(JSONExtractRaw(last_raw, 'content')) = 'String',
            JSONExtractString(last_raw, 'content'),
            arrayStringConcat(arrayMap(
              p -> JSONExtractString(p, 'text'),
              arrayFilter(p -> JSONHas(p, 'text'),
                JSONExtractArrayRaw(last_raw, 'content'))), ' ')) AS last_usr,
         arrayMap(m -> JSONExtractString(m, 'role'),
             JSONExtractArrayRaw(req_body, 'messages')) AS arr
  FROM llm_gateway.request_log
  WHERE timestamp >= '{T0}' AND timestamp < '{T1}'
    AND uri LIKE '%/chat/completions%' OR uri LIKE '%/responses%'
       OR uri LIKE '%/v1/messages%'
    AND req_body != '' AND JSONExtractString(req_body, 'model') != ''
)
FORMAT TabSeparated
```
(is_followup = assistant message exists anywhere in the history; column
projection simplified: final SQL fixes the OR-parenthesis and emits
`is_followup` from `asst_msgs` directly. Unparseable bodies select out as
empty `last_usr` and are inserted as `parsed=0` zero-signal rows, FR-2.7.)
URI scope is the OpenAI-compatible surfaces (`/chat/completions`,
`/responses`) **plus the Anthropic Messages API (`/v1/messages`)**. Claude
traffic served on the native routes (`relay-anthropic` ->
`/anthropic/v1/messages`, `relay-anthropic-coding-plan` ->
`/anthropic-coding-plan/v1/messages`, and the Alibaba token-plan
`/apps/anthropic/v1/messages`) does not contain `/chat/completions` or
`/responses`, so before 2026-10-13 it produced no `request_signals` rows and
was dropped from the score family (p40/p47, p34/p42/p43) by the `sig INNER
JOIN` with no signal recorded for it. Anthropic bodies carry a top-level `messages` array and
content-block parts, so the same `last_usr`/marker extraction applies;
`system` is top-level (excluded, correct) and `tool_result` blocks nest their
content, so tool-result-only turns land as `parsed=0`.

2. Match:
```bash
podman exec -i apisix /usr/local/openresty/luajit/bin/luajit \
    /usr/local/apisix/usefulness/cruncher.lua \
    /etc/apisix/profanity/en.txt \
    /etc/apisix/profanity/frustration-phrases.txt \
    /etc/apisix/profanity/vader-negative.txt \
    < rows.tsv > matched.tsv
```
Compose addition: mount `../../conf/profanity:/etc/apisix/profanity:ro` and
`../../res/scripts/usefulness:/usr/local/apisix/usefulness:ro` on the apisix
service (both compose files).

3. Commit window (idempotency):
```sql
ALTER TABLE llm_gateway.request_signals DELETE
  WHERE timestamp >= '{T0}' AND timestamp < '{T1}';
INSERT INTO llm_gateway.request_signals FORMAT TabSeparated < matched.tsv
```
Concurrent-run note: two simultaneous runs converge because each writes only
complete aligned windows; a `flock /tmp/crunch-usefulness.lock` in the shell
wrapper removes even that race (belt and braces, cheap).

`--dry-run` prints per-window row counts and match stats, writes nothing.

### 3.2 `res/scripts/usefulness/cruncher.lua` (pure stdlib)

I/O contract: reads 10 tab-separated input fields (request_id, model, ts,
is_followup, guard_blocks, guard_rules_csv, user_rejections, rule_denials,
mod_rejections, message; message last, may contain TSV-escaped tabs/newlines:
orchestrator emits `FORMAT TabSeparated` which escapes newlines as `\n`; Lua
unescapes). Fields 5-8 are friction counts computed in SQL (§5.2); field 9
`mod_rejections` (stored as `system_rejections`) counts trailing moderation/
classification pushback verdicts. Writes one TSV result row per input row:
`request_id, model, ts, is_followup, parsed, profane, profane_count,
[term\t]…, frustrated, frustration_count, [term\t]…, signal_count,
user_signal_count, system_rejections, signal_weight, guard_blocks, guard_rules,
user_rejections, rule_denials, dict_version`. `signal_count` = user signal
occurrences **plus system_rejections**; `user_signal_count` = profanity +
frustration-phrase + VADER-negative occurrences only. `signal_weight` = Σ per-instance weights:
1.0 for each profanity/frustration-phrase occurrence, `round(|valence|/4.0, 2)`
for each VADER-negative word occurrence (REQ FR-5.7; the VADER file carries
`word<TAB>valence` so weights are data-driven, not hardcoded); moderator
rejections add to the count but not the valence weight. Array fields
use ClickHouse TabSeparated quoting (`['a','b']`, backslash-escaped).

Script-mode argv: `en.txt phrases.txt vader-negative.txt fuzzy-blocklist.txt
dict_version`: 5+ args runs the TSV filter; fewer means library mode (the
Lua tests require it as a module).

Algorithms:

- **Tokenize:** lowercase, `’`→`'`, then `gmatch("[%a%d'']+")`: strips
  punctuation but keeps apostrophes ("doesn't" stays one token).
- **Profanity fuzzy, precision-gated:** exact `words[t]` always. Fuzzy only
  when the token's length passes the distance gate: `max_dist_for(n)`:
  2 if n ≥ 9, 1 if n ≥ 5, else 0: and the token is NOT in the common-English
  blocklist. Candidate lookup via SymSpell delete indexes built at load
  (delete-1 variants of dict words ≥ 4 chars, delete-2 of words ≥ 8),
  confirmed with bounded Levenshtein (early-exit at maxDist). Short-token
  distance-1 is where English collides (how~hoe, help~hell, list~lust,
  that~twat, book~boob, tool~fool); the blocklist kills the long-token
  collisions (where~whore, parsing~pissing, batch~bitch, fetch~felch,
  parse~arse, chunk~chink). "f*ck" fails tokenization ("f","ck"): accepted
  ceiling; the dictionary itself ships many variant spellings.
- **Phrases (frustration list):** each phrase indexed by its longest word
  (anchor). A message is a candidate only where an anchor token appears;
  sliding spans of phrase-length ±20% words pass a length-ratio prefilter,
  then character-trigram Jaccard ≥ 0.7 confirms.
- **VADER-negative single words:** exact match only (no fuzziness: the
  lexicon is ordinary English like "pathetic", fuzzy recall there is pure
  false-positive surface).
- **Dedup & precedence:** profanity matches recorded first; frustration
  spans overlapping an already-matched profanity token are dropped.
  VADER entries already removed from file at build (FR-3.3).
- **Occurrences:** every match appends the canonical dictionary term to
  the result arrays: a term appearing 15 times appends 15 entries.

Size ceiling (ponytail: linear scans per message, ~600 dict phrases ×
rare-word-gated candidates; if 13-month backfill proves slow, precompute
per-model monthly partitions and parallelize windows: upgrade path, not
built now).

## 4. Schema: `request_signals` + dictionary tables

```sql
CREATE TABLE IF NOT EXISTS llm_gateway.request_signals (
    request_id        String,
    model             LowCardinality(String),
    timestamp         DateTime64(3),
    is_followup       UInt8,
    parsed            UInt8 DEFAULT 1,
    profane           UInt8,
    profane_count     UInt16,
    profane_terms     Array(String),
    frustrated        UInt8,
    frustration_count UInt16,
    frustration_terms Array(String),
    signal_count      UInt16,
    signal_weight     Float32,
    guard_blocks      UInt16 DEFAULT 0,
    guard_rules       Array(String) DEFAULT [],
    user_rejections   UInt16 DEFAULT 0,
    rule_denials      UInt16 DEFAULT 0,
    dict_version      LowCardinality(String) DEFAULT ''
) ENGINE = ReplacingMergeTree()
ORDER BY (model, timestamp, request_id)
PARTITION BY toYYYYMM(timestamp)
-- no deletion TTL: tiered compression retention (REQ-SECURITY-HARDENING FR-4)
SETTINGS index_granularity = 8192,
         parts_to_delay_insert = 500,
         parts_to_throw_insert = 1000,
         inactive_parts_to_delay_insert = 500,
         inactive_parts_to_throw_insert = 1000,
         max_parts_in_total = 5000;
```

The four friction columns (migration `000009_add_friction_columns`) are
computed by SQL string functions in the crunch INSERT (§5); the `--rebuild`
DDL extraction picks them up automatically from `clickhouse-init.sql`.

`dict_version` = sha256 prefix of the concatenated dictionary files at
crunch time (audit, FR-3.4). ReplacingMergeTree keyed on request_id makes
even non-aligned duplicate inserts self-healing at query time via
`FINAL`/`argMax` if ever needed: but the aligned-window delete+insert is
the primary idempotency mechanism (FR-2.2).

Dictionary mirror tables are unnecessary for queries (matching is offline)
and are intentionally **not** created: YAGNI; the files are the source of
truth.

## 5. Friction Telemetry (guard blocks, user rejections, rule denials)

### 5.1 Marker provenance (stable protocol interfaces)

| Class | Exact marker (as it appears verbatim in `req_body` tool results) | Source of truth |
|-------|------------------------------------------------------------------|-----------------|
| Shell-guard block | `BLOCKED: bash -c '<cmd>' (<rule>) (<ISO-8601>)` or `BLOCKED: bash <script> (<scope>) (<rule>) (<ISO-8601>)`: live transcripts show one **or** two parentheticals before the timestamp; the rule id is always the last one | ../WORKSPACE-GUARD `docs/specifications/SPEC-SHELL-GUARD.md` §6.1; rule ids from `config/shell_guard_policy.yaml` |
| Git-guard block | `BLOCKED: ts=<RFC3339>Z\|reason=<pct-encoded>\|…` | ../WORKSPACE-GUARD `docs/specifications/SPEC-GIT-GUARD.md` §7.1 |
| User rejection | `The user rejected permission to use this specific tool call` (suffix `. You may try again…` or ` with the following feedback: …`) | ../opencode `packages/core/src/v1/permission.ts` (`PermissionRejectedError`, `CorrectedError`) |
| Rule denial | `The user has specified a rule which prevents you from using this specific tool call.` | ../opencode `packages/core/src/v1/permission.ts` (`PermissionDeniedError`) |

Shell-guard rule-id taxonomy (stable ids, from the policy YAML):
`power-verb, process-by-name, power-command, fs-destroy, alt-shell,
busybox-shell, kill-mass, chattr-strip, rm-rootfs, dd-device,
mount-protected, swap-teardown, suppress-pipe, suppress-null,
suppress-swallow, alt-interp, podman-command, inline-shell,
uv-inline-interp, inline-code-channel`, plus the script-scope tag
`script body` (not a rule id).

Live-transcript verification (2026-09-16, 80-day corpus, 34,110 non-empty
bodies): **25,834** requests carry guard `BLOCKED:` text, **356** the
user-rejection marker, **957** the rule-denial marker. Observed shape:

```json
{"role":"tool","tool_call_id":"call_…","content":"BLOCKED: bash tests/… (script body) (suppress-pipe) (2026-09-16T08:20:35+00:00)\n  -> Hint: …"}
```

### 5.2 Extraction SQL (inside the crunch fetch; no Lua matching, no second pass)

ClickHouse TabSeparated output escapes `'` as `\'`, so SQL must NOT build the
`['a','b']` array literal (it would double-mangle on the way through). SQL
emits friction counts plus a plain comma-joined rule-id list (TSV-safe);
the Lua core re-encodes the csv into the ClickHouse array format via its
existing `ch_array`:

```sql
countMatches(req_body, 'BLOCKED: bash ') + countMatches(req_body, 'BLOCKED: ts=')  AS guard_blocks,
arrayStringConcat(extractAll(req_body, '[(]([a-z][a-z0-9-]+)[)] [(]2[0-9]{3}-[0-9]{2}-[0-9]{2}T'), ',') AS guard_rules_csv,
countMatches(req_body, 'The user rejected permission to use this specific tool call') AS user_rejections,
countMatches(req_body, 'The user has specified a rule which prevents you from using this specific tool call') AS rule_denials
```

The rule-id regex uses `[(]`/`[)]` character classes (no backslashes: no
bash/SQL escaping pitfalls) and anchors on "lowercase-hyphen parenthetical
immediately followed by the ISO-timestamp parenthetical", so the optional
`(script body)` scope tag (followed by the rule parenthetical, not a
timestamp) cannot match, and git-guard `reason=` percent-encoded payloads
cannot produce fake ids.

**Trailing-window sentiment + moderator rejections (2026-11-30).** The
sentiment message (`last_msg`) is the concatenation of **all trailing user
messages** - every user-role message after the last assistant turn - so
grouped/chained user messages are scored, not just the final one. The messages
array is materialized once, reversed, and sliced (`arraySlice(rev_msgs, 1,
trail_n)`, element-passing `arrayMap`, never indexed re-parse) to bound memory
on huge bodies. Moderator/classifier system lines and footers
(`Automated Moderation:`, `Classifier Decision (`, `System Decision`,
`Moderator (user-note):`) are **excluded from the sentiment blob** (system
text, not user sentiment). A separate `system_rejections` field counts only:
`Automated Moderation: work appears unfinished`,
`Automated Moderation: answer the user`,
`Automated Moderation: halt acknowledged`, and
`stalled decisions stopped continuation` (escalation). Verified completion,
path-safe, waiting, and operator-action-required lines do **not** count.
The cruncher stores total `signal_count`, `user_signal_count`, and
`system_rejections`; facts split `user_rej_turns` and `system_rej_turns`.

### 5.3 Semantics and known biases

- **Attribution:** counts attach to the model of the request whose stored
  body contains the marker: the model that operated under that friction.
- **Lower bound (C-8):** opencode breaks the agent loop on permission
  rejection; the marker reaches `request_log` only when the conversation
  continues in a later request that replays the tool result. Panels must
  label counts as a lower bound.
- **Quoting overcount:** a model *discussing* guard output (e.g. reading
  guard docs) also produces `BLOCKED:` text. One-directional, small,
  accepted ceiling: `ponytail:` refine with a `"role":"tool"`-only JSON
  prefilter if it ever matters.
- **Truncation (C-3):** RESOLVED 2026-11-29 (AUDIT-SCORING): http-logger
  ceilings raised to 100 MiB per direction on every route - full text is
  captured, no 256 KiB cut. Historical rows (pre-2026-11-29) remain
  truncated; the `parsed=0` coverage stance (FR-2.7) still applies to them
  and to any empty/corrupt body. A truncated body is also
  invalid JSON, so it cannot be the source of the request's `model`/`stream`.
  Those are parsed once by `sse-usage` at access time (full body) and added to
  the http-logger payload via the global http-logger `log_format_extra`
  metadata (`$sse_model`/`$sse_stream` -> payload `model`/`stream`); Vector
  reads the structured fields, never the body. The metadata is stored in etcd
  (APISIX does not read it from `plugin_attr`) and seeded from the top-level
  `plugin_metadata` block in `conf/apisix.yaml` by `res/scripts/lifecycle/seed-routes.sh`. Without this, over-cap requests were
  stored with `model=''` and dropped from every per-model view (score card,
  session abandonment) instead of counting with zero observed signals.
- Guard-side audit sinks (`/var/log/workspace-guard/`, root-only, C-7)
  remain authoritative for security; this telemetry is the *model-experience*
  view. No cross-join planned.

## 6. Model Score Family (Overall = adherence × reliability, REQ FR-9 revised)

Revised 2026-09-16 per Q10. The original weighted-linear score (arithmetic
sum, min-max normalization against observed extrema, satisfaction + friction +
speed merged) is replaced by a construct-separated, goalpost-standardized,
geometrically aggregated family. Grounding: SUM (Sauro & Kindlund 2005 -
standardize against specification limits, not observed extrema; equal
construct weights), HDI (UNDP 2010: geometric mean so no dimension can
substitute for another), Tan et al. 2026 (arXiv 2604.06183: latency's effect
on perceived quality is non-monotone, so speed informs routing, not the
score), Nielsen 0.1/1/10s limits (performance dashboard bands).

### 6.1 Constructs and goalposts (fixed constants, never observed extrema)

| Construct | Raw rate | Index | Goalpost (rate → index 0) |
|-----------|----------|-------|---------------------------|
| Followup rejection | absolute share of followup requests whose trailing user messages (since the last assistant turn) carry a profanity / frustration / VADER-negative signal or a moderator unfinished-work / answer-continuation verdict (`100 × rej_n / fu`) | `clamp(1 − rate/50, 0, 1)` | 50% |
| Session abandonment | share of sessions containing the model that end on a different model (`argMax(model, timestamp)` per session, `groupUniqArray`, ARRAY JOIN: window-free by necessity: ClickHouse window functions inside CTEs return 0 without an error under joins) | `clamp(1 − rate/100, 0, 1)` | 100% |
| Client cancel | `countIf(aborted=1)/countIf(is_stream=1)` | `clamp(1 − rate/5, 0, 1)` | 5% |
| Provider abort (Reliability) | `countIf(aborted=2)/countIf(is_stream=1)` | `clamp(1 − rate/5, 0, 1)` | 5% |

The rejection rate is absolute, not baseline-differenced. The earlier
`followup − base-prompt` subtraction was removed 2026-09-16: base samples run
31-267 rows per model, and a single operator's base style varies by era, so
differencing clamped genuinely bad models to 0 net rejection (terra: 52.3%
followup signals vs 54.7% on a 203-row base → net 0 while being the worst
model in the fleet). The absolute followup rate needs no baseline at all.
(p32, the tile that displayed the followup signal rate as "User Rejection
Rate", was removed 2026-09-17 with the rejection_mode toggle: the metric
is lexicon coverage, not rejections; the scorecard Rejection construct
uses explicit `user_rejections` events.)

A factor with no measurable data counts neutral 0.5 (`ifNull`); a MEASURED
factor that reaches its goalpost is floored at 0.05 instead of 0 ,  the
geometric mean annihilates the whole composite on any zero component (the
UNDP 2010 zero-collapse critique, Anand et al.), which turned a 52.3%-vs-50%
goalpost crossing into a full-zero Overall for terra and made the composite
hyper-sensitive to one constant. The stream-derived **cancel factor** carries
the same small-sample problem the request gate cannot catch: the gate counts
`usage_log` rows, but cancels are measured over the much smaller stream
cohort (`countIf(is_stream = 1)`), so a handful of client disconnects swamps
the 5% goalpost. When `streams < 100` the cancel index is neutral 0.5 (not
measured), matching the `ifNull` neutral; minicpm5-1b (76 streams, 5 cancels =
6.58%) moved from a floored 0.05 index (PAI 36.8 / Overall 60.7) to PAI 79.4
/ Overall 89.1. The abort factor is left measured (it is the Reliability
construct and 0-abort cohorts are not dragged by a single event). Models
require ≥ 30 requests (kills the tiny-sample ties the old ≥2-model gate
produced). Session abandonment is
contaminated by multi-model interleaving (sessions that alternate models
penalize every participant): documented on the panels as a heuristic.

**One-shot session gate (2026-11-29, all models).** A single-request session
carries no adherence evidence: "the user never came back" is indistinguishable
from "the user was satisfied", and counting it as *stayed* is a false positive
that inflates the score (minicpm5-1b benchmark traffic was the visible case).
The `sess` CTE therefore keeps only sessions with `HAVING count() >= 2`, and
the cancel/abort cohort (`spd`) joins `usage_log` through `request_log` into
that same session set (`usage_log` has no `session_id`). One-shot sessions
contribute to no score component. Rejections were already follow-up-only
(`rej_n / fu`). Friction stays all-requests (context, not scored). This is a
query-time gate over the existing marking (`session_id` + request counts);
`request_signals` content is unchanged and no re-crunch is required. Asserted
in `tests/config/test_dashboard_experience.sh`.

**No-evidence gate (2026-11-29, operator order).** A model with zero
follow-up requests in the window has no adherence evidence at all; the
neutral 0.5 rejection index must not prop up a fake score (minicpm5-1b read
~85 off neutrals after benchmark exclusion). The `sig` CTE therefore keeps
only models with `HAVING countIf(is_followup = 1) > 0`; such models drop off
p40/p47 entirely instead of scoring neutral. The `ifNull` neutral remains
for the other factors (e.g. a model with follow-ups but no session data).
Asserted in `tests/config/test_dashboard_experience.sh`.

### 6.2 Composition

```
PAI       = (rej_idx × abandonment_idx × cancel_idx) ^ (1/3)   # geometric mean
Reliability = abort_idx
Overall   = 100 × sqrt(PAI × Reliability)                     # constructs equal, geometric
```

The whole score honours the dashboard `api_key` template variable: `gated`,
`sig`, `spd` and `sess` all carry the same
`coalesce(nullIf(key_id,''), nullIf(api_key_id,''), 'unknown') IN (api_key)`
predicate, so selecting a client narrows every construct together. `sig` is
scoped through `request_id IN (SELECT request_id FROM request_log WHERE …)`
because `request_signals` carries no key column. Until 2026-09-27 only `sess`
was key-scoped, so a single key narrowed "Switched away" while rejections,
cancels and aborts stayed fleet-wide.

**Construct separation is mandatory**: friction (§5) and speed (§ FR-7 /
performance dashboard) are excluded from PAI and Overall. Friction is an
agent-environment construct (shown as context columns and dedicated panels);
speed is a routing input. This is the direct lesson of the v1 critique: a
model cannot buy back rejection language or aborts with fast tokens.

### 6.3 Quality-risk tier list (p51, top) and bargauge (p40), replaced v1 2026-11-29

The v1 goalpost family (§6.1-6.2) is retired from the serving path. Operator
order 2026-11-29: the meme tier list (p51) leads the dashboard and replaced
the p47 score cards outright; the methodology intro stays above the lanes.
p51 renders S..F rows from the quality-risk CI-overlap tiers (§6.4); chips
are uniform fixed size (168×134) with a 40px provider icon above a
human-readable model name (explicit id→name map, e.g. `claude-opus-5-5` →
`Claude Opus 5.5`) and the risk %; hovering a chip flips up the CSS-only
popover transplanted from the old cards: six rates ± 95% CI, effective
token pricing, friction, repeat-use, sessions/turns. p40 remains the same
risk as a zero-based bargauge (thresholds 2/8). Unranked small samples
appear only in the p50 table. The former p41 scorecard table and the p47
cards were removed (2026-09-19 / 2026-11-29).

The collapsible intro above the lanes (`gw-intro`, open state persisted in
the URL by `afterRender`) is the operator-facing definition of the
construct, not a summary. It must state that quality risk is the mean of
**six** problem rates and give each rate's numerator **and** denominator:

| Rate | Numerator | Denominator |
| --- | --- | --- |
| User Pushback | follow-up turns with a user lexical signal (`user_signal_count > 0`) | all follow-up turns (history already holds an assistant reply) |
| System Pushback | follow-up turns with a moderation/classification pushback verdict (`system_rejections > 0`) | all follow-up turns |
| User Switched | turns followed by a different model (`switch_away`) | turns followed by any model in the session (`transitions`) |
| User Cancels | client-stopped streams (`aborted = 1`) | all streams |
| Provider aborts | provider-dropped streams (`aborted = 2`) | all streams |
| Provider refusals (whole session) | sessions with ≥1 content-filter refusal | all sessions |

It also states the 100-turn rank gate, the empirical-Bayes shrinkage
formula, the tier rule (pairwise posterior dominance
`P(b better than a) = Phi((risk_a - risk_b) / sqrt(se_a^2 + se_b^2)) >= 0.99`;
running max in risk order then `dense_rank` for contiguous S..F with
empty rows dropped; hover shows expected rank and approximate 95% rank
interval), the context-only rows, the price-normalise switch and the
traffic scope.
`Friction /100 reqs` is **events per 100 requests**
(`100 × (guard_blocks + user_rejections + rule_denials) / turns`, p50 and
p51 alike); it can exceed 100 because one request may carry several
markers. It is a lower bound and never enters the score.

The popover is placed by `afterRender` (global singleton
`window.__gwTierPopBound`): on `pointerover` it measures the chip and the
intersection of every clipping ancestor (Grafana's `overflow: hidden`
panel container plus the scroll viewport), clamps the popover inside that
safe rect and keeps it adjacent to its chip: 6px below by default, 6px
above when the bottom is tight, never covering the chip itself;
`max-height: calc(100vh - 24px)` keeps it on screen. The six problem-rate
rows carry `tl-pop-rate` (teal `#70c1b3` label and value on a 10% tint,
blue `#247ba0` in the light theme) so they read apart from the muted
context rows, with a hairline between the two blocks.

### 6.4 Score v2: EB quality risk (p50, AUDIT-SCORING-2026-11-29, corrected)

The v1 family (§6.1-6.3) stays live during transition. v2 replaces hand-set
goalposts and neutral factors with empirical-Bayes behavioral rates:

- **Facts**: `session_model_facts` (migration 000020), built by
  `make gw-build-session-facts` (shadow + atomic EXCHANGE, idempotent).
  Rebuilt nightly by `gateway-usefulness-crunch.service` (`ExecStartPost`,
  operator order 2026-12-04) right after the `--days 1` signal crunch, so
  the tier list and quality-risk panels reflect yesterday's traffic; the
  weekly `gateway-score-refit.timer` still converges purpose tags and
  refits. The EB rates and CI-overlap tiers themselves are computed live
  in the p50/p51 SQL on every dashboard refresh.
  Grain session × model; turns, follow-up/rejection counts, friction,
  stream cancel/abort counts, per-transition switch inputs
  (`transitions`, `switch_away`), right-censoring (`censored`, 24 h),
  and the 7-day repeat-use label (context only, see below). Source
  traffic is purpose-filtered (no moderation/benchmark/utility).
- **Shrinkage**: every factor rate is an empirical-Bayes posterior
  `(k + κμ)/(n + κ)` with a **method-of-moments** beta-binomial prior
  across model aggregates (μ = Σk/Σn; κ from overdispersion
  `v_obs − μ(1−μ)·M/Σn`, ρ capped at 1), computed in the p50 SQL from
  the fact table. 95% intervals via normal approximation
  `1.96·sqrt(p(1-p)/(n+κ+1))`. Small samples shrink to the fleet mean
  with wide intervals instead of scoring neutral or dropping off.
  No goalposts, no floor, no clamp.
- **User Pushback term**: `user_rej_turns / followup_turns`, where
  `user_rej_turns` counts follow-up turns whose **trailing user messages** (all
  user-role messages since the last assistant turn, grouped/chained included)
  carry a profanity / frustration-phrase / VADER-negative signal.
- **System Pushback term**: `system_rej_turns / followup_turns`, where
  `system_rej_turns` counts follow-up turns whose trailing messages carry a
  moderation/classification pushback verdict: unfinished work, answer-the-user,
  halt acknowledged, or escalation after repeated stalled decisions. Verified
  completion, path-safe, waiting, and operator-action-required lines are
  excluded. System lines are kept out of the user sentiment scan. Explicit tool
  rejections / rule denials / guard blocks remain in `friction` (context), not
  these rates.
- **Provider refusal term** (2026-11-30): `refused_sessions / all_sessions`,
  where a session-model is `refused=1` if **any** request carried a provider
  content-filter refusal (`usage_log.provider_refused`). A refusal anywhere
  fails the whole conversation; the denominator is every conversation, not
  just follow-ups/streams. Detected live in `sse-usage` (Anthropic
  `stop_reason:"refusal"`, OpenAI `finish_reason:"content_filter"` /
  `message.refusal`, content-filter error events) and historically from
  opencode sqlite `error.name="ContentFilterError"`
  (`make gw-backfill-provider-refused`, plus the migration mapping). Kept
  separate from transport aborts (`aborted=2`); a request may set both.
  EB-shrunk with the same MoM prior, equal 1/5 weight in the headline.
- **Switch term**: cause-specific hazard `switch_away / transitions`
  (per observed model transition), not the v1 last-model snapshot;
  censored sessions contribute their observed transitions.
- **Headline (quality risk)**: mean of the five EB-shrunk quality rates
  (rejection, switch hazard, cancels, aborts, provider refusal), equal weights - an
  explicit compensatory trade-off (OECD/JRC Handbook §1.6), lower =
  better. Risk 95% CI = `sqrt(Σ posterior variances)/5` (independence
  approximation, documented). **Ranking by CI UPPER bound ascending**
  (conservative for lower-is-better), ranked models first. **Evidence
  gate**: ranked rows need `turns >= 100` (valid agent turns); the
  rest display unranked (tier 0, flagged) at the bottom. **Tiers by
  pairwise posterior dominance** among ranked models:
  `P(b better than a) = 0.5 * (1 + erf((risk_a - risk_b) / (sqrt(2) * sqrt(se_a^2 + se_b^2))))`
  under the normal approximation; b beats a when this is `>= 0.99`.
  A model's dominance count is the number of ranked models that beat it,
  then a **running max in risk order** keeps tiers monotonic in risk.
  `dense_rank` maps the resulting groups to contiguous tier labels
  (S = 1, A = 2, ...; no numeric gaps, tiers past 7 collapse into F) and
  p51 drops empty tier rows. p51's hover shows expected rank
  (`1 + sum_b P(b better than a)`) and an approximate 95% rank interval
  from the independent-indicator variance. Wide CIs give probabilities near
  0.5, so they cannot claim a top tier alone. Observed 7-day return stays as
  a labelled context column ("habit, context"), never in the headline.
- **RETIRED retention composite**: the original Option A headline was
  `sigmoid(learned weights · features)` on the 7-day return label
  (`res/scripts/telemetry/fit-score-model.py`, `scoring_model_weights`, migrations
  000021/000022). Retired 2026-11-29 after operator review: its holdout
  signal was a session-length artifact (AUC 0.715 → 0.536 without
  `logturns`), low-data models rode the intercept to the top, and
  repeat-use measures habit/preference, not quality. The fit script and
  weights table remain as audit trail; nothing in the serving path reads
  them. `make gw-refit-score` / `gateway-score-refit.timer` (weekly Sun
  03:00) now only converge purpose tags + rebuild facts.

## 7. Dashboards `conf/grafana/dashboards/gateway-model-experience.json` + `gateway-model-performance.json`

Split 2026-09-16 from the former monolithic `gateway-usefulness` dashboard:
**Model Experience** (7 panels, ids 34/37/40/42/43/50/51, laid out top-to-bottom
as the meme tier list with methodology intro (p51), then Quality Risk (p40)
+ session depth (p37), then friction rate (p42) on its own full-width row,
then top rejection strings (p34) + top guard rules (p43), then quality risk
table (p50); carries `include_local`) and **Model Performance** (6 panels, ids
30/31/36/44/45/48 - prefill/decode speed p50, stream reliability
(completed/cancel/abort) + TTFT responsiveness (p48), wasted tokens & cost,
cost + time per completed response). Renamed uid
`gateway-model-experience` / `gateway-model-performance`.

Conventions: identical to SPEC-DASHBOARD §3 variables plus:

- `include_local`: custom variable, options `include : yes` /
  `exclude : no` (default `exclude`, `allValue: yes` per REQ-DASHBOARD
  FR-3.3). All score panels (p40/p47/p50) append
  `AND ('${include_local}' = 'yes' OR model NOT IN (SELECT model FROM llm_gateway.model_registry WHERE is_local = 1))`; `model_registry` is
  materialized by `res/scripts/telemetry/sync-model-registry.sh` (`make
  gw-sync-model-registry`) from `conf/providers/*.yaml` `local: true`
  flags. Migrated timing (2026-09-17) also lights the speed and avg-latency
  panels for all models: the migration writes `duration_ms` /
  `ttft_content_ms` from opencode `time.completed` + first output part
  (text/reasoning/tool) timestamps, and `upstream_response_time_s =
  duration_ms / 1000` (the part-type rule is §3.1 of SPEC-STATS-MIGRATION).
  Historical rows already migrated under
  the old first-non-reasoning rule are repaired in place without re-pricing by
  `make gw-backfill-migrated-ttft APPLY=1` (SPEC-STATS-MIGRATION §6.1); live
  provider rows with the same thinking-latency inflation are repaired by
  `make gw-backfill-ttft-reasoning APPLY=1` (`res/scripts/backfill/backfill-ttft-reasoning.sh`).
- Relevance gate CTE used by every per-model query:
```sql
WITH gated AS (
  SELECT model FROM llm_gateway.usage_log
  WHERE $__timeFilter(timestamp) AND model != ''
  GROUP BY model HAVING count() >= 100
)
```

### Panel-by-panel (ids 30-48)

| ID | Panel | Query core |
|----|-------|-----------|
| 30 | Prefill Speed by Model (bargauge, p50) | `medianExactIf(prompt_tokens / nullIf(ttft_content_ms,0) * 1000, ttft_content_ms >= 100)` over `is_stream=1 AND buffered=0`, model IN gated; avg branch removed 2026-09-17 (p50 only), full fleet coverage via migrated timing; rendered with the `count:tok/s` unit so `77788.86` reads `77.79K tok/s` |
| 31 | Stream Reliability (stat ×3) | three shares of streams from gated models, all over the `is_stream=1` cohort: completed `100 * countIf(aborted=0 AND is_stream=1) / countIf(is_stream=1)`, cancels `aborted=1`, provider aborts `aborted=2`; the three sum to 100 (the completed count excludes non-stream rows, which would otherwise inflate the share) |
| 32 | (removed 2026-09-17) | Rejection-rate stat + `rejection_mode` toggle deleted by operator order: the metric was `signal_count`/`signal_weight` lexicon coverage (vader-negative + frustration + profanity hits on follow-up messages, 37.39% window rate) presented as "User Rejection Rate" while explicit `user_rejections` events measure 1.21% on the same window; explicit rejections remain in the p47 card hover (`rej`) and p42 |
| 33 | (removed 2026-09-17) | Baseline-vs-reactive + signed-net chart deleted: the baseline-differencing interpretation it visualized was retired with the absolute-rate rejection metric (§6.1); the p47 card hover (`rej`) is the decomposition now |
| 34 | Top rejection terms (table) | merged profane + frustration table, `arrayJoin(profane_terms) AS term, count()` … `ORDER BY count DESC LIMIT 15`, censored |
| 35 | (removed 2026-09-17) | Signals-over-time panel deleted: heavy per-bucket query, dubious reader value; p33 + p42 cover the time dimension |
| 36 | Wasted tokens & cost (stat) | `sum(if(aborted>0, completion_tokens, 0))` **plus rejected tool calls**: `lagInFrame` of the generation preceding a marker-bearing request (`user_rejections + rule_denials + guard_blocks > 0`, same session) with `prev_ab = 0` so aborted generations are never double-counted; the same attribution adds `prev_cost`, so waste $ covers both sources; B/M/K compact token strings; `$` exact waste cost |
| 37 | Session depth by model (bargauge) | messages per `session_id` from request_log, avg per model, gated |
| 38 | (removed 2026-09-17) | Model-switch timeseries deleted: it cannot discern a mid-session switch caused by a usage limit from one caused by user decision, so the per-bucket trend carried no decision value; the switch factor itself stays in the score (§6.2) and its per-model value is visible in the p47 card hover (`sw`) |
| 39 | (removed 2026-09-17) | Historical decode proxy deleted: migrated `duration_ms`/`ttft_content_ms` make native per-message timing dominate |
| 40 | **Overall Score leaderboard** (bargauge) | §6.2 composition; one row per qualifying model, verdict-colored bands ≥70/40, "behavioral heuristic" annotation; honours `include_local` |
| 41 | (removed 2026-09-19) | Scorecard table deleted by operator order: the p47 score cards' hover decomposition carries the same per-construct breakdown (rates + indices + PAI + friction) in card form, making the flat table redundant; merged-cell/wrapText requirements retired with it |
| 42 | **Friction rate** (stacked timeseries) | per model per day (`toStartOfDay`): `100 × (guard_blocks + user_rejections + rule_denials) / count()`, split by class (three series), volume-weighted within the day so quiet hours do not inflate the rate, `HAVING count() >= 5`, description notes lower-bound + quoting caveats; the three refIds carry `byFrameRefID` `displayName` overrides (Guard blocks / User rejections / Rule denials) so neither legend nor tooltip leaks the raw `A`/`B`/`C` prefixes |
| 43 | **Top guard rules** (table/bar) | `arrayJoin(guard_rules) AS rule, count()` … `ORDER BY count DESC LIMIT 15` |
| 47 | **Score cards** | same score-family query as p40, single query with card-friendly aliases (`model, verdict, score, pai, reqs, rej, sw, canc, ab, fric`; rates pre-formatted as `x% (idx y)` strings in SQL); one flat card per model with a verdict-colored score number (good/mixed/poor), the model name, `PAI x · N requests`, and a plain border; hovering flips the card to a CSS-only overlay carrying the full decomposition (each rate with its index, PAI, friction) without clipping; the intro card and the hover face MUST state Overall = 100 * sqrt(PAI * Reliability), define PAI and Reliability with their goalposts, the 70/40 bands, the request gate and an index scale (1 best, 0.05 floor, no data 0.5); the intro card MUST also define friction in plain words (guard blocks + user rejections + rule denials per 100 requests) and mark it as context, not scored; the hover face MUST label friction with its unit and state that it is not part of Overall; the hover face MUST render legibly on both themes; honours `include_local`; gridPos h=18 |
| 44 | Decode Speed by Model (bargauge, p50) | `medianExactIf(completion_tokens / nullIf(duration_ms − ttft_content_ms, 0) * 1000, duration_ms − ttft_content_ms >= 100)` over `is_stream=1 AND buffered=0`, p50 only since 2026-09-17; buffered deliveries have no decode window and are excluded (p49 owns their rate); rendered with the `count:tok/s` unit so the rate is abbreviated like the graphs |
| 45 | Cost & Time per Completed Response (stat, avg) | `sumIf(cost, aborted=0) / countIf(aborted=0)`, `avgIf(duration_ms, aborted=0 AND duration_ms > 0) / 1000`, completed count (compact B/M/K); explicitly labeled averages (budget math needs means; p50 lives on the speed panels) |
| 48 | Stream Responsiveness (stat ×4) | over `is_stream=1 AND ttft_content_ms > 0`, model IN gated: `round(quantileIf(0.5)(ttft_content_ms, buffered=0))` and p95 (ms), goodput `round(countIf(ttft_content_ms <= 2000 AND buffered=0) * 100.0 / nullIf(countIf(buffered=0),0), 1)` (%), plus `Buffered (%)` = `countIf(buffered=1) * 100.0 / count()` over all streams so the excluded share is visible; streams with no recorded TTFT are excluded |
| 49 | Request Throughput (non-stream delivery, bargauge, p50) | `medianExactIf(completion_tokens / nullIf(duration_ms,0) * 1000, duration_ms >= 100 AND completion_tokens > 0)` over `(buffered=1 OR is_stream=0)`, model IN gated; whole-request rate (includes prompt processing), a lower bound on decode speed, never labeled as decode; `count:tok/s` unit |

All queries filter `${api_key:singlequote}` where key-scoped and
`${model:singlequote}` where model-scoped, per REQ-DASHBOARD FR-3.4. New
dashboard refresh stays 5s (reads are tiny aggregates over
`request_signals`/`usage_log`).

### 7.1 Scheduling (REQ NFR-1.6)

`res/systemd/templates/gateway-usefulness-crunch.service.j2` (Type=oneshot,
runs `res/scripts/telemetry/crunch-usefulness.sh --days 1` as the deploy user with
`CLICKHOUSE_HOST=localhost`, `EnvironmentFile=.env`, and
`Environment=PODMAN_PATH={{ podman_path }}`) + `gateway-usefulness-crunch.timer.j2`
(`OnCalendar=*-*-* 00:00:00`, `Persistent=true` to catch missed runs after
downtime, `Unit=` bound, `RandomizedDelaySec=300`). `make
gw-crunch-usefulness` runs the script directly (manual/same code path);
`make gw-install-crunch-timer` renders and enables the maintenance timers via
`res/scripts/lifecycle/gateway-systemd.sh timers`.

The model-attribution drift guard is scheduled the same way:
`gateway-model-attribution-check.service.j2` runs
`res/scripts/cost/fix-model-attribution.sh --check` (read-only) and
`gateway-model-attribution-check.timer.j2` fires daily at 06:00
(`Persistent=true`, `RandomizedDelaySec=300`). A nonzero exit lands in the
journal, so an attribution regression is caught instead of shrinking the
score's denominators unnoticed. `make gw-check-model-attribution` runs it
on demand.

The maintenance units (`gateway-usefulness-crunch`, `gateway-ch-backup`,
`gateway-model-attribution-check`)
are rendered from those templates by `res/scripts/lifecycle/gateway-systemd.sh` alongside
`gateway-compose.service` (NFR-1.6: scheduling ships with deployment
automation; the Makefile target uses the same rendering path, no file copies).
Two unit settings are deliberately absent, because the host runs the
`host-exec` shell-guard class whose `/bin/bash` file capability the kernel
ignores/obstructs under them, making the guard refuse (exit 3):
`NoNewPrivileges` (host-exec requires NNP=0 per SPEC-GIT-GUARD-DEPLOYMENT)
and `PrivateTmp`. `PODMAN_PATH` is injected so the scripts run the sanctioned
CI podman binary rather than the unapproved `/usr/local/bin/podman` wrapper.
`tests/config/test_systemd_units.sh` guards all of this.

REQ-DASHBOARD FR-1.1 amendment (3→5 dashboards, +15 panels) lands in the
same MR as the dashboard JSON.

## 8. Tests

| Test | What |
|------|------|
| `tests/lua/test_usefulness_cruncher.lua` | runs under container luajit like `tests/config/test_model_registry.sh`; cases: exact/fuzzy profanity (`fuuuck`, `useles`), phrase trigram hits ("thats not what i asked for"), 15-occurrence weighting, dedup precedence, canonicalization, TSV escaping round-trip, `parsed=0` passthrough |
| `tests/lua/test_sse_usage_lib.lua` | `has_content` on first content delta only; reasoning_content counts; JSON-mode ttft=duration; cancel-before-first-byte row shape; `is_buffered_delivery` burst/tail/no-content/JSON/boundary cases; `content_block_start` counts under both display modes |
| `tests/config/test_clickhouse_sql.sh` | 000008 up/down idempotent; MV recreated with real ttft wiring; request_signals DDL present; 000009 friction columns; §5.2 marker expressions present in the crunch INSERT; `--rebuild` DDL extraction includes friction columns; buffered UInt8 in CREATE + idempotent ALTER |
| `tests/config/test_migrations.sh` | 000018 up adds `buffered UInt8 DEFAULT 0 AFTER duration_ms`, down drops it; 000019 up adds `purpose LowCardinality(String)` to request_log + usage_log, down drops it |
| `tests/config/test_dashboard_performance.sh` | p30/p44 `buffered=0` cohorts; p48 quantileIf + Buffered (%) percent tile; p49 non-stream cohort, tokens/duration formula, no decode window, `count:tok/s`; 7-panel inventory |
| `tests/integration/test_crunch_idempotency.sh` | seed window via `seed-clickhouse-dashboard-data.sh` pattern; run cruncher twice; `SELECT * ORDER BY request_id` byte-identical; concurrent `flock` run safe |
| `tests/config/test_dashboard_experience.sh` | structure via `dashboard_assert.sh`; `rejection_mode` + p32 absent (removed 2026-09-17); gate CTE `>= 100` present in every per-model rawSql; no `req_body` reference in any rawSql; score panel carries the weights CTE + verdict thresholds + <2-model NULL guard; friction panels reference the three marker columns; panels 40-43 present |
| `tests/integration/test_usefulness_queries.sh` | synthetic rows: denominator discipline (per-model), sparse-bucket NULL, no-cap raw sums, binary/instances equivalence on known data, signed-net math, marker-count correctness on seeded bodies containing all four marker classes |

All wired into `tests/run_all.sh` stages and gated by `make check`.

## 9. File Map

| File | Purpose |
|------|---------|
| `plugins/custom/sse-usage.lua`, `plugins/custom/sse_usage_lib.lua` | TTFT/duration stamps, last-chunk stamp, buffered-delivery classification |
| `conf/sql/migrations/000018_add_buffered_flag.{up,down}.sql` | usage_log.buffered column |
| `res/scripts/backfill/buffered.sh` + `conf/sql/ops/backfill-buffered/*` | idempotent historical burst classification (`make gw-backfill-buffered`) |
| `conf/sql/migrations/000019_add_request_purpose.{up,down}.sql` | request_log.purpose + usage_log.purpose columns |
| `res/scripts/backfill/moderation-purpose.sh` + `conf/sql/ops/backfill-moderation-purpose/*` | idempotent historical moderation tagging by the moderator_verdict protocol marker (`make gw-backfill-moderation-purpose`) |
| `conf/sql/migrations/000008_add_ttft_duration.{up,down}.sql` | usage_log columns + MV recreation |
| `conf/sql/clickhouse-init.sql` | same, initdb path |
| `conf/profanity/en.txt`, `vader-negative.txt`, `frustration-phrases.txt`, `fuzzy-blocklist.txt` | vendored dictionaries (snapshots; blocklist generated) |
| `res/scripts/telemetry/update-dictionaries.sh` | dictionary refresh + blocklist generation |
| `res/scripts/telemetry/crunch-usefulness.sh` | orchestrator |
| `res/scripts/cost/fix-model-attribution.sh` + `conf/sql/ops/fix-model-attribution/*` | idempotent three-table (request_log/usage_log/billing_ledger) model-identity fixer: shadow copy -> row-count verify -> EXCHANGE, registry canonicalization, `billing_ledger_mv` drop/recreate from `mv-create.sql`; `--check` runs `drift-check.sql` read-only and exits nonzero on any cross-table/signal disagreement or garbage raw |
| `res/scripts/usefulness/cruncher.lua` | matching core (pure stdlib Lua) |
| `conf/grafana/dashboards/gateway-model-experience.json` + `gateway-model-performance.json` | dashboards |
| `Makefile` | `gw-update-dictionaries`, `gw-crunch-usefulness` targets |
| `tests/…` | per §8 |

## 10. Implementation Status

| Component | Status | Evidence |
|-----------|--------|----------|
| TTFT/duration capture | Implemented | plugins/custom/sse-usage.lua, sse_usage_lib.lua; tests/lua/test_sse_usage_lib.lua (content_detection_tests) |
| Migration 000008 + MV wiring | Implemented | conf/sql/migrations/000008_add_ttft_duration.{up,down}.sql; conf/sql/clickhouse-init.sql |
| Dictionaries vendored + refresh target | Implemented | conf/profanity/*; res/scripts/telemetry/update-dictionaries.sh; make gw-update-dictionaries |
| Cruncher (shell + Lua) | Implemented | res/scripts/telemetry/crunch-usefulness.sh, res/scripts/usefulness/cruncher.lua; make gw-crunch-usefulness |
| request_signals table | Implemented | migration 000008 + conf/sql/clickhouse-init.sql |
| systemd timers (daily maintenance) | Implemented | res/systemd/templates/gateway-{usefulness-crunch,ch-backup}.{service,timer}.j2; rendered by res/scripts/lifecycle/gateway-systemd.sh (`timers`) + make gw-install-crunch-timer |
| model experience + performance dashboards | Implemented | conf/grafana/dashboards/gateway-model-{experience,performance}.json; tests/config/test_dashboard_{experience,performance}.sh |
| Tests | Implemented | tests/lua/test_usefulness_cruncher.lua; tests/integration/test_crunch_idempotency.sh; extended test_clickhouse_sql.sh, test_grafana_provisioning.sh, dashboard_assert.sh |
| Friction telemetry (§5) | Implemented | migration 000009 + crunch INSERT expressions + panels 42-43; live backfill 2026-09-16 |
| Usefulness Score (§6) | Implemented | panels 40-41 + weights CTE; 12 models scored live |
| Readability refinements (REQ FR-10.2/3/4/5) + 2026-09-17 operator pass | Implemented | threshold bands (p31/p40); p50-only speed panels (p30/p44) with full fleet coverage via migrated timing; rejected-tool-call waste in p36 (lagInFrame prev-generation attribution, no double count); p45 standalone completed-response averages; scorecard %/index merged cells under expanded wrap-enabled headers; p35 signals-over-time, p33 baseline-vs-reactive and p38 model-switch timeseries removed (baseline differencing retired; switch cause is indiscernible); include_local toggle (p40/p47) backed by `model_registry` (`make gw-sync-model-registry`); tiered layouts: experience: 40/37 → 47 → 34/42/43; performance: 30/44 → 31/36/45 |
| rejection_mode + p32 removal (operator order 2026-09-17) | Implemented | the mode toggle and its only consumer panel deleted from `gateway-model-experience.json` (layout: 40/41 → 37 full-width → 34/42/43): the metric was lexicon coverage (37.39% window rate) presented as "User Rejection Rate" while explicit `user_rejections` events measure 1.21% on the same window; REQ FR-5.1 struck, tests updated |
| Score cards p47 (operator order 2026-09-19) | Implemented | flat design cards replace the same-day node-graph trial ("superbad"): Business Text panel, `renderMode: allRows`, one score-family query with pre-formatted rate/index strings; verdict-colored accent + score headline + PAI/requests per card, CSS-only hover popover with the full decomposition; sanitization left on; SQL sanity-checked live (10 models, HTTP 200); plugin preinstalled via `GF_PLUGINS_PREINSTALL` in both compose files (bare IDs  -  the env var has no `id:version` pin syntax; a colon-pinned token is treated as the whole plugin ID and the catalog 404s it); test_grafana_provisioning.sh panel-count drift (6/6/30/22) fixed to 7/7/31/23 |
| Scorecard table p41 removed (operator order 2026-09-19) | Implemented | the p47 score cards replace the table outright; cards move full-width under the headline pair (40/37 → 47 → 34/42/43), session depth (p37) moves up beside the bargauge; 6 panels / 6 CH / 30 total / 22 api_key assertions updated; tests 68/75 renormalized (p41 blocks deleted) |
| Score cards to top (operator order 2026-09-21) | Implemented | p47 moved to the very top, full-width and alone above the score / session-depth pair (layout: 47 → 40/37 → 34/42/43) so it leads the dashboard; card width 232px → 244px (~5% wider); panel-order/grouping test updated |
| Friction row + readable score cards (operator order 2026-09-22) | Implemented | p42 friction rate moved to its own full-width row between the score/session-depth pair and the detail tables (layout: 47 → 40/37 → 42 → 34/43; p34/p43 widened 8 → 12 columns); p47 gains a how-to-read intro card defining Overall, PAI and Reliability, the verdict bands and the request gate; the hover popover labels are spelled out (PAI (adherence), Your rejections, Switched away, Your cancels, Provider aborts, Friction /100) with the formula in the header and an index footer, and cards grow to 205px (h=18) so the full popover fits unclipped; hover overlay gets a white-theme background via `body.theme-light & .gw-pop` since the `--grafana-*` tokens never resolve; p42's friction legend/tooltip gets `byFrameRefID` display names so the raw `A`/`B`/`C` refIds no longer show; panel-order/grouping, intro, hover-theme and legend-name assertions added; intro reworded as a short scannable definition list and the per-verdict colored borders (card top accents, intro left accent) removed for the plain-border aesthetic; p42 buckets switched from hourly to daily (`toStartOfDay`, volume-weighted) so sparse hours no longer pin the axis; daily-bucket and no-colored-border assertions added; 2026-11-07: intro card and tooltip rewritten as short sentences and now define every term (Overall, PAI, Reliability, index, goalpost, bands, friction); friction labelled with its per-100-requests unit and marked not scored on the hover face; plain-language-definition and unit assertions added to test_dashboard_experience.sh |
| Stream reliability + TTFT (operator order 2026-09-22) | Implemented | p31 renamed "Stream Reliability" and gains a completed share (`aborted=0 AND is_stream=1` over the `is_stream=1` cohort) so the three outcomes read as one 100% split; new p48 "Stream Responsiveness (TTFT)" stat added (TTFT p50/p95 + goodput within 2s); p30/p44 token speeds now use the `count:tok/s` unit so `77788.86` renders `77.79K tok/s`; layout 30/44 → 31/48 → 36/45; panel-count assertions 5→6 (total 32→33, api_key 22→23); follow-up same day: p31 outcomes stacked vertically, the waste/cost pair swapped (p45 left, p36 right), the speed values sized to 12px so the bars keep clear separation from the value text, and the waste tiles colored red (`#f25f5c`) to mark them as loss |

| Crunch timer + truncated-body attribution fix (2026-09-27) | Implemented | the nightly cruncher had never succeeded: the unit carried `NoNewPrivileges=true` (and `PrivateTmp`), and under the host-exec shell guard both settings made the guard refuse its `/bin/bash` file-capability exec (exit 3), so `request_signals` stopped at the last manual crunch (2026-09-24); the script then also needed `PODMAN_PATH` to avoid the unapproved `/usr/local/bin/podman`. The maintenance units are now templated (`res/ansible/templates/*.j2`), rendered and enabled by `res/ansible/compose.yml` (also via `make gw-install-crunch-timer --tags timers`), with NNP/PrivateTmp omitted and PODMAN_PATH injected. Over-cap request attribution is fixed at the source: `sse-usage.access` decodes the full request body via `core.request.get_request_body_table` (the prior `core.request.get_body()` call returns a raw string, so the old table branch never ran) and publishes `ctx.var.sse_model`/`sse_stream`; the global http-logger `log_format_extra` plugin_metadata (in etcd, seeded from the top-level `plugin_metadata` block in `conf/apisix.yaml` by `res/scripts/lifecycle/seed-routes.sh`) adds them to every log entry; Vector reads the structured fields instead of re-parsing the 256 KiB-truncated body, so those requests count under the right model with `parsed=0`/zero signals (FR-2.7). The generated VRL canonicalization was also corrected (the `??` operator does not default on null) so a model absent from the registry canonicalizes to its last segment instead of `''`. New `tests/config/test_systemd_units.sh`; extended `tests/config/test_vector_toml.sh`, `test_config_yaml.sh`; live backfill reapplied |
| Buffered-delivery classification (2026-11-28) | Implemented | the Anthropic coding-plan upstream delivers whole responses in one burst when `thinking.display: "summarized"` is requested (burst share jumped ~3% -> ~90% at the thinking-display rollout), so decode windows collapsed and tok/s vanished. Two-part fix: (1) thinking-display removed from `relay-anthropic-coding-plan` (REQ-PROVIDER-ANTHROPIC FR-2.6) so subscription traffic streams again; (2) explicit `buffered` classification at capture (FR-1.9-1.11): last-chunk stamp + `is_buffered_delivery` (100 ms burst window), migration 000018, idempotent backfill excluding migrated `ocm_` rows; p30/p44/p48 read `buffered=0` only, p48 gains Buffered (%), new p49 reports whole-request throughput for `buffered=1 OR is_stream=0` without ever faking a decode window. Capture also counts Anthropic `content_block_start` as generation start (FR-1.2) so `display: omitted` streams keep a first-token TTFT; `make gw-backfill-ttft-reasoning APPLY=1` repaired 22,090 historical thinking streams (remaining=0) |
| Moderation-purpose exclusion (2026-11-29) | Implemented | moderation/classification calls distorted model experience metrics (luna/minicpm classifier traffic counted as agent experience). Deterministic source tag, no model/key heuristics (§2.5): the moderator sends `x-gateway-purpose: moderation` on every classifier call (`classificationHeaders` in `workspace/moderator/src/generate.ts`, unit-tested), vector + sse-usage persist it into `request_log.purpose` / `usage_log.purpose` (migration 000019), every experience/performance panel and the cruncher fetch-window filter `purpose != 'moderation'`, cost dashboards untouched. Historical rows tagged by the moderator's wire-protocol marker (`moderator_verdict` tool in the persisted body): `make gw-backfill-moderation-purpose APPLY=1` tagged 19,476 request_log + 17,646 usage_log rows (remaining=0); `request_signals` fully recomputed over the retained range with the exclusion. Shared template variables unchanged (five-dashboard byte-identity invariant) |
| One-shot session gate (2026-11-29) | Implemented | single-request sessions counted as "stayed" in the switch denominator and fed cancel/abort rates, inflating scores for one-shot-heavy models (minicpm5-1b benchmarks). p40/p47 `sess` now `HAVING count() >= 2`; `spd` joins `usage_log` → `request_log` into the same session set; applies to all models, query-time only (no signal change, no re-crunch). Live 30-day check: grok-4.7 switch 29.41% → 50% (Overall 25.7 → 23.3), deepseek-v4.1-flash 19.23% → 20%. §6.1 + four test assertions |
| Benchmark-purpose exclusion (2026-11-29) | Implemented | synthetic benchmark traffic (llamafile transcript-classifier replays + input_tokens probes) is not agent experience. Purpose taxonomy gains `benchmark`; all experience/performance panels + crunch fetch now `purpose NOT IN ('moderation', 'benchmark')`. Historical rows tagged by deterministic wire markers (classifier task prompt in body; benchmark-only input_tokens URI): `make gw-backfill-benchmark-purpose APPLY=1` tagged 22,719 request_log + 10,322 usage_log rows and dropped their signals via targeted lightweight delete (remaining=0, signals_left=0; request_signals 290,351 → 267,700). No full re-crunch. §2.5 + panel-filter test regex updated |
| No-evidence gate (2026-11-29) | Implemented | models with zero follow-up requests scored ~85 off neutral 0.5 factors (minicpm5-1b after benchmark exclusion). Operator order: drop them entirely. p40/p47 `sig` now `HAVING countIf(is_followup = 1) > 0`; ifNull neutral kept for other factors. §6.1 + two test assertions |
| Score v2 retention-anchored (AUDIT-SCORING-2026-11-29, Option A) | Implemented | fact table `session_model_facts` (migration 000020, `make gw-build-session-facts`) + learned weights `scoring_model_weights` (migrations 000021/000022 incl. stored MoM EB prior, `make gw-fit-score-model` / `gw-refit-score`, weekly `gateway-score-refit.timer`). L2 logistic on the 7-day return label, time-split holdout, calibration deciles + sensitivity recorded. New p50 table: EB-shrunk factor rates with 95% CIs, score CI + interval-overlap tiers, cause-specific per-transition switch hazard, evidence flags, observed-vs-predicted return; no goalposts/neutral/floor. v1 p40/p47 kept in parallel. §6.4 + p50/migration/systemd test assertions; panel counts 6→7 |
| Tier list to top, replaces cards (operator order 2026-11-29) | Implemented | p51 moved to y=0 and p47 deleted (panel + SQL + tests); methodology intro kept above the lanes inside p51; chips uniform 168×112 with 40px icon above human-readable names (explicit map: Claude Opus 5.5, Grok 4.7, DeepSeek V4.1 Flash, …); hover popover transplanted from p47 (four rates ± CI, friction, repeat-use, sessions/turns, both themes); layout regrid 51→40/37→42→34/43→50; counts 8→7, totals 34→33, api_key 25→24 |
| Meme tier list p51 (operator order 2026-11-29) | Implemented | Business Text panel rendering the classic S/A/B/C/D/E/F tier-list grid (exact meme grade colors, black borders) from real data: tier 1→S … 7+→F using the §6.4 quality-risk CI-overlap tiers; one row per grade, empty grades render empty. Model chips carry provider icons (lobe-icons, MIT) as base64 SVG data-URIs in the panel **styles** - Grafana's `textUtil.sanitize` strips inline SVG from content HTML, but styles are not sanitized; grade classes are uppercase to match the template. Chips show name, risk % and hover title with the 95% CI; unknown providers get no icon. Icons are 40px, stacked above the chip text, and tinted per provider from `conf/grafana/provider-colors.json` (fill replaced before base64 encoding). Panel counts 7→8, totals 33→34, api_key 24→25; gate/purpose exemptions extended; p51 test block added |
| Quality-risk cards + bargauge replace v1 top (operator order 2026-11-29) | Implemented | p47 cards and p40 bargauge now carry the §6.4 quality risk (mean of four EB rates) instead of the goalpost/geometric v1 score: card headline risk % + CI + sessions, hover = four rates ± CI + friction/repeat-use context, display bands 2/8; p40 zero-based bargauge thresholds 2/8; ranked-only (≥5 sessions + follow-ups), unranked in p50. Intro card rewritten in plain language. v1 §6.1-6.2 kept as historical record. Tests: p40/p47 blocks replaced, gate/purpose exemptions extended to p40/p47, key-scope needle = fact-scan predicate |
| Quality-risk composite replaces retired retention headline (2026-11-29) | Implemented | operator review: predicted-return top-10 inverse-correlated with usage volume; the learned composite's signal was session length (AUC 0.715 → 0.536 without logturns) and repeat-use is habit, not quality. p50 headline now = equal-weight mean of the four EB-shrunk quality rates (rejection, switch hazard, cancels, aborts), lower = better; MoM prior computed in-SQL from facts; risk CI + upper-bound conservative ranking + gate + tiers kept; observed return demoted to labelled habit context. Retention fit/weights retired to audit trail (script + table kept, serving path reads neither); weekly timer now tags + facts only. Live: fable-5-2 0.78%, opus 0.94% best; kimi-k3 10.18%, glm-5.3 9.73%, big-pickle 15.86% worst; tiers 1/3/4/6/8 separate. §6.4 rewritten + p50 test block replaced |
| Score v2 ranking integrity + utility exclusion (2026-11-29) | Implemented | operator review: tiny-sample and synthetic-traffic models topped the point-estimate sort. Fixes: (1) p50 ranks by score CI lower bound, ranked-first; evidence gate `sessions >= 5 AND fu > 0`, rest unranked/flagged at bottom; (2) purpose taxonomy gains `utility` - opencode title-generator traffic faked retention (minicpm5-1b 90 sessions @ 98.9% return were title calls); `make gw-backfill-utility-purpose APPLY=1` tagged 546 request_log + 473 usage_log (remaining=0, signals_left=0); all experience/performance panels + crunch fetch + fact build exclude it; refit wrapper converges utility/benchmark tags before every rebuild; (3) MiniCPM5-1B added to the llamafile provider yaml → `is_local=1`, hidden by the default toggle. Post-cleanup fit: AUC 0.715 / Brier 0.251 (1,196 train / 125 val); logturns kept (drop → 0.536); raw-rate variant 0.771 recorded but rejected (fake-neutral flaw). Live: deepseek-v4.1-flash leads ranked list (lo 70.1, observed 90.5%); 1-4-session models unranked. §2.5/§6.4 + test regexes/assertions |
| Trailing-window rejection scan + moderator rejections (2026-11-30) | Implemented | operator order: score ALL user messages since the agent response (grouped/chained), and count automatic-moderator rejections for incomplete work. `fetch-window.sql` now builds `last_msg` from every trailing user message (reverse + `arraySlice`, element-passing `arrayMap`, materialized once → memory-bounded on huge bodies; the indexed `msgs[i]` form blew the 8 GiB query limit at 119 GiB), excludes `Automated Moderation:` verdicts from the sentiment blob, and emits a 10th input field `mod_rejections` counting the `⚠️` unfinished-work + answer-continuation verdicts (operator-required + `✅/❔/⏹️` status excluded). `cruncher.lua` `split9→split10` folds `mod_rejections` into `signal_count`; output column 12 unchanged so orchestrator/`insert-request-signals`/`insert-facts.rej_turns`/p40/p50/p51 need no edit (no migration, `dict_version` stable). Recalc: in-place full-range re-crunch (`make gw-recrunch-signals` = `crunch-usefulness.sh --days 400` + `build-session-facts.sh`), no DROP → no dashboard gap, idempotent (aligned hourly DELETE+INSERT, flock), idle CPU/IO; 1,729 windows / 283,422 rows recomputed, facts stable 1,368/1,219/26 (returned 88.38%). §3.2/§5.2/§6.1/§6.4 + lua/SQL tests |
| Provider refusal 5th factor (2026-11-30) | Implemented | operator order: count provider content-filter blocks against all conversations (a refusal fails the whole session) with equal weight. `usage_log.provider_refused` (000023) + `session_model_facts.refused` (000024); live detection in sse-usage (`event_is_refusal`: Anthropic stop_reason refusal, OpenAI finish_reason content_filter / message.refusal, content-filter error events); historical from opencode sqlite `ContentFilterError` via `make gw-backfill-provider-refused` (maps opencode session/time/model to the nearest gateway request - the 8 historical refusals are live rows, not ocm_) + migration mapping. p40/p50/p51 headline = mean of five EB rates, CI sqrt(Σvar)/5; p50 "Provider refusal rate (95% CI)" column + p51 popover row. Separate from transport aborts. Facts INSERT explicit column list (refused appended after build_version by the migration). Live: 4 refused sessions (opus-5-5 1, fable-5-2 3). §6.4 + lua/SQL/migration tests |

| Score key-scoping + historical model attribution backfill (2026-09-27) | Implemented | the score applied the `api_key` template variable only to the session-abandonment CTE, so selecting a client narrowed "Switched away" while rejections/cancels/aborts stayed fleet-wide; p40/p47 now carry the same client predicate on all four CTEs (`sig` via `request_id IN (SELECT request_id FROM request_log …)` because `request_signals` has no key column), asserted in `tests/config/test_dashboard_experience.sh`. Separately, model identity had drifted across the three telemetry tables (41,180 `request_log` rows lost `model`/`model_raw`/`stream` to the 256 KiB body cap before the metadata fix; probe markers `CONSTPROBE`/`ACCESS_NO_MODEL` and escaped/garbage raws polluted `model_raw`; a stale canonical id mapped `k3` to `kimi-k2.7-code` instead of `kimi-k3`; `usage_log`/`billing_ledger` had their own empty models). `res/scripts/cost/fix-model-attribution.sh` (idempotent three-table fixer, `make gw-fix-model-attribution APPLY=1`, dry-run by default with a shadow post-state report) rebuilds each table through its shadow copy, row-count verified before `EXCHANGE`, canonicalizing `model` from `model_raw` via the registry map and repairing raws from the sibling store (`usage_log` by `request_id`, `billing_ledger` by `event_id`). `billing_ledger_mv` is dropped and recreated from the committed `mv-create.sql` around the swap (its live `create_table_query` backslash-escapes quotes and cannot be replayed), with an exit trap; the whole tree converges on re-run. Live: `model` cross-table mismatches 26,741 → 0, garbage raws 0, empties `request_log` 41,180 → 13,325 (remaining are pre-`request-id` 2026-07 traffic), `usage_log` 82 → 31, `billing_ledger` 56 → 5, and deepseek `Switched away` 58.82% → 0% (attribution, not behaviour). The rejection-signal table was then rebuilt from the canonical DDL (`make gw-crunch-usefulness REBUILD=1 DAYS=120`: 846 hourly windows, 124,085 rows) because its `model` had been baked in by the pre-fix cruncher; stale empty models fell 30,240 → 8,103 (all pre-`request-id`), `request_signals`↔`usage_log` model disagreement fell 22,205 → 0, and the recovered attribution entered the score (all-keys deepseek 84.3 → 86.8). A read-only drift guard (`--check` running `drift-check.sql`) and a daily `gateway-model-attribution-check` timer were then added so this failure mode cannot recur unnoticed; the guard immediately found 12 historical `billing_ledger`↔`usage_log` disagreements (the same event logged as `k3` in one store and `kimi-for-coding` in the other), resolved by making `usage_log` authoritative on disagreement, after which the check returns zero |

| Anthropic Messages URI scope (2026-10-13) | Implemented | the cruncher's URI filter admitted only `/chat/completions` and `/responses`, so Claude traffic on the native routes (`/anthropic/v1/messages`, `/anthropic-coding-plan/v1/messages`, Alibaba `/apps/anthropic/v1/messages`) produced no `request_signals` rows and the score family's `sig INNER JOIN` dropped it from p40/p47 (and p34/p42/p43) entirely while it stayed visible in the `usage_log`-only cost/speed panels. `non-empty-hours.sql` and both `fetch-window.sql` branches now also match `%/v1/messages%`; Anthropic bodies already carry a top-level `messages` array + content-block parts so the existing `last_usr`/marker extraction applies unchanged (top-level `system` excluded; `tool_result`-only turns land `parsed=0`). Regression guards: `tests/config/test_clickhouse_sql.sh` asserts the URI scope in both files; `tests/integration/test_crunch_idempotency.sh` seeds a 6th `/anthropic-coding-plan/v1/messages` row and asserts it is crunched. Backfill with `make gw-crunch-usefulness REBUILD=1 DAYS=<N>` |

| Ranking gate = valid turns, not sessions (2026-12-01) | Implemented | operator review: the `sessions >= 5 AND followup_turns > 0` gate hid long single-session models (3K+ turns) while ranking a 51-turn model. Gate is now `turns >= 100` (valid agent turns) in p40/p50/p51; p50 evidence flag `unranked: <100 turns`; intro/descriptions/spec §6.4 updated. Live: deepseek-v4.1-flash-1017 (3,779 turns), deepseek-v4-flash (361), kimi-k3.1-pro (173) now ranked; big-pickle (51 turns) unranked. Tests updated |

| Monotonic tiers + sanitize-safe toggle + provider line + flash-1017 price (2026-12-01) | Implemented | operator review: (1) overlap tiers inverted risk (DeepSeek V4 Flash 6.35% in B while V4.1 Flash 5.84% in D) because wide low-sample CIs hide among better models; tiers now take a running max of the raw overlap tier in risk order (p50/p51, both raw and price-normalised), guaranteeing monotonicity; both flashes land in D. (2) Grafana sanitizer strips `<input>`, so the Normalise-for-price checkbox rendered as a bare label; replaced with sanitize-safe anchor `:target` toggle (checkbox-look via `::before`). (3) chip gains a centered thin provider line between name and risk %. (4) deepseek-v4.1-flash-1017 was unpriced ($0, absent from models.dev); alibaba-token-plan passthrough `pricing.overrides` now bills both flash snapshots at the published models.dev deepseek flash list (0.15/0.6/0.003), same as the qwen4-max subscription convention; `recalc-costs.sh` gains `--model` (Makefile `MODEL=`) and 66,145 rows were revalued (backup verified, audited, converges to 0). Tests + §6.4 updated |
| Price badge integrity - never present wrong data (2026-12-01) | Implemented | operator review: Kimi K3.1 Pro badge read $0.562 (real $6 mean / $10 out) and Qwen3.8 Max read $0 (real $4 / $6) because the p51 effective rate blended zero-cost `cost_source=unknown` rows (Kimi 154/205 rows = 79.7% of output tokens; Qwen 4/5). Fixes: (1) `qwen3.8-max` added to alibaba-token-plan passthrough `pricing.overrides` (2/6/0.25/2.5, models.dev alibaba list); catalog synced; `gw-recalc-costs SOURCE=unknown` revalued Kimi (154) + Qwen (4), backups verified, audited, converge to 0 unknown. (2) p51 `prc` now filters `cost_source != 'unknown'` so a future new model can never dilute the badge; the badge renders empty and the hover token-pricing row renders `n/a` when a model has no priced data (never a wrong $0); the price-normalised tier falls back to the fleet mean price for unpriced models. (3) `verify-pricing` guard broadened from anthropic/alibaba-only to **all** providers (free/local `big-pickle`/`beam-free`/`minicpm*` and moderation/benchmark/utility purpose excluded), closing the forward-fill gap that let Kimi's opencode-provider unknown rows slip past the hourly check (SPEC-COST-CALC §6.2). Live: Kimi $6/$10, Qwen $4/$6, guard 0. Tests: p51 prc-integrity assertion + guard-breadth assertions; make test 8/8 |
| Tier-list popover clipping, rate coloring, friction scale, intro definitions (2026-12-03) | Implemented | operator review: (1) single-chip rows matched both the first-child and last-child popover anchors, the last-child rule won and pushed the card left of the panel `overflow: hidden` container (Kimi K3.1 Pro cut in half), while bottom rows overflowed the scroll viewport; both edge rules removed and `afterRender` now clamps the popover into the intersection of all clipping ancestors, flipping up when needed. (2) The five problem-rate rows are tinted and colored apart from the context rows (`tl-pop-rate`, both themes). (3) `Friction /100` was computed per turn while labelled per 100 requests; p50/p51 now multiply by 100 (live: Opus 7.51, GLM 486.94). (4) The intro and panel description now define all five rates with numerator and denominator, the 100-turn gate, shrinkage, tier rule, context rows and scope. Tests: config assertions plus a Playwright hover-geometry check over every chip (10/10 unclipped) |
| Nightly session-facts rebuild (2026-12-04) | Implemented | operator order: the tier list read `session_model_facts`, which only the weekly refit timer rebuilt (last 11-29), so the cards lagged up to 7 days. `gateway-usefulness-crunch.service` now runs `build-session-facts.sh` as `ExecStartPost` after the nightly `--days 1` crunch; the weekly refit keeps purpose convergence. Test asserts the ExecStartPost; timers reinstalled; facts refreshed once via `make gw-refit-score` |
| Wide-CI top-tier regression (2026-12-04) | Implemented | operator review: after the nightly facts rebuild Kimi K3.1 Pro (mean 4.45%, CI 1.43..7.46) sat in S beside Opus 1.12% because the overlap rule counts only models whose whole CI is below its lower bound, and a wide CI overlaps everything. Tier predicate now `b.hi < a.lo OR a.risk > b.hi` (p50, p51 raw + price-normalised): a model also loses to any better model whose whole CI sits below its mean. Live: Kimi drops to B, S keeps Opus+Fable. Config predicate assertion plus a live pairwise invariant (no ranked model may tie or outrank a model whose hi < its mean); intro and panel description restate the rule |

## 11. References (research grounding, 2026-09-16)

- agent-native.com/docs/observability: Frustration Index: weighted
  behavioral signals → 0-100 with interpretation bands; feedback +
  satisfaction tabs alongside latency/tool-success.
- lillytechsystems.com LLM production-readiness monitoring patterns -
  golden-signals single view; user-satisfaction proxies (regeneration,
  abandonment, retry) as first-class KPIs; current-vs-baseline framing.
- futureagi.com LLM eval vs product analytics: quality+cost+outcome as
  three tiles joined on a shared session id, not collapsed into one tool.
- github.com/Daniel5569/llm-evaluation-observability-platform -
  weighted-score composites with deterministic verdict thresholds and a
  metric-by-metric scorecard (the decomposable-score pattern of §6).
