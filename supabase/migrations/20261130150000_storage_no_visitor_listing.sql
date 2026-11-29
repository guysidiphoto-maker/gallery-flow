-- Visitors can no longer list storage paths.
--
-- These policies let anyone with the public key list objects: every business slug,
-- live gallery id and file name in gallery-images, every story video, every brand
-- asset. The buckets are public, so files are still served by their public URL
-- (public reads don't go through these policies); only listing and API reads
-- stop. Owners keep their own policies; servers use the service role.
--
-- Rollback: supabase/rollbacks/20261130150000_storage_no_visitor_listing.sql

DROP POLICY IF EXISTS gallery_storage_public_read ON storage.objects;
DROP POLICY IF EXISTS thumbs_public_anon_read ON storage.objects;
DROP POLICY IF EXISTS gallery_stories_public_read ON storage.objects;
DROP POLICY IF EXISTS business_brand_public_read ON storage.objects;
DROP POLICY IF EXISTS demo_uploads_select ON storage.objects;
