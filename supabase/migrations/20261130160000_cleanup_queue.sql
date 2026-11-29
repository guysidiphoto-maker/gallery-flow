-- Deleting a photo, story or gallery now removes its stored files and face data.
--
-- Before, the dashboard purged files from the browser tab (missed on single-photo
-- deletes, stories and covers, and lost if the tab closed), and Rekognition face
-- data was never deleted. Deletes now queue the work in the same transaction; the
-- /api/process-cleanup cron does it through the Storage and Rekognition APIs
-- (deleting storage.objects rows alone would leave the files in place).

CREATE TABLE IF NOT EXISTS public.storage_cleanup_queue (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('object', 'prefix', 'rekognition_collection', 'rekognition_faces')),
  bucket text,
  path text,
  collection_id text,
  face_ids text[],
  created_at timestamptz NOT NULL DEFAULT now(),
  attempts integer NOT NULL DEFAULT 0,
  last_error text,
  done_at timestamptz
);
CREATE INDEX IF NOT EXISTS storage_cleanup_queue_pending_idx
  ON public.storage_cleanup_queue (created_at) WHERE done_at IS NULL;
ALTER TABLE public.storage_cleanup_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.storage_cleanup_queue FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.storage_cleanup_queue TO service_role;

-- ── Triggers (BEFORE DELETE, so face ids are still readable) ───────────────
CREATE OR REPLACE FUNCTION public._enqueue_image_cleanup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_faces text[];
BEGIN
  INSERT INTO storage_cleanup_queue (kind, bucket, path)
  SELECT DISTINCT 'object', 'gallery-images', p
    FROM unnest(ARRAY[OLD.web_preview_path, OLD.thumbnail_path, OLD.original_path]) p
   WHERE p IS NOT NULL AND p <> '';
  IF OLD.public_thumb_present AND OLD.thumbnail_path IS NOT NULL THEN
    INSERT INTO storage_cleanup_queue (kind, bucket, path)
    VALUES ('object', 'gallery-images-thumbs-public', OLD.thumbnail_path);
  END IF;
  SELECT array_agg(rekognition_face_id) INTO v_faces
    FROM image_faces WHERE image_id = OLD.id AND rekognition_face_id IS NOT NULL;
  IF v_faces IS NOT NULL THEN
    INSERT INTO storage_cleanup_queue (kind, collection_id, face_ids)
    VALUES ('rekognition_faces', OLD.gallery_id::text, v_faces);
  END IF;
  RETURN OLD;
END;
$$;

CREATE OR REPLACE FUNCTION public._enqueue_story_cleanup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF OLD.storage_path IS NOT NULL AND OLD.storage_path <> '' THEN
    INSERT INTO storage_cleanup_queue (kind, bucket, path) VALUES ('object', 'gallery-stories', OLD.storage_path);
  END IF;
  RETURN OLD;
END;
$$;

-- A gallery's folders also hold covers and files no row points at.
CREATE OR REPLACE FUNCTION public._enqueue_gallery_cleanup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_slug text;
BEGIN
  SELECT slug INTO v_slug FROM businesses WHERE id = OLD.business_id;
  INSERT INTO storage_cleanup_queue (kind, collection_id) VALUES ('rekognition_collection', OLD.id::text);
  INSERT INTO storage_cleanup_queue (kind, bucket, path)
  SELECT 'prefix', b, pref
    FROM unnest(ARRAY['gallery-images', 'gallery-images-thumbs-public', 'gallery-stories']) b,
         unnest(ARRAY[CASE WHEN v_slug IS NOT NULL THEN v_slug || '/' || OLD.id || '/' END, OLD.id || '/']) pref
   WHERE pref IS NOT NULL;
  RETURN OLD;
END;
$$;

REVOKE EXECUTE ON FUNCTION public._enqueue_image_cleanup() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._enqueue_story_cleanup() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._enqueue_gallery_cleanup() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS images_enqueue_cleanup ON public.images;
CREATE TRIGGER images_enqueue_cleanup BEFORE DELETE ON public.images
  FOR EACH ROW EXECUTE FUNCTION public._enqueue_image_cleanup();
