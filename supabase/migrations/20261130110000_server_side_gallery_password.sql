-- Gallery passwords enforced by the server, and the "gallery code" option retired.
--
-- Before: the dashboard had no way to set a password (set_gallery_password was
-- dropped), a password written through the settings would have been stored as
-- plain text in delivery_settings, which visitors can read, and _gallery_authz only
-- enforced a password when signed_gate_enabled was also true. "Require a gallery
-- code" was saved but never checked. No gallery in production uses either today.

-- ── 1. A password in delivery_settings is hashed and never stored ──────────
CREATE OR REPLACE FUNCTION public._galleries_guard_gate_secrets()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_pw text;
BEGIN
  IF NEW.delivery_settings IS NOT NULL AND jsonb_typeof(NEW.delivery_settings) = 'object' THEN
    IF NEW.delivery_settings ? 'password' THEN
      v_pw := nullif(btrim(coalesce(NEW.delivery_settings ->> 'password', '')), '');
      IF v_pw IS NOT NULL THEN
        IF length(v_pw) < 6 THEN RAISE EXCEPTION 'password_too_short'; END IF;
        NEW.password_hash := extensions.crypt(v_pw, extensions.gen_salt('bf', 10));
      END IF;
    END IF;
    NEW.delivery_settings := NEW.delivery_settings - 'password' - 'galleryCode' - 'requireGalleryCode';
  END IF;

  -- access_type follows the hash: 'password' only when one is set, never 'code'.
  NEW.access_type := CASE WHEN NEW.password_hash IS NOT NULL THEN 'password' ELSE 'public' END;
  NEW.signed_gate_enabled := NEW.password_hash IS NOT NULL;
  IF NEW.delivery_settings IS NOT NULL AND jsonb_typeof(NEW.delivery_settings) = 'object' THEN
    NEW.delivery_settings := jsonb_set(NEW.delivery_settings, '{accessType}', to_jsonb(NEW.access_type));
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public._galleries_guard_gate_secrets() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS galleries_guard_gate_secrets ON public.galleries;
CREATE TRIGGER galleries_guard_gate_secrets
  BEFORE INSERT OR UPDATE OF delivery_settings, password_hash, access_type, signed_gate_enabled
  ON public.galleries
  FOR EACH ROW EXECUTE FUNCTION public._galleries_guard_gate_secrets();

