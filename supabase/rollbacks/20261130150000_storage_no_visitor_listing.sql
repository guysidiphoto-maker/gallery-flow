-- Restores the visitor listing policies dropped by 20261130150000 (definitions copied from production 2026-11-30).

CREATE POLICY business_brand_public_read ON storage.objects FOR SELECT TO anon, authenticated
  USING ((bucket_id = 'business-brand'::text));

CREATE POLICY demo_uploads_select ON storage.objects FOR SELECT TO anon
  USING ((bucket_id = 'demo-uploads'::text));

CREATE POLICY gallery_storage_public_read ON storage.objects FOR SELECT TO anon
  USING (((bucket_id = ANY (ARRAY['gallery-images'::text, 'gallery-stories'::text])) AND (EXISTS ( SELECT 1
   FROM galleries g
  WHERE (((g.id)::text = (storage.foldername(objects.name))[2]) AND (g.status = 'live'::gallery_status) AND ((objects.bucket_id = 'gallery-stories'::text) OR ((g.delivery_settings ->> 'facePrivacyMode'::text) IS DISTINCT FROM 'private'::text)))))));

CREATE POLICY gallery_stories_public_read ON storage.objects FOR SELECT TO anon, authenticated
  USING ((bucket_id = 'gallery-stories'::text));

CREATE POLICY thumbs_public_anon_read ON storage.objects FOR SELECT TO anon
  USING (((bucket_id = 'gallery-images-thumbs-public'::text) AND (EXISTS ( SELECT 1
   FROM galleries g
  WHERE (((g.id)::text = (storage.foldername(objects.name))[2]) AND (g.status = 'live'::gallery_status) AND ((g.delivery_settings ->> 'facePrivacyMode'::text) IS DISTINCT FROM 'private'::text))))));
