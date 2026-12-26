-- Stored OpenCode 2 credential of one provider.
SELECT value FROM credential
WHERE integration_id = '{{ NAME }}' LIMIT 1;
