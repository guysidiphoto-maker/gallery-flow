-- Nightly purges of short-lived visitor data. Each row here is only useful for
-- minutes to a day (sessions, unlocks, search cache, rate-limit counters) but was
-- kept forever, including raw visitor IPs and selfie-search results.

-- One function so the schedule is a single job and the rules live in the repo.
CREATE OR REPLACE FUNCTION public.purge_short_lived_visitor_data()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n_sessions int; n_unlocks int; n_cache int; n_search int; n_gcode int; n_ccode int; n_ctok int;
BEGIN
  -- Viewer sessions hold the raw IP and user agent; useless once expired.
  DELETE FROM public_gallery_sessions WHERE expires_at < now() - interval '1 day';
  GET DIAGNOSTICS n_sessions = ROW_COUNT;
  DELETE FROM gallery_unlock_tokens WHERE expires_at < now() - interval '1 day';
  GET DIAGNOSTICS n_unlocks = ROW_COUNT;
  -- Selfie-search results are reused for an hour at most.
  DELETE FROM face_search_cache WHERE created_at < now() - interval '1 day';
  GET DIAGNOSTICS n_cache = ROW_COUNT;
  -- Rate-limit counters look back at most a day; a month is kept for abuse review.
  DELETE FROM rekognition_search_log WHERE created_at < now() - interval '30 days';
  GET DIAGNOSTICS n_search = ROW_COUNT;
  DELETE FROM gallery_client_code_attempts WHERE attempted_at < now() - interval '30 days';
  GET DIAGNOSTICS n_gcode = ROW_COUNT;
  DELETE FROM client_code_attempts WHERE attempted_at < now() - interval '30 days';
  GET DIAGNOSTICS n_ccode = ROW_COUNT;
  DELETE FROM client_session_tokens WHERE expires_at < now() - interval '1 day';
  GET DIAGNOSTICS n_ctok = ROW_COUNT;
  RETURN jsonb_build_object(
    'public_gallery_sessions', n_sessions, 'gallery_unlock_tokens', n_unlocks,
    'face_search_cache', n_cache, 'rekognition_search_log', n_search,
    'gallery_client_code_attempts', n_gcode, 'client_code_attempts', n_ccode,
    'client_session_tokens', n_ctok);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.purge_short_lived_visitor_data() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_short_lived_visitor_data() TO service_role;

SELECT cron.schedule(
  'purge-short-lived-visitor-data',
  '41 2 * * *',
  $$SELECT public.purge_short_lived_visitor_data()$$
);
