-- Link previews of face-private galleries may show a cover the photographer
-- uploaded as a separate file. Gallery photos, including one picked as the cover,
-- stay out of the preview.
BEGIN;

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
  g galleries%ROWTYPE; v_biz_slug text; v_biz_name text; v_bk jsonb; ds jsonb; v_first text; v_section text; v_show_cover boolean;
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
  -- Must sit in this gallery's covers/ folder and be the file the URL points at.
  v_show_cover := (ds ->> 'facePrivacyMode') IS DISTINCT FROM 'private' OR coalesce(
    (ds ->> 'coverEnabled') IS DISTINCT FROM 'false'
    AND ds ->> 'coverSource' = 'custom_upload'
    AND split_part(ds ->> 'coverImagePath', '/', 2) = g.id::text
    AND split_part(ds ->> 'coverImagePath', '/', 3) = 'covers'
    AND right(ds ->> 'coverImageUrl', length(ds ->> 'coverImagePath') + 1) = '/' || (ds ->> 'coverImagePath'),
    false);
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
      'coverImageUrl', CASE WHEN v_show_cover THEN ds ->> 'coverImageUrl' END,
      'coverImagePath', CASE WHEN v_show_cover THEN ds ->> 'coverImagePath' END))
  );
END;
$$;

COMMIT;
