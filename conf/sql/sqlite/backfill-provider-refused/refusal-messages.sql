SELECT id, session_id, time_created, coalesce(json_extract(data,'$.modelID'),'') FROM message WHERE json_extract(data,'$.error.name')='ContentFilterError';
