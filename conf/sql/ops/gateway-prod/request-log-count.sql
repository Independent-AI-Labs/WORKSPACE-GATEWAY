-- Prod verify: request_log row count (res/scripts/lifecycle/gateway-prod.sh).
SELECT count() FROM {{ DB }}.request_log