DROP TRIGGER IF EXISTS stories_enqueue_cleanup ON public.stories;
CREATE TRIGGER stories_enqueue_cleanup BEFORE DELETE ON public.stories
  FOR EACH ROW EXECUTE FUNCTION public._enqueue_story_cleanup();
DROP TRIGGER IF EXISTS galleries_enqueue_cleanup ON public.galleries;
CREATE TRIGGER galleries_enqueue_cleanup BEFORE DELETE ON public.galleries
  FOR EACH ROW EXECUTE FUNCTION public._enqueue_gallery_cleanup();

-- ── Helpers for the worker (service role only) ─────────────────────────────

-- Object names under a folder.
CREATE OR REPLACE FUNCTION public.cleanup_list_prefix(p_bucket text, p_prefix text, p_limit integer DEFAULT 1000)
RETURNS TABLE(name text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public, storage
AS $$
  SELECT o.name FROM storage.objects o
   WHERE o.bucket_id = p_bucket AND o.name LIKE replace(replace(p_prefix, '%', '\%'), '_', '\_') || '%'
   ORDER BY o.name LIMIT p_limit;
$$;

-- Which of these paths a photo or story still uses (never delete those).
CREATE OR REPLACE FUNCTION public.cleanup_paths_in_use(p_paths text[])
RETURNS TABLE(path text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p FROM unnest(p_paths) p
   WHERE EXISTS (SELECT 1 FROM images i
                  WHERE i.web_preview_path = p OR i.thumbnail_path = p OR i.original_path = p)
      OR EXISTS (SELECT 1 FROM stories s WHERE s.storage_path = p);
$$;

-- Existing gallery ids among Rekognition collection names (the rest are orphans).
CREATE OR REPLACE FUNCTION public.cleanup_existing_galleries(p_ids text[])
RETURNS TABLE(id text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT g.id::text FROM galleries g WHERE g.id::text = ANY(p_ids);
$$;

-- Queues files whose gallery no longer exists (left by deletions before this
-- queue). Not run automatically: deleting them is permanent. Returns how many.
CREATE OR REPLACE FUNCTION public.cleanup_enqueue_orphan_files(p_min_age interval DEFAULT interval '7 days')
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage
AS $$
DECLARE n integer;
BEGIN
  INSERT INTO storage_cleanup_queue (kind, bucket, path)
  SELECT 'object', o.bucket_id, o.name
    FROM storage.objects o
   WHERE o.bucket_id IN ('gallery-images', 'gallery-images-thumbs-public', 'gallery-stories')
     AND o.created_at < now() - p_min_age
     AND NOT EXISTS (SELECT 1 FROM galleries g
                      WHERE g.id::text = split_part(o.name, '/', 2) OR g.id::text = split_part(o.name, '/', 1));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.cleanup_list_prefix(text, text, integer)',
    'public.cleanup_paths_in_use(text[])',
    'public.cleanup_existing_galleries(text[])',
    'public.cleanup_enqueue_orphan_files(interval)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END $g$;

-- Face collections left by galleries deleted before this queue existed (listed on
-- 2026-11-30; none matches a gallery). Deleting them was approved by the owner.
INSERT INTO public.storage_cleanup_queue (kind, collection_id)
SELECT 'rekognition_collection', c FROM unnest(ARRAY[
  '02bf7f95-4670-4873-9515-0c0de301568c', '1a886a00-33ee-483b-8804-a657b08ee33d',
  '5bd8dea7-9d44-4ef9-bcfe-5650b4c9b62a', '85758d8c-c770-41c5-b799-97d3ed403b9b',
  '8a04abfe-84cb-43fa-b35b-26c2ddfe0b67', 'a5ae128e-b500-49fe-b826-359be709361d',
  'abbf0bab-bb69-4352-bc1b-e0db2ded095e'
]) c
WHERE NOT EXISTS (SELECT 1 FROM public.galleries g WHERE g.id::text = c);
