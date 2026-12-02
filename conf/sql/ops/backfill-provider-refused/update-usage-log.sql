-- backfill-provider-refused.sh: mark historical opencode content-filter
-- refusals (error.name ContentFilterError) in usage_log. Idempotent.
ALTER TABLE {{ DB }}.usage_log UPDATE provider_refused = 1 WHERE request_id IN ({{ IDS }}) SETTINGS mutations_sync = 1;