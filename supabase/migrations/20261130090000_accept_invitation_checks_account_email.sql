-- An invitation may only be bound to the account that owns the invited email.
-- The API checks the caller's session; this keeps the database from trusting it alone.

CREATE OR REPLACE FUNCTION public.cpv2_accept_invitation(p_token_hash text, p_auth_user_id uuid, p_email citext)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_inv  public.client_invitations%ROWTYPE;
  v_mid  uuid;
BEGIN
  SELECT * INTO v_inv FROM public.client_invitations WHERE token_hash = p_token_hash;
  IF v_inv.id IS NULL THEN RAISE EXCEPTION 'invitation_not_found'; END IF;
  IF v_inv.status <> 'pending' THEN RAISE EXCEPTION 'invitation_not_pending'; END IF;
  IF v_inv.expires_at <= now() THEN
    UPDATE public.client_invitations SET status = 'expired' WHERE id = v_inv.id;
    RAISE EXCEPTION 'invitation_expired';
  END IF;
  IF lower(v_inv.email::text) <> lower(p_email::text) THEN
    RAISE EXCEPTION 'invitation_email_mismatch';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.users u
     WHERE u.id = p_auth_user_id AND lower(u.email) = lower(v_inv.email::text)
  ) THEN
    RAISE EXCEPTION 'invitation_user_mismatch';
  END IF;

  UPDATE public.client_memberships
    SET status = 'active', auth_user_id = p_auth_user_id, accepted_at = now()
    WHERE id = v_inv.membership_id
    RETURNING id INTO v_mid;

  UPDATE public.client_invitations
    SET status = 'accepted', accepted_at = now()
    WHERE id = v_inv.id;

  RETURN jsonb_build_object('membership_id', v_mid, 'client_id', v_inv.client_id,
                            'business_id', v_inv.business_id);
END $function$;

REVOKE ALL ON FUNCTION public.cpv2_accept_invitation(text, uuid, citext) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cpv2_accept_invitation(text, uuid, citext) TO service_role;
