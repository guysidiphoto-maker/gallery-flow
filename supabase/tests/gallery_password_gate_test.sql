-- Gallery password gate: run inside a transaction that is rolled back, e.g.
--   begin; \i supabase/tests/gallery_password_gate_test.sql; rollback;
-- Needs one live gallery. Raises 'ASSERT FAILED: …' listing every broken check.
do $c$
declare g uuid; o uuid; r jsonb; tok uuid; bad text := ''; n int; m jsonb;
begin
  select g2.id, b.user_id into g, o
    from galleries g2 join businesses b on b.id = g2.business_id
   where g2.status = 'live' limit 1;
  if g is null then raise exception 'needs a live gallery'; end if;

  -- owner sets a password
  perform set_config('request.jwt.claims', json_build_object('sub', o, 'role', 'authenticated')::text, true);
  r := set_gallery_password(g, 'abc');
  if r->>'error' is distinct from 'password_too_short' then bad := bad || ' short-accepted'; end if;
  r := set_gallery_password(g, 'secret-pw-1');
  if (r->>'ok')::boolean is not true then bad := bad || ' set-failed'; end if;
  if not exists (select 1 from galleries where id = g and password_hash is not null
                   and access_type = 'password' and signed_gate_enabled
                   and not (delivery_settings ? 'password')) then bad := bad || ' state'; end if;
  if exists (select 1 from gallery_settings_audit where gallery_id = g and patch ? 'password') then bad := bad || ' audit'; end if;

  -- visitors
  perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  if _gallery_authz(g, null) then bad := bad || ' open-without-token'; end if;
  if (select count(*) from gallery_get_images(g, null, 5, 0)) > 0 then bad := bad || ' images'; end if;
  m := gallery_get_meta(g);
  if (m->'delivery_settings') ?| array['password', 'coverImagePath', 'coverImageUrl']
     or m ? 'rekognition_collection_id' or m ? 'client_code_hash' then bad := bad || ' meta'; end if;
  r := verify_gallery_password(g, 'secret-pw-1');
  tok := (r->>'token')::uuid;
  if tok is null or not _gallery_authz(g, tok) then bad := bad || ' token'; end if;

  -- guessing
  for i in 1..5 loop r := verify_gallery_password(g, 'wrong'); end loop;
  if coalesce((r->>'retry_after_seconds')::int, 0) <> 30 then bad := bad || ' pause'; end if;
  if (verify_gallery_password(g, 'secret-pw-1')->>'ok')::boolean then bad := bad || ' pw-during-pause'; end if;
  update gallery_password_attempts set failed_count = 9, last_attempt = now() - interval '1 hour' where gallery_id = g;
  r := verify_gallery_password(g, 'wrong');
  if coalesce((r->>'retry_after_seconds')::int, 0) <> 900 then bad := bad || ' lockout'; end if;
  for i in 1..10 loop perform gallery_set_hidden(g, gen_random_uuid(), true, tok, 'NOPE'); end loop;
  select count(*) into n from gallery_client_code_attempts
   where gallery_id = g and not success and attempted_at > now() - interval '1 minute';
  if n <> 10 then bad := bad || ' code-attempts'; end if;

  -- owner removes it
  perform set_config('request.jwt.claims', json_build_object('sub', o, 'role', 'authenticated')::text, true);
  r := set_gallery_password(g, '');
  if exists (select 1 from galleries where id = g and (password_hash is not null or access_type <> 'public')) then bad := bad || ' clear'; end if;

  if bad <> '' then raise exception 'ASSERT FAILED:%', bad; end if;
end $c$;
