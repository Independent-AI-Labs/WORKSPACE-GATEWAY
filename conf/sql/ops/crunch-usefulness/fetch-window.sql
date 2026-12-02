-- crunch-usefulness.sh: raw rows for one aligned hourly window.
-- noqa: disable=RF02
-- SQLFluff reads ClickHouse lambda parameters (m, p, x, t) as unqualified columns.
-- last_msg concatenates ALL trailing user messages (after the last assistant
-- turn), so grouped/chained user messages are scored, not just the final one.
-- The messages array is materialized once in the inner subquery, then reversed
-- and sliced (element-passing arrayMap, never indexed re-parse) to keep memory
-- bounded on huge bodies. Moderator-injected verdicts ("Automated Moderation:")
-- are excluded from the sentiment blob (system text, not user sentiment); the
-- unfinished-work and answer-continuation verdicts are counted separately as
-- mod_rejections and folded into signal_count by the cruncher (operator-
-- required is excluded).
SELECT request_id, model, toString(ts) AS ts, if(first_asst_rev > 0, 1, 0) AS is_followup,
       guard_blocks, guard_rules_csv, user_rejections, rule_denials, mod_rejections, last_msg FROM (
    SELECT request_id, model, ts, guard_blocks, guard_rules_csv, user_rejections, rule_denials, first_asst_rev,
           arrayMap(m -> multiIf(
               JSONType(m, 'content') = 'String', JSONExtractString(m, 'content'),
               JSONType(m, 'content') = 'Array',
                 arrayStringConcat(arrayMap(
                   p -> if(JSONType(p, 'text') = 'String', JSONExtractString(p, 'text'), ''),
                   arrayFilter(p -> JSONHas(p, 'text'), JSONExtractArrayRaw(m, 'content'))), ' '),
               ''), arraySlice(rev_msgs, 1, trail_n)) AS trail_texts,
           arrayStringConcat(arrayFilter(t -> position(t, 'Automated Moderation:') = 0, trail_texts), '\n') AS last_msg,
           arrayCount(t -> position(t, 'Automated Moderation: work appears unfinished') > 0
               OR position(t, 'Automated Moderation: answer the user') > 0, trail_texts) AS mod_rejections
    FROM (
        SELECT request_id, model, ts, guard_blocks, guard_rules_csv, user_rejections, rule_denials,
               arrayReverse(msgs) AS rev_msgs,
               arrayFirstIndex(x -> x = 'assistant', arrayMap(m -> JSONExtractString(m, 'role'), rev_msgs)) AS first_asst_rev,
               if(first_asst_rev = 0, toInt64(length(rev_msgs)), toInt64(first_asst_rev) - 1) AS trail_n
        FROM (
            SELECT r.request_id AS request_id, r.model AS model, r.timestamp AS ts,
                   countMatches(b.req_body, 'BLOCKED: bash ') + countMatches(b.req_body, 'BLOCKED: ts=') AS guard_blocks,
                   arrayStringConcat(extractAll(b.req_body, '[(]([a-z][a-z0-9-]+)[)] [(]2[0-9]{3}-[0-9]{2}-[0-9]{2}T'), ',') AS guard_rules_csv,
                   countMatches(b.req_body, 'The user rejected permission to use this specific tool call') AS user_rejections,
                   countMatches(b.req_body, 'The user has specified a rule which prevents you from using this specific tool call') AS rule_denials,
                   JSONExtractArrayRaw(b.req_body, 'messages') AS msgs
            FROM {{ DB }}.request_log AS r
            INNER JOIN (
                SELECT event_id, req_body FROM {{ DB }}.request_bodies
                WHERE event_id IN (
                    SELECT event_id FROM {{ DB }}.request_log
                    WHERE timestamp >= '{{ WT0 }}' AND timestamp < '{{ WT1 }}'
                )
            ) AS b ON r.event_id = b.event_id
            WHERE r.timestamp >= '{{ WT0 }}' AND r.timestamp < '{{ WT1 }}'
              AND r.purpose NOT IN ('moderation', 'benchmark', 'utility')
              AND b.req_body != ''
              AND isValidJSON(b.req_body)
              AND JSONType(b.req_body, 'messages') = 'Array'
              AND (r.uri LIKE '%/chat/completions%' OR r.uri LIKE '%/responses%'
                   OR r.uri LIKE '%/v1/messages%')
        )
    )
)
UNION ALL
SELECT r.request_id AS request_id, r.model AS model, toString(r.timestamp) AS ts, 0 AS is_followup,
       toUInt16(0) AS guard_blocks, '' AS guard_rules_csv, toUInt16(0) AS user_rejections, toUInt16(0) AS rule_denials, toUInt16(0) AS mod_rejections, '' AS last_msg
FROM {{ DB }}.request_log AS r
LEFT JOIN (
    SELECT event_id, req_body FROM {{ DB }}.request_bodies
    WHERE event_id IN (
        SELECT event_id FROM {{ DB }}.request_log
        WHERE timestamp >= '{{ WT0 }}' AND timestamp < '{{ WT1 }}'
    )
) AS b ON r.event_id = b.event_id
WHERE r.timestamp >= '{{ WT0 }}' AND r.timestamp < '{{ WT1 }}'
  AND r.purpose NOT IN ('moderation', 'benchmark', 'utility')
  AND (r.uri LIKE '%/chat/completions%' OR r.uri LIKE '%/responses%'
       OR r.uri LIKE '%/v1/messages%')
  AND (b.event_id = '' OR b.req_body = '' OR NOT isValidJSON(b.req_body)
       OR JSONType(b.req_body, 'messages') != 'Array')
{{ LIMIT_CLAUSE }}
SETTINGS max_threads = 4, max_memory_usage = 8589934592
FORMAT TabSeparated