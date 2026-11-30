-- Close the write paths nobody should have, found in the 2026-11-29 security review.
-- Nothing here is used by the web app: the browser's only anonymous write is the
-- download log, and face-index bookkeeping is written by the rekognition function
-- with the service role.

set lock_timeout = '5s';

-- 1. Face-index bookkeeping is server-only. An owner who could point
--    rekognition_collection_id at another gallery could search, index into or
--    delete that gallery's face collection.
revoke update (rekognition_collection_id, face_index_status, face_indexed_count,
               face_index_error, face_indexed_at, demo_expires_at, demo_ip_hash)
  on public.galleries from anon, authenticated;

-- The completion trigger updates those columns, so it must not run as the caller.
alter function public.check_gallery_face_index_complete() security definer set search_path = public;

revoke execute on function public.try_claim_face_indexing(uuid, integer) from public, anon, authenticated;
revoke execute on function public.increment_face_indexed_count(uuid) from public, anon, authenticated;
revoke execute on function public.recompute_face_indexed_count(uuid) from public, anon, authenticated;
grant execute on function public.try_claim_face_indexing(uuid, integer) to service_role;
grant execute on function public.increment_face_indexed_count(uuid) to service_role;
grant execute on function public.recompute_face_indexed_count(uuid) to service_role;

-- 2. The retired demo flow let anyone create live galleries in any business and
--    upload files to a public bucket.
drop policy if exists galleries_demo_insert on public.galleries;
drop policy if exists images_demo_insert on public.images;
drop policy if exists demo_uploads_insert on storage.objects;

-- 3. Hiding photos goes through gallery_set_hidden (owner or client code); the
--    direct table writes bypassed that check.
drop policy if exists hidden_images_anon_write on public.gallery_hidden_images;
drop policy if exists hidden_images_anon_delete on public.gallery_hidden_images;

-- 4. Portal page settings were writable (and deletable) by anyone; keep the read.
drop policy if exists client_page_settings_public on public.client_page_settings;
create policy client_page_settings_public_read on public.client_page_settings
  for select to anon
  using (exists (
    select 1 from public.clients c
      join public.galleries g on g.client_id = c.id
     where c.id = client_page_settings.client_id and g.status = 'live'
  ));

-- 5. Vendor access codes and emails, and AI scores of every tenant's photos,
--    were readable by anyone. Vendors are read through get_vendor_by_code.
drop policy if exists vendors_public_read on public.vendors;
drop policy if exists image_scores_public_read on public.image_ai_scores;
create policy image_scores_owner_read on public.image_ai_scores
  for select to authenticated
  using (exists (
    select 1 from public.images i
      join public.galleries g on g.id = i.gallery_id
      join public.businesses b on b.id = g.business_id
     where i.id = image_ai_scores.image_id and b.user_id = (select auth.uid())
  ));

-- 6. Anonymous visitors need no table writes except the two guest features that
--    have their own policies. Policies were the only guard; remove the grants too.
revoke insert, update, delete, truncate on all tables in schema public from anon;
grant insert on public.gallery_download_log to anon;
grant insert, delete on public.gallery_favorites to anon;
alter default privileges for role postgres in schema public
  revoke insert, update, delete, truncate on tables from anon;

-- 7. Plan limit and identity columns of a business are not the owner's to edit.
revoke insert, update on public.businesses from authenticated;
grant insert (user_id, business_name, slug, logo_url, website_url, brand_kit)
  on public.businesses to authenticated;
grant update (business_name, slug, logo_url, website_url, brand_kit, updated_at,
              custom_domain, custom_domain_status, custom_domain_verification_token,
              custom_domain_added_at, custom_domain_verified_at)
  on public.businesses to authenticated;

-- 8. Viewer sessions are issued and checked by /api/gallery-access with the
--    service role. Called directly, the caller could claim Turnstile had passed
--    and supply any IP, skipping the rate limit.
revoke execute on function public.issue_public_gallery_session(uuid, inet, text, boolean) from public, anon, authenticated;
revoke execute on function public.verify_public_gallery_session(text, uuid) from public, anon, authenticated;
grant execute on function public.issue_public_gallery_session(uuid, inet, text, boolean) to service_role;
grant execute on function public.verify_public_gallery_session(text, uuid) to service_role;

-- 9. Maintenance and debug leftovers.
drop function if exists public.debug_auth_state();
revoke execute on function public.purge_expired_unlock_tokens() from public, anon, authenticated;
revoke execute on function public.reap_expired_public_gallery_sessions() from public, anon, authenticated;
revoke execute on function public.cleanup_expired_demo_galleries() from public, anon, authenticated;
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
grant execute on function public.purge_expired_unlock_tokens() to service_role;
grant execute on function public.reap_expired_public_gallery_sessions() to service_role;
