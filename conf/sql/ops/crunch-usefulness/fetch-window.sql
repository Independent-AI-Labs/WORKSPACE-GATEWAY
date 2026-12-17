-- crunch-usefulness.sh: raw rows for one aligned hourly window.
-- noqa: disable=RF02
-- SQLFluff reads ClickHouse lambda parameters (m, p, x, t) as unqualified columns.
-- Single-pass, streaming design: filter both tables by their own timestamp
-- partitions, RIGHT JOIN streaming request bodies to the small request_log
-- metadata hash so unmatched log rows still emit unparseable output, and
-- parseable + unparseable rows come from one query. The messages array is
-- materialized once, then reversed and sliced so trailing user-message scoring
-- stays memory-bounded. System lines are excluded from the sentiment blob;
-- system pushback counts only unfinished work, answer-the-user continuation,
-- stop-verdict, and escalation.
WITH
r AS (
    SELECT event_id, request_id, model, timestamp AS ts
    FROM {{ DB }}.request_log
    WHERE timestamp >= '{{ WT0 }}' AND timestamp < '{{ WT1 }}'
        AND purpose NOT IN ('moderation', 'benchmark', 'utility')
        AND (
            uri LIKE '%/chat/completions%'
            OR uri LIKE '%/responses%'
            OR uri LIKE '%/v1/messages%'
        )
),
b AS (
    SELECT event_id, req_body
    FROM {{ DB }}.request_bodies
    WHERE timestamp >= '{{ WT0 }}' AND timestamp < '{{ WT1 }}'
),
j AS (
    SELECT
        r.event_id AS event_id,
        r.request_id AS request_id,
        r.model AS model,
        r.ts AS ts,
        if(
            b.event_id != ''
                AND b.req_body != ''
                AND isValidJSON(b.req_body)
                AND JSONType(b.req_body, 'messages') = 'Array',
            1,
            0
        ) AS parseable,
        if(b.event_id != '', b.req_body, '') AS req_body,
        countMatches(b.req_body, 'BLOCKED: bash ')
            + countMatches(b.req_body, 'BLOCKED: ts=') AS guard_blocks,
        arrayStringConcat(
            extractAll(b.req_body, '[(]([a-z][a-z0-9-]+)[)] [(]2[0-9]{3}-[0-9]{2}-[0-9]{2}T'),
            ','
        ) AS guard_rules_csv,
        countMatches(b.req_body, 'The user rejected permission to use this specific tool call') AS user_rejections,
        countMatches(b.req_body, 'The user has specified a rule which prevents you from using this specific tool call') AS rule_denials
    FROM b
    RIGHT JOIN r ON b.event_id = r.event_id
),
m0 AS (
    SELECT
        *,
        JSONExtractArrayRaw(
            if(parseable = 1, req_body, '{"messages":[]}'),
            'messages'
        ) AS msgs
    FROM j
),
m1 AS (
    SELECT
        *,
        arrayReverse(msgs) AS rev_msgs
    FROM m0
),
m2 AS (
    SELECT
        *,
        arrayFirstIndex(
            x -> x = 'assistant',
            arrayMap(m -> JSONExtractString(m, 'role'), rev_msgs)
        ) AS first_asst_rev
    FROM m1
),
m3 AS (
    SELECT
        *,
        if(
            first_asst_rev = 0,
            toInt64(length(rev_msgs)),
            toInt64(first_asst_rev) - 1
        ) AS trail_n
    FROM m2
),
m4 AS (
    SELECT
        *,
        arrayMap(
            m -> multiIf(
                JSONType(m, 'content') = 'String',
                JSONExtractString(m, 'content'),
                JSONType(m, 'content') = 'Array',
                arrayStringConcat(
                    arrayMap(
                        part -> if(JSONType(part, 'text') = 'String', JSONExtractString(part, 'text'), ''),
                        arrayFilter(part -> JSONHas(part, 'text'), JSONExtractArrayRaw(m, 'content'))
                    ),
                    ' '
                ),
                ''
            ),
            arraySlice(rev_msgs, 1, trail_n)
        ) AS trail_texts
    FROM m3
)
SELECT
    request_id,
    model,
    toString(ts) AS ts,
    if(parseable = 1 AND first_asst_rev > 0, 1, 0) AS is_followup,
    if(parseable = 1, guard_blocks, toUInt16(0)) AS guard_blocks,
    if(parseable = 1, guard_rules_csv, '') AS guard_rules_csv,
    if(parseable = 1, user_rejections, toUInt16(0)) AS user_rejections,
    if(parseable = 1, rule_denials, toUInt16(0)) AS rule_denials,
    if(
        parseable = 1,
        arrayCount(
            t -> position(t, 'Automated Moderation: work appears unfinished') > 0
                OR position(t, 'Automated Moderation: answer the user') > 0
                OR position(t, 'Automated Moderation: halt acknowledged') > 0
                OR position(t, 'stalled decisions stopped continuation') > 0,
            trail_texts
        ),
        toUInt16(0)
    ) AS system_rejections,
    if(
        parseable = 1,
        arrayStringConcat(
            arrayFilter(
                t -> position(t, 'Automated Moderation:') = 0
                    AND position(t, 'Classifier Decision (') = 0
                    AND position(t, 'System Decision') = 0
                    AND position(t, 'Moderator (user-note):') = 0,
                trail_texts
            ),
            '\n'
        ),
        ''
    ) AS last_msg
FROM m4
{{ LIMIT_CLAUSE }}
SETTINGS
    join_algorithm = 'hash',
    max_threads = 4,
    max_block_size = 16,
    max_memory_usage = 8589934592
FORMAT TabSeparated
