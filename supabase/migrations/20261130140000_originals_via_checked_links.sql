-- Originals only through checked links.
--
-- Visitors got every photo's original path, and /api/gallery-access signed any
-- path for anyone holding a viewer session of the gallery named in the path. Now
-- the original's path is returned only when the gallery delivers originals, and
-- one function decides whether a path may be signed, from the database row that
-- owns it. "web" and "high" download quality deliver the 2048px web copy.

-- Lookups by stored path (signing and the watermark endpoint).
CREATE INDEX IF NOT EXISTS images_web_preview_path_idx ON public.images (web_preview_path);
CREATE INDEX IF NOT EXISTS images_thumbnail_path_idx ON public.images (thumbnail_path);
CREATE INDEX IF NOT EXISTS images_original_path_idx ON public.images (original_path);

-- 'ok', or why not: not_found | pvt_required | unlock_required | original_not_available.
-- p_user is the signed-in caller (owners may sign anything in their galleries).
CREATE OR REPLACE FUNCTION public.storage_access_check(
  p_bucket text, p_path text, p_pvt text, p_unlock uuid, p_user uuid
)
RETURNS text
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_gid uuid; v_is_original boolean := false; g record;
BEGIN
  IF p_bucket = 'gallery-stories' THEN
    BEGIN v_gid := split_part(p_path, '/', 2)::uuid;
    EXCEPTION WHEN others THEN RETURN 'not_found'; END;
  ELSIF p_bucket = 'gallery-images' THEN
    SELECT i.gallery_id, (i.original_path = p_path AND i.web_preview_path IS DISTINCT FROM p_path)
      INTO v_gid, v_is_original
      FROM images i
     WHERE i.web_preview_path = p_path OR i.thumbnail_path = p_path OR i.original_path = p_path
     LIMIT 1;
  ELSE
    RETURN 'not_found';
  END IF;
  IF v_gid IS NULL THEN RETURN 'not_found'; END IF;

  SELECT gg.status, gg.password_hash IS NOT NULL AS has_pw, gg.delivery_settings AS ds, b.user_id AS owner
    INTO g
    FROM galleries gg JOIN businesses b ON b.id = gg.business_id
   WHERE gg.id = v_gid;
  IF NOT FOUND THEN RETURN 'not_found'; END IF;
  IF p_user IS NOT NULL AND g.owner = p_user THEN RETURN 'ok'; END IF;
  IF g.status <> 'live' THEN RETURN 'not_found'; END IF;

  IF NOT EXISTS (SELECT 1 FROM public_gallery_sessions s
                  WHERE s.token = p_pvt AND s.gallery_id = v_gid AND s.expires_at > now()) THEN
    RETURN 'pvt_required';
  END IF;
  IF g.has_pw AND NOT EXISTS (SELECT 1 FROM gallery_unlock_tokens t
                               WHERE t.token = p_unlock AND t.gallery_id = v_gid AND t.expires_at > now()) THEN
    RETURN 'unlock_required';
  END IF;
  IF v_is_original AND NOT ((g.ds ->> 'downloadsEnabled') IS DISTINCT FROM 'false'
                            AND (g.ds ->> 'downloadQuality') = 'original') THEN
    RETURN 'original_not_available';
  END IF;
  RETURN 'ok';
END;
$$;
REVOKE ALL ON FUNCTION public.storage_access_check(text, text, text, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.storage_access_check(text, text, text, uuid, uuid) TO service_role;

-- Same function as the previous migration, with the original's path withheld.
CREATE OR REPLACE FUNCTION public.gallery_get_images(
  p_gallery_id uuid, p_token uuid DEFAULT NULL, p_limit integer DEFAULT 500,
  p_offset integer DEFAULT 0, p_client_code text DEFAULT NULL
)
RETURNS SETOF images
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_private  BOOLEAN;
  v_owner    UUID;
  v_is_owner BOOLEAN;
  v_all      BOOLEAN := false;
  v_orig     BOOLEAN;
BEGIN
  IF NOT _gallery_authz(p_gallery_id, p_token) THEN RETURN; END IF;
  IF gallery_is_locked(p_gallery_id) THEN RETURN; END IF;

  SELECT (g.delivery_settings ->> 'facePrivacyMode') = 'private', b.user_id,
         (g.delivery_settings ->> 'downloadsEnabled') IS DISTINCT FROM 'false'
           AND (g.delivery_settings ->> 'downloadQuality') = 'original'
    INTO v_private, v_owner, v_orig
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE g.id = p_gallery_id;
  v_is_owner := auth.uid() IS NOT NULL AND v_owner = auth.uid();
  -- Private face mode: guests get rows only from the face-search function.
  IF COALESCE(v_private, false) AND NOT v_is_owner THEN RETURN; END IF;

  IF v_is_owner THEN
    v_all := true;
  ELSIF coalesce(btrim(p_client_code), '') <> '' THEN
    IF (SELECT count(*) FROM gallery_client_code_attempts
         WHERE gallery_id = p_gallery_id AND NOT success
           AND attempted_at > now() - interval '15 minutes') < 10 THEN
      v_all := _gallery_client_code_ok(p_gallery_id, p_client_code);
      IF NOT v_all THEN
        INSERT INTO gallery_client_code_attempts (gallery_id, success) VALUES (p_gallery_id, false);
      END IF;
    END IF;
  END IF;

  -- The original's path goes out only when the gallery delivers originals. (A photo
  -- with no separate web copy is still shown from it via web_preview_path.)
  v_orig := v_is_owner OR coalesce(v_orig, false);

  RETURN QUERY
    SELECT (jsonb_populate_record(NULL::images,
              CASE WHEN v_orig THEN to_jsonb(i) ELSE to_jsonb(i) - 'original_path' END)).*
      FROM images i
     WHERE i.gallery_id = p_gallery_id
       AND (v_all OR NOT EXISTS (
             SELECT 1 FROM gallery_hidden_images h
              WHERE h.gallery_id = p_gallery_id AND h.image_id = i.id))
     ORDER BY i.sort_order ASC, i.id ASC
     LIMIT GREATEST(0, LEAST(COALESCE(p_limit, 500), 2000))
    OFFSET GREATEST(0, COALESCE(p_offset, 0));
END;
$function$;
REVOKE ALL ON FUNCTION public.gallery_get_images(uuid, uuid, integer, integer, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.gallery_get_images(uuid, uuid, integer, integer, text) TO anon, authenticated, service_role;

