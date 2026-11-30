-- Visitors read galleries, photos, sections, events and questionnaires only by
-- asking for a specific one (id or slug), never by listing tables.
--
-- The anonymous SELECT policies below let anyone list every live gallery of every
-- studio, with every photo row; each id found that way then opened the rest. The
-- browser and the share-preview endpoints now go through the functions in this file.
-- Signed-in client members keep their own policies (scoped to their client).

-- ── 1. Listing policies removed ────────────────────────────────────────────
DROP POLICY IF EXISTS galleries_public_live_select ON public.galleries;
DROP POLICY IF EXISTS images_public_live_select ON public.images;
DROP POLICY IF EXISTS gallery_sections_public_live_select ON public.gallery_sections;
DROP POLICY IF EXISTS stories_public_live_select ON public.stories;
DROP POLICY IF EXISTS hidden_images_public_read ON public.gallery_hidden_images;
DROP POLICY IF EXISTS image_vendor_tags_public_read ON public.image_vendor_tags;
DROP POLICY IF EXISTS "Public read active events" ON public.events;
DROP POLICY IF EXISTS "Anyone can read active questionnaires" ON public.questionnaires;
-- Responses are saved by /api/submit-questionnaire with the service role.
DROP POLICY IF EXISTS "Anyone can submit responses" ON public.questionnaire_responses;

-- ── 2. Lookups ─────────────────────────────────────────────────────────────

