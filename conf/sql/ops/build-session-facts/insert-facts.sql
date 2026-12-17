-- build-session-facts.sh: session x model facts (AUDIT-SCORING Phase 1).
-- Per-transition switch attribution via lead/lag over the session timeline
-- (plain CTE, joined afterwards -- verified working on CH 24.8). Joins are
-- guarded against empty request_id fan-out (pre-request-id era rows).
-- censored: session's last request within 24h of build (may still be active).
-- returned: same key used the same model in a LATER session within 7 days
-- after this session-model's last request (the retention label).
INSERT INTO {{ DB }}.session_model_facts_shadow
    (session_id, model, key_id, first_ts, last_ts, turns, followup_turns,
     rej_turns, user_rej_turns, system_rej_turns, friction, streams, cancels,
     aborts, transitions, switch_away, arrivals, migrated_turns, censored,
     returned, refused, build_version)
WITH seq AS (
    SELECT
        session_id,
        model,
        timestamp,
        request_id,
        coalesce(nullIf(key_id, ''), nullIf(api_key_id, ''), 'unknown') AS k,
        leadInFrame(model) OVER w AS next_model,
        lagInFrame(model) OVER w AS prev_model
    FROM {{ DB }}.request_log
    WHERE session_id != '' AND model != ''
        AND purpose NOT IN ('moderation', 'benchmark', 'utility')
    WINDOW w AS (
        PARTITION BY session_id ORDER BY timestamp
        ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
    )
),
sesslast AS (
    SELECT session_id, max(timestamp) AS session_last
    FROM {{ DB }}.request_log
    WHERE session_id != ''
        AND purpose NOT IN ('moderation', 'benchmark', 'utility')
    GROUP BY session_id
),
sm AS (
    SELECT
        s.session_id AS session_id,
        s.model AS model,
        any(s.k) AS key_id,
        min(s.timestamp) AS first_ts,
        max(s.timestamp) AS last_ts,
        count() AS turns,
        countIf(s.request_id LIKE 'ocm_%') AS migrated_turns,
        countIf(s.next_model != '') AS transitions,
        countIf(s.next_model != '' AND s.next_model != s.model) AS switch_away,
        countIf(s.prev_model != '' AND s.prev_model != s.model) AS arrivals,
        countIf(g.is_followup = 1) AS followup_turns,
        countIf(g.is_followup = 1 AND g.signal_count > 0) AS rej_turns,
        countIf(g.is_followup = 1 AND g.user_signal_count > 0) AS user_rej_turns,
        countIf(g.is_followup = 1 AND g.system_rejections > 0) AS system_rej_turns,
        sum(g.guard_blocks + g.user_rejections + g.rule_denials) AS friction,
        countIf(u.is_stream = 1) AS streams,
        countIf(u.aborted = 1) AS cancels,
        countIf(u.aborted = 2) AS aborts,
        if(countIf(u.provider_refused = 1) > 0, 1, 0) AS refused
    FROM seq AS s
    LEFT JOIN {{ DB }}.request_signals AS g
        ON s.request_id = g.request_id AND s.request_id != ''
    LEFT JOIN {{ DB }}.usage_log AS u
        ON s.request_id = u.request_id AND s.request_id != ''
    GROUP BY s.session_id, s.model
),
later AS (
    SELECT
        coalesce(nullIf(key_id, ''), nullIf(api_key_id, ''), 'unknown') AS k,
        model,
        session_id,
        min(timestamp) AS first_ts
    FROM {{ DB }}.request_log
    WHERE session_id != '' AND model != ''
        AND purpose NOT IN ('moderation', 'benchmark', 'utility')
    GROUP BY k, model, session_id
)
SELECT
    sm.session_id AS session_id,
    sm.model AS model,
    sm.key_id AS key_id,
    sm.first_ts AS first_ts,
    sm.last_ts AS last_ts,
    sm.turns AS turns,
    sm.followup_turns AS followup_turns,
    sm.rej_turns AS rej_turns,
    sm.user_rej_turns AS user_rej_turns,
    sm.system_rej_turns AS system_rej_turns,
    sm.friction AS friction,
    sm.streams AS streams,
    sm.cancels AS cancels,
    sm.aborts AS aborts,
    sm.transitions AS transitions,
    sm.switch_away AS switch_away,
    sm.arrivals AS arrivals,
    sm.migrated_turns AS migrated_turns,
    if(sl.session_last > now() - INTERVAL 24 HOUR, 1, 0) AS censored,
    if(
        countIf(
            l.session_id != sm.session_id
            AND l.first_ts > sm.last_ts
            AND l.first_ts <= sm.last_ts + INTERVAL 7 DAY
        ) > 0,
        1,
        0
    ) AS returned,
    sm.refused AS refused,
    toUInt64(toUnixTimestamp(now())) AS build_version
FROM sm
LEFT JOIN sesslast AS sl ON sm.session_id = sl.session_id
LEFT JOIN later AS l ON sm.key_id = l.k AND sm.model = l.model
GROUP BY
    sm.session_id,
    sm.model,
    sm.key_id,
    sm.first_ts,
    sm.last_ts,
    sm.turns,
    sm.followup_turns,
    sm.rej_turns,
    sm.user_rej_turns,
    sm.system_rej_turns,
    sm.friction,
    sm.streams,
    sm.cancels,
    sm.aborts,
    sm.refused,
    sm.transitions,
    sm.switch_away,
    sm.arrivals,
    sm.migrated_turns,
    censored