-- ── 2. Owner sets or clears the password ───────────────────────────────────
CREATE OR REPLACE FUNCTION public.set_gallery_password(p_gallery_id uuid, p_password text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_pw text := nullif(btrim(coalesce(p_password, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM galleries g JOIN businesses b ON b.id = g.business_id
     WHERE g.id = p_gallery_id AND b.user_id = auth.uid()
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'not_owner');
  END IF;
  IF v_pw IS NOT NULL AND length(v_pw) < 6 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'password_too_short');
  END IF;

  IF v_pw IS NULL THEN
    UPDATE galleries SET password_hash = NULL WHERE id = p_gallery_id;
    DELETE FROM gallery_unlock_tokens WHERE gallery_id = p_gallery_id;
  ELSE
    -- The trigger hashes it; existing unlocks end so the new password applies.
    UPDATE galleries
       SET delivery_settings = coalesce(delivery_settings, '{}'::jsonb) || jsonb_build_object('password', v_pw)
     WHERE id = p_gallery_id;
    DELETE FROM gallery_unlock_tokens WHERE gallery_id = p_gallery_id;
  END IF;
  DELETE FROM gallery_password_attempts WHERE gallery_id = p_gallery_id;
  RETURN jsonb_build_object('ok', true, 'has_password', v_pw IS NOT NULL);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.set_gallery_password(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_gallery_password(uuid, text) TO authenticated, service_role;

-- ── 3. Secrets never reach the settings audit or revisions ─────────────────
CREATE OR REPLACE FUNCTION public._scrub_settings_secrets()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_TABLE_NAME = 'gallery_settings_audit' THEN
    NEW.patch := NEW.patch - 'password' - 'clientCode' - 'galleryCode';
    NEW.prev_settings := NEW.prev_settings - 'password' - 'clientCode' - 'galleryCode';
  ELSE
    NEW.settings := NEW.settings - 'password' - 'clientCode' - 'galleryCode';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public._scrub_settings_secrets() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS gallery_settings_audit_scrub ON public.gallery_settings_audit;
CREATE TRIGGER gallery_settings_audit_scrub
  BEFORE INSERT OR UPDATE ON public.gallery_settings_audit
  FOR EACH ROW EXECUTE FUNCTION public._scrub_settings_secrets();
DROP TRIGGER IF EXISTS gallery_revisions_scrub ON public.gallery_revisions;
CREATE TRIGGER gallery_revisions_scrub
  BEFORE INSERT OR UPDATE ON public.gallery_revisions
  FOR EACH ROW EXECUTE FUNCTION public._scrub_settings_secrets();

UPDATE public.gallery_settings_audit SET patch = patch
 WHERE patch ?| array['password','clientCode','galleryCode']
    OR prev_settings ?| array['password','clientCode','galleryCode'];
UPDATE public.gallery_revisions SET settings = settings
 WHERE settings ?| array['password','clientCode','galleryCode'];
-- A cleanup, not an edit: keep updated_at so dashboards don't reorder.
ALTER TABLE public.galleries DISABLE TRIGGER galleries_set_updated_at;
UPDATE public.galleries SET delivery_settings = delivery_settings
 WHERE delivery_settings ?| array['password','galleryCode','requireGalleryCode']
    OR access_type = 'code'
    OR (access_type = 'password') <> (password_hash IS NOT NULL)
    OR signed_gate_enabled <> (password_hash IS NOT NULL);
ALTER TABLE public.galleries ENABLE TRIGGER galleries_set_updated_at;

-- ── 4. A password always gates images, stories and face search ─────────────
CREATE OR REPLACE FUNCTION public._gallery_authz(p_gallery_id uuid, p_token uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  has_pw   BOOLEAN;
  status_  TEXT;
  v_owner  UUID;
  ok       BOOLEAN;
BEGIN
  SELECT g.password_hash IS NOT NULL, g.status, b.user_id
    INTO has_pw, status_, v_owner
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE g.id = p_gallery_id;
  IF status_ IS NULL THEN RETURN false; END IF;
  IF auth.uid() IS NOT NULL AND v_owner = auth.uid() THEN RETURN true; END IF;
  IF status_ <> 'live' THEN RETURN false; END IF;
  IF has_pw THEN
    IF p_token IS NULL THEN RETURN false; END IF;
    SELECT EXISTS (
      SELECT 1 FROM gallery_unlock_tokens
       WHERE token = p_token AND gallery_id = p_gallery_id AND expires_at > now()
    ) INTO ok;
    RETURN ok;
  END IF;
  RETURN true;
END;
$function$;

-- ── 5. Password guessing: lock out instead of a 10-second pause ────────────
-- 5 free attempts, then 30 s, then from the 10th failure a 15-minute lock that
-- doubles every 5 further failures, capped at 4 hours. Reset by a success.
CREATE OR REPLACE FUNCTION public.verify_gallery_password(p_gallery_id uuid, p_password text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  stored_hash    text;
  gallery_status text;
  attempt_row    gallery_password_attempts%rowtype;
  is_match       boolean;
  lock_sec       integer;
  remaining      integer;
  v_token        uuid;
  v_expires      timestamptz;
begin
  if p_password is null or length(p_password) = 0 then
    return jsonb_build_object('ok', false);
  end if;

  select password_hash, status into stored_hash, gallery_status
    from galleries where id = p_gallery_id;
  if stored_hash is null or gallery_status <> 'live' then
    return jsonb_build_object('ok', false);
  end if;

  select * into attempt_row from gallery_password_attempts
    where gallery_id = p_gallery_id for update;
  if found then
    lock_sec := public._gallery_password_lock_seconds(attempt_row.failed_count);
    remaining := lock_sec - extract(epoch from (now() - attempt_row.last_attempt))::integer;
    if remaining > 0 then
      return jsonb_build_object('ok', false, 'retry_after_seconds', remaining);
    end if;
  end if;

  is_match := extensions.crypt(p_password, stored_hash) = stored_hash;

  if is_match then
    delete from gallery_password_attempts where gallery_id = p_gallery_id;
    v_expires := now() + interval '4 hours';
    insert into gallery_unlock_tokens (gallery_id, expires_at)
    values (p_gallery_id, v_expires)
    returning token into v_token;
    return jsonb_build_object('ok', true, 'token', v_token, 'expires_at', v_expires);
  end if;

  insert into gallery_password_attempts (gallery_id, failed_count, last_attempt)
       values (p_gallery_id, 1, now())
  on conflict (gallery_id) do update
     set failed_count = gallery_password_attempts.failed_count + 1,
         last_attempt = now()
  returning * into attempt_row;
  lock_sec := public._gallery_password_lock_seconds(attempt_row.failed_count);
  if lock_sec > 0 then
    return jsonb_build_object('ok', false, 'retry_after_seconds', lock_sec);
  end if;
  return jsonb_build_object('ok', false);
end;
$function$;

CREATE OR REPLACE FUNCTION public._gallery_password_lock_seconds(p_failed integer)
RETURNS integer
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT CASE
    WHEN p_failed < 5 THEN 0
    WHEN p_failed < 10 THEN 30
    ELSE least(14400, 900 * power(2, (p_failed - 10) / 5))::integer
  END;
$$;
REVOKE EXECUTE ON FUNCTION public._gallery_password_lock_seconds(integer) FROM PUBLIC, anon, authenticated;

-- ── 6. Hiding photos with a client code: same attempt limit as verifying it ─
-- Returns whether the change was made. A wrong code is recorded and answered with
-- false rather than an exception, which would roll the record back.
DROP FUNCTION IF EXISTS public.gallery_set_hidden(uuid, uuid, boolean, uuid, text);
CREATE FUNCTION public.gallery_set_hidden(
  p_gallery_id uuid, p_image_id uuid, p_hidden boolean,
  p_token uuid DEFAULT NULL, p_client_code text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_owner uuid;
  v_ok    boolean;
BEGIN
  IF NOT _gallery_authz(p_gallery_id, p_token) THEN RETURN false; END IF;
  SELECT b.user_id INTO v_owner
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE g.id = p_gallery_id;

  IF NOT (auth.uid() IS NOT NULL AND v_owner = auth.uid()) THEN
    IF (SELECT count(*) FROM gallery_client_code_attempts
         WHERE gallery_id = p_gallery_id AND NOT success
           AND attempted_at > now() - interval '15 minutes') >= 10 THEN
      RETURN false;
    END IF;
    v_ok := _gallery_client_code_ok(p_gallery_id, p_client_code);
    IF NOT v_ok THEN
      INSERT INTO gallery_client_code_attempts (gallery_id, success) VALUES (p_gallery_id, false);
      RETURN false;
    END IF;
  END IF;

  IF p_hidden THEN
    INSERT INTO gallery_hidden_images (gallery_id, image_id)
    SELECT p_gallery_id, p_image_id
     WHERE EXISTS (SELECT 1 FROM images WHERE id = p_image_id AND gallery_id = p_gallery_id)
    ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM gallery_hidden_images
     WHERE gallery_id = p_gallery_id AND image_id = p_image_id;
  END IF;
  RETURN true;
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.gallery_set_hidden(uuid, uuid, boolean, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.gallery_set_hidden(uuid, uuid, boolean, uuid, text) TO anon, authenticated, service_role;

-- ── 7. Gallery metadata for visitors: no internal or secret columns ────────
-- Production body plus: more columns removed, the retired code keys removed, and
-- for a password gallery the cover is withheld from visitors until E makes files private.
CREATE OR REPLACE FUNCTION public.gallery_get_meta(p_gallery_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  result JSONB; status_ TEXT; ds JSONB; logo TEXT; has_pw BOOLEAN;
  v_owner UUID; v_bk JSONB; v_brand JSONB := NULL; v_is_owner BOOLEAN;
BEGIN
  SELECT g.status, (g.password_hash IS NOT NULL), b.user_id
    INTO status_, has_pw, v_owner
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE g.id = p_gallery_id;
  IF status_ IS NULL THEN RETURN NULL; END IF;
  v_is_owner := auth.uid() IS NOT NULL AND v_owner = auth.uid();
  IF status_ <> 'live' AND NOT v_is_owner THEN
    RETURN NULL;
  END IF;

  SELECT (to_jsonb(g)
          - 'password_hash' - 'client_id' - 'client_code_hash' - 'demo_ip_hash'
          - 'rekognition_collection_id' - 'face_index_error' - 'last_publish_error'
          - 'one_time_order_ref' - 'local_id' - 'last_upload_resume_at'
          - 'original_failed_count')
    INTO result
    FROM galleries g WHERE g.id = p_gallery_id;

  ds := result -> 'delivery_settings';
  IF ds IS NULL OR jsonb_typeof(ds) <> 'object' THEN ds := '{}'::jsonb; END IF;
  ds := ds - 'password' - 'clientCode' - 'galleryCode' - 'requireGalleryCode';
  IF has_pw AND NOT v_is_owner THEN
    ds := ds - 'coverImagePath' - 'coverImageUrl' - 'coverImageId';
  END IF;
  logo := ds ->> 'logoUrl';
  IF logo IS NOT NULL AND (logo LIKE '/Users/%' OR logo LIKE '/home/%' OR logo LIKE '/var/%' OR logo ~ '^[A-Za-z]:\\') THEN
    ds := ds - 'logoUrl';
  END IF;

  SELECT b.brand_kit INTO v_bk
    FROM galleries g JOIN businesses b ON b.id = g.business_id
   WHERE g.id = p_gallery_id;
  IF v_bk IS NOT NULL AND COALESCE((v_bk ->> 'apply_to_galleries')::boolean, false) THEN
    v_brand := jsonb_strip_nulls(jsonb_build_object(
      'accentHex',   v_bk -> 'colors'     ->> 'accent',
      'headingFont', v_bk -> 'typography' ->> 'heading_family',
      'bodyFont',    v_bk -> 'typography' ->> 'body_family',
      'logoUrl',     v_bk -> 'logo'       ->> 'url',
      'appearance',  v_bk ->> 'appearance'
    ));
  END IF;

  result := jsonb_set(result, '{delivery_settings}', ds)
            || jsonb_build_object('has_password', has_pw, 'brand', v_brand);
  RETURN result;
END
$function$;

CREATE OR REPLACE FUNCTION public.gallery_get_published_snapshot(p_gallery_id uuid)
 RETURNS TABLE(revision_id uuid, revision_index integer, settings jsonb, section_data jsonb, name text, status gallery_status, access_type text, event_date date, event_type text, event_location text, created_at timestamp with time zone)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT
    r.id, r.revision_index,
    CASE WHEN g.password_hash IS NOT NULL
              AND NOT (auth.uid() IS NOT NULL AND b.user_id = auth.uid())
         THEN r.settings - 'clientCode' - 'password' - 'galleryCode' - 'requireGalleryCode'
                         - 'coverImagePath' - 'coverImageUrl' - 'coverImageId'
         ELSE r.settings - 'clientCode' - 'password' - 'galleryCode' - 'requireGalleryCode'
    END,
    r.section_data, r.name, r.status, g.access_type,
    r.event_date, r.event_type, r.event_location, r.created_at
    FROM public.galleries g
    JOIN public.businesses b ON b.id = g.business_id
    JOIN public.gallery_revisions r ON r.id = g.published_revision_id
   WHERE g.id = p_gallery_id
     AND g.published_revision_id IS NOT NULL
     AND (g.status = 'live'::gallery_status
          OR (auth.uid() IS NOT NULL AND b.user_id = auth.uid()))
   LIMIT 1;
$function$;