-- Gallery id for /:business/:gallery when the bootstrap is unavailable. Exact slug
-- first, then a name match (old links built from the gallery name).
CREATE OR REPLACE FUNCTION public.gallery_find_by_slug(p_business_slug text, p_gallery_slug text)
RETURNS uuid
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT g.id
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE lower(b.slug) = lower(p_business_slug)
     AND (g.status = 'live' OR (auth.uid() IS NOT NULL AND b.user_id = auth.uid()))
     AND (lower(g.slug) = lower(p_gallery_slug)
          OR g.name ILIKE replace(replace(replace(replace(p_gallery_slug, '\', '\\'), '%', '\%'), '_', '\_'), '-', '%'))
   ORDER BY (lower(g.slug) = lower(p_gallery_slug)) DESC, (g.status = 'live') DESC
   LIMIT 1;
$$;

-- Sections of a live gallery (or the owner's own).
CREATE OR REPLACE FUNCTION public.gallery_sections_public(p_gallery_id uuid)
RETURNS TABLE(id uuid, name text, slug text, sort_order integer, description text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT s.id, s.name, s.slug, s.sort_order, s.description
    FROM gallery_sections s
    JOIN galleries g ON g.id = s.gallery_id
    JOIN businesses b ON b.id = g.business_id
   WHERE s.gallery_id = p_gallery_id
     AND (g.status = 'live' OR (auth.uid() IS NOT NULL AND b.user_id = auth.uid()))
   ORDER BY s.sort_order;
$$;

-- Live galleries of one client for the portfolio / legacy portal pages, with a
-- cover path. Password and private-face galleries get no cover unless the caller
-- is an active member of that client.
CREATE OR REPLACE FUNCTION public.client_portal_galleries(p_client_id uuid)
RETURNS TABLE(id uuid, name text, client_name text, image_count integer,
              published_at timestamptz, delivery_settings jsonb, cover_path text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  WITH member AS (
    SELECT EXISTS (
      SELECT 1 FROM client_memberships m
       WHERE m.client_id = p_client_id AND m.auth_user_id = auth.uid() AND m.status = 'active'
    ) AS ok
  )
  SELECT g.id, g.name, g.client_name, g.image_count, g.published_at,
         coalesce(g.delivery_settings, '{}'::jsonb)
           - 'password' - 'clientCode' - 'galleryCode' - 'requireGalleryCode',
         CASE WHEN (SELECT ok FROM member)
                OR (g.password_hash IS NULL
                    AND (g.delivery_settings ->> 'facePrivacyMode') IS DISTINCT FROM 'private')
              THEN (SELECT coalesce(i.thumbnail_path, i.web_preview_path)
                      FROM images i WHERE i.gallery_id = g.id
                     ORDER BY i.sort_order LIMIT 1)
         END
    FROM galleries g
   WHERE g.client_id = p_client_id AND g.status = 'live'
   ORDER BY g.published_at DESC NULLS LAST;
$$;

-- Top picks across one client's live, open galleries (portfolio page).
CREATE OR REPLACE FUNCTION public.client_portfolio_top_picks(p_client_id uuid)
RETURNS TABLE(id uuid, gallery_id uuid, filename text, storage_path text, thumbnail_path text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT i.id, i.gallery_id, i.filename, i.web_preview_path, i.thumbnail_path
    FROM images i JOIN galleries g ON g.id = i.gallery_id
   WHERE g.client_id = p_client_id AND g.status = 'live' AND i.is_top_pick
     AND g.password_hash IS NULL
     AND (g.delivery_settings ->> 'facePrivacyMode') IS DISTINCT FROM 'private'
     AND NOT EXISTS (SELECT 1 FROM gallery_hidden_images h WHERE h.gallery_id = g.id AND h.image_id = i.id)
   ORDER BY g.published_at DESC NULLS LAST, i.sort_order
   LIMIT 200;
$$;

-- Names of the galleries holding a vendor's tagged photos.
CREATE OR REPLACE FUNCTION public.get_vendor_galleries(p_code text)
RETURNS TABLE(id uuid, name text, published_at timestamptz)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT DISTINCT g.id, g.name, g.published_at
    FROM vendors v
    JOIN image_vendor_tags t ON t.vendor_id = v.id
    JOIN galleries g ON g.id = t.gallery_id
   WHERE p_code IS NOT NULL AND length(btrim(p_code)) > 0
     AND upper(v.access_code) = upper(btrim(p_code))
     AND g.business_id = v.business_id AND g.status = 'live';
$$;

CREATE OR REPLACE FUNCTION public.get_active_event(p_event_id uuid)
RETURNS TABLE(id uuid, business_id uuid, gallery_id uuid, name text, gallery_url text,
              welcome_text text, logo_url text, is_active boolean, created_at timestamptz)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT e.id, e.business_id, e.gallery_id, e.name, e.gallery_url,
         e.welcome_text, e.logo_url, e.is_active, e.created_at
    FROM events e WHERE e.id = p_event_id AND e.is_active;
$$;

CREATE OR REPLACE FUNCTION public.get_active_questionnaire(p_id uuid DEFAULT NULL, p_slug text DEFAULT NULL)
RETURNS SETOF public.questionnaires
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT q.* FROM questionnaires q
   WHERE q.is_active
     AND ((p_id IS NOT NULL AND q.id = p_id) OR (p_id IS NULL AND p_slug IS NOT NULL AND q.slug = p_slug))
   LIMIT 1;
$$;

-- What link previews (WhatsApp, Slack…) may show: live galleries without a
-- password, an allowlist of text settings, and a first photo unless face-private.
CREATE OR REPLACE FUNCTION public.gallery_share_preview(
  p_gallery_id uuid DEFAULT NULL, p_business_slug text DEFAULT NULL,
  p_gallery_slug text DEFAULT NULL, p_section text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  g galleries%ROWTYPE; v_biz_slug text; v_biz_name text; v_bk jsonb; ds jsonb; v_first text; v_section text;
BEGIN
  IF p_gallery_id IS NOT NULL THEN
    SELECT * INTO g FROM galleries WHERE id = p_gallery_id AND status = 'live';
  ELSIF p_business_slug IS NOT NULL AND p_gallery_slug IS NOT NULL THEN
    SELECT gg.* INTO g FROM galleries gg JOIN businesses b ON b.id = gg.business_id
     WHERE lower(b.slug) = lower(p_business_slug) AND lower(gg.slug) = lower(p_gallery_slug)
       AND gg.status = 'live' LIMIT 1;
  END IF;
  IF g.id IS NULL OR g.password_hash IS NOT NULL THEN RETURN NULL; END IF;

  SELECT b.slug, b.business_name, b.brand_kit INTO v_biz_slug, v_biz_name, v_bk FROM businesses b WHERE b.id = g.business_id;
  ds := coalesce(g.delivery_settings, '{}'::jsonb);
  IF (ds ->> 'facePrivacyMode') IS DISTINCT FROM 'private' THEN
    SELECT i.web_preview_path INTO v_first FROM images i
     WHERE i.gallery_id = g.id
       AND NOT EXISTS (SELECT 1 FROM gallery_hidden_images h WHERE h.gallery_id = g.id AND h.image_id = i.id)
     ORDER BY i.sort_order LIMIT 1;
  END IF;
  IF p_section IS NOT NULL AND p_section <> 'more' THEN
    SELECT s.name INTO v_section FROM gallery_sections s
     WHERE s.gallery_id = g.id AND (s.slug = p_section OR s.id::text = p_section) LIMIT 1;
  END IF;

  RETURN jsonb_build_object(
    'id', g.id, 'name', g.name, 'slug', g.slug, 'image_count', g.image_count,
    'business_slug', v_biz_slug, 'business_name', v_biz_name,
    'section_name', v_section, 'first_image_path', v_first,
    -- The studio's public branding only (what its galleries already display).
    'brand', CASE WHEN jsonb_typeof(v_bk) = 'object' THEN jsonb_strip_nulls(jsonb_build_object(
      'logo', jsonb_strip_nulls(jsonb_build_object('url', v_bk -> 'logo' ->> 'url', 'square_url', v_bk -> 'logo' ->> 'square_url')),
      'colors', jsonb_strip_nulls(jsonb_build_object('ink', v_bk -> 'colors' ->> 'ink', 'primary', v_bk -> 'colors' ->> 'primary')),
      'voice', jsonb_strip_nulls(jsonb_build_object('tagline', v_bk -> 'voice' ->> 'tagline')),
      'typography', jsonb_strip_nulls(jsonb_build_object('weight', v_bk -> 'typography' -> 'weight', 'tracking', v_bk -> 'typography' -> 'tracking'))
    )) END,
    'settings', jsonb_strip_nulls(jsonb_build_object(
      'studioName', ds ->> 'studioName', 'galleryTitle', ds ->> 'galleryTitle',
      'galleryDescription', ds ->> 'galleryDescription', 'welcomeMessage', ds ->> 'welcomeMessage',
      'studioWebsite', ds ->> 'studioWebsite', 'logoUrl', ds ->> 'logoUrl',
      'coverImageUrl', CASE WHEN (ds ->> 'facePrivacyMode') IS DISTINCT FROM 'private' THEN ds ->> 'coverImageUrl' END,
      'coverImagePath', CASE WHEN (ds ->> 'facePrivacyMode') IS DISTINCT FROM 'private' THEN ds ->> 'coverImagePath' END))
  );
END;
$$;

DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.gallery_find_by_slug(text, text)',
    'public.gallery_sections_public(uuid)',
    'public.client_portal_galleries(uuid)',
    'public.client_portfolio_top_picks(uuid)',
    'public.get_vendor_galleries(text)',
    'public.get_active_event(uuid)',
    'public.get_active_questionnaire(uuid, text)',
    'public.gallery_share_preview(uuid, text, text, text)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon, authenticated, service_role', f);
  END LOOP;
END $g$;

-- ── 3. Photos a client hid are not sent to guests ──────────────────────────
-- The owner, and the client with their code, still get every photo. A wrong code
-- counts toward the same attempt limit as verifying it.
DROP FUNCTION IF EXISTS public.gallery_get_images(uuid, uuid, integer, integer);
CREATE FUNCTION public.gallery_get_images(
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
BEGIN
  IF NOT _gallery_authz(p_gallery_id, p_token) THEN RETURN; END IF;
  IF gallery_is_locked(p_gallery_id) THEN RETURN; END IF;

  SELECT (g.delivery_settings ->> 'facePrivacyMode') = 'private', b.user_id
    INTO v_private, v_owner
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

  RETURN QUERY
    SELECT i.* FROM images i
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

-- ── 4. Sitemap opt-in setting ──────────────────────────────────────────────
-- Same validator, with `listInSitemap` added to the boolean keys.
CREATE OR REPLACE FUNCTION public._validate_delivery_settings_patch(p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE PARALLEL SAFE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_errors JSONB := '[]'::jsonb;
  v_key    TEXT;
  v_value  JSONB;
  v_type   TEXT;
  v_text_keys CONSTANT JSONB := jsonb_build_object(
    'galleryTitle',120,'galleryDescription',500,'clientName',120,
    'welcomeMessage',500,'studioName',120,'studioWebsite',300,
    'eventLocation',120,'eventType',60,'coverImagePath',500,
    'coverImageUrl',500,'coverImageId',64,'password',120,
    'clientCode',32,'galleryCode',32,'logoUrl',300,'themeColor',32,
    'navStyle',32,'watermarkText',120,'watermarkPosition',32,
    'headingFont',60,'bodyFont',60,'language',8,'thumbnailSize',16,
    'welcomeTextAnimation',24,'welcomeAnimationSpeed',16,
    'gridDirection',8,'creditsSystem',24);
  v_oneof_keys CONSTANT JSONB := jsonb_build_object(
    'accessType',jsonb_build_array('public','password','code'),
    'downloadQuality',jsonb_build_array('web','high','original'),
    'layoutMode',jsonb_build_array('1-col','2-col','3-col'),
    'imageSpacing',jsonb_build_array('none','small','medium','wide'),
    'cornerStyle',jsonb_build_array('sharp','rounded'),
    'feedLayout',jsonb_build_array('grid','masonry','carousel','feed'),
    'welcomeStyle',jsonb_build_array('mosaic','cinematic','minimal'),
    'facePrivacyMode',jsonb_build_array('open','private'),
    'coverSource',jsonb_build_array('none','gallery_asset','custom_upload'),
    'gridSpacing',jsonb_build_array('regular','large'),
    'appearance',jsonb_build_array('editorial','light','dark'));
  v_bool_keys CONSTANT TEXT[] := ARRAY[
    'requireGalleryCode','downloadsEnabled','allowDownloads',
    'bulkDownloadEnabled','trackDownloads','showFooterCredit',
    'generateStories','autoGenerateStories','showStories',
    'faceIndexEnabled','clientHidePhotosEnabled','clientSelectionEnabled',
    'watermarkEnabled','faceRecognition','coverEnabled','listInSitemap'];
BEGIN
  IF p_patch IS NULL OR jsonb_typeof(p_patch) <> 'object' THEN
    RETURN jsonb_build_array(jsonb_build_object('key','_root','error','patch_must_be_object'));
  END IF;
  FOR v_key, v_value IN SELECT * FROM jsonb_each(p_patch) LOOP
    v_type := jsonb_typeof(v_value);
    IF v_text_keys ? v_key THEN
      IF v_type = 'null' THEN CONTINUE;
      ELSIF v_type <> 'string' THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','expected_string');
      ELSIF char_length(v_value #>> '{}') > (v_text_keys ->> v_key)::int THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','too_long');
      END IF;
    ELSIF v_oneof_keys ? v_key THEN
      IF v_type = 'null' THEN CONTINUE;
      ELSIF v_type <> 'string' THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','expected_string');
      ELSIF NOT (v_oneof_keys -> v_key) @> to_jsonb(v_value #>> '{}') THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','not_in_allowed_values');
      END IF;
    ELSIF v_key = ANY(v_bool_keys) THEN
      IF v_type NOT IN ('boolean','null') THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','expected_boolean');
      END IF;
    ELSIF v_key = 'eventDate' THEN
      IF v_type = 'null' OR (v_type = 'string' AND (v_value #>> '{}') = '') THEN CONTINUE;
      ELSIF v_type <> 'string' THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','expected_string');
      ELSE
        BEGIN PERFORM (v_value #>> '{}')::date;
        EXCEPTION WHEN OTHERS THEN
          v_errors := v_errors || jsonb_build_object('key',v_key,'error','invalid_date');
        END;
      END IF;
    ELSIF v_key = 'coverCrop' THEN
      IF v_type = 'null' THEN CONTINUE;
      ELSIF v_type <> 'object' THEN
        v_errors := v_errors || jsonb_build_object('key',v_key,'error','expected_object');
      ELSE
        DECLARE v_zoom NUMERIC; v_x NUMERIC; v_y NUMERIC;
        BEGIN
          v_zoom := (v_value ->> 'zoom')::numeric;
          v_x    := (v_value ->> 'x')::numeric;
          v_y    := (v_value ->> 'y')::numeric;
          IF v_zoom IS NULL OR v_zoom < 0.5 OR v_zoom > 4
             OR v_x IS NULL OR v_x < -100 OR v_x > 100
             OR v_y IS NULL OR v_y < -100 OR v_y > 100 THEN
            v_errors := v_errors || jsonb_build_object('key',v_key,'error','crop_out_of_range');
          END IF;
        EXCEPTION WHEN OTHERS THEN
          v_errors := v_errors || jsonb_build_object('key',v_key,'error','crop_invalid');
        END;
      END IF;
    ELSE
      v_errors := v_errors || jsonb_build_object('key',v_key,'error','unknown_key');
    END IF;
  END LOOP;
  IF jsonb_array_length(v_errors) = 0 THEN RETURN NULL; END IF;
  RETURN v_errors;
END;
$function$;
