-- Forward-fill guard: recent token-carrying traffic that resolved no price
-- (cost_source=unknown) on any provider. A nonzero count means the published
-- pricing snapshot lapsed or lacks a live model id; refresh with
-- make gw-sync-providers and repair with make gw-recalc-costs. Genuinely
-- free/local models (big-pickle, beam-free, minicpm*) and non-experience
-- purpose traffic are excluded so they never raise a false drift alert.
SELECT count() AS unpriced
FROM {{ DB }}.usage_log
WHERE timestamp >= now() - INTERVAL 1 DAY
  AND cost_source = 'unknown'
  AND (prompt_tokens + completion_tokens) > 0
  AND purpose NOT IN ('moderation', 'benchmark', 'utility')
  AND model NOT IN ('big-pickle', 'beam-free')
  AND model NOT LIKE 'minicpm%'
FORMAT TabSeparated
