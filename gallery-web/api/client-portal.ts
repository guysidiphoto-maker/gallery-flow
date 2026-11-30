// Client-facing invitation endpoint: validate_invitation and accept_invitation.
// Holding the invite token proves nothing about an existing account, so an email
// that already has one is bound only for a caller signed in as that account.
// A just-created user is rolled back on failure.

import type { VercelRequest, VercelResponse } from '@vercel/node'
import { withSentry } from '../server/sentryServer.js'
import { serviceClient } from '../server/supabase.js'
import { sha256Hex, normalizeEmail, isValidEmail, appendAudit } from '../server/clientAdmin.js'

export const maxDuration = 30

const supabase = serviceClient()

type Json = Record<string, unknown>
const bad = (res: VercelResponse, status: number, code: string, extra?: Json) =>
  res.status(status).json({ ok: false, error: code, ...(extra ?? {}) })

const MIN_PASSWORD = 8

async function handler(req: VercelRequest, res: VercelResponse): Promise<void> {
  if (req.method !== 'POST') { bad(res, 405, 'method_not_allowed'); return }
  if (!supabase) { bad(res, 500, 'supabase_not_configured'); return }

  const body = (req.body ?? {}) as Json
  const action = String(body.action ?? '')
  const token = String(body.token ?? '').trim()

  try {
    // ── validate_invitation ────────────────────────────────────────────────
    if (action === 'validate_invitation') {
      if (!token) return void bad(res, 400, 'token_required')
      const inv = await lookupInvitation(token)
      if (!inv) return void res.status(200).json({ ok: true, valid: false })
      const expired = new Date(inv.expires_at).getTime() <= Date.now()
      const usable = inv.status === 'pending' && !expired
      let clientName: string | null = null
      if (usable) {
        const { data: c } = await supabase.from('clients').select('name').eq('id', inv.client_id).maybeSingle()
        clientName = (c?.name as string) ?? null
      }
      return void res.status(200).json({
        ok: true, valid: usable, email: usable ? inv.email : null,
        client_name: clientName, expired, status: inv.status,
      })
    }

    // ── accept_invitation ──────────────────────────────────────────────────
    if (action === 'accept_invitation') {
      const email = normalizeEmail(body.email)
      const password = String(body.password ?? '')
      if (!token) return void bad(res, 400, 'token_required')
      if (!isValidEmail(email)) return void bad(res, 400, 'invalid_email')

      const inv = await lookupInvitation(token)
      // Uniform error for any invalid/expired/mismatch → no oracle about which.
      if (!inv || inv.status !== 'pending' || new Date(inv.expires_at).getTime() <= Date.now()) {
        return void bad(res, 400, 'invitation_invalid')
      }
      if (normalizeEmail(inv.email) !== email) return void bad(res, 400, 'invitation_invalid')

      const tokenHash = sha256Hex(token)

      // Does this email already have an account?
      const { data: existingId } = await supabase.rpc('cpv2_auth_user_id_by_email', { p_email: email })
      let authUserId = (existingId as string | null) ?? null
      let createdNew = false

      if (authUserId) {
        const callerId = await signedInUserId(req)
        // Not signed in yet: the page signs the user in and calls again.
        if (!callerId) return void res.status(200).json({ ok: true, email, requires_login: true })
        if (callerId !== authUserId) return void bad(res, 400, 'invitation_invalid')
      } else {
        if (password.length < MIN_PASSWORD) return void bad(res, 400, 'weak_password')
        const { data: created, error: cErr } = await supabase.auth.admin.createUser({
          email, password, email_confirm: true,
        })
        if (cErr || !created?.user?.id) {
          console.error('[client-portal] account_create_failed', cErr)
          return void bad(res, 500, 'account_create_failed')
        }
        authUserId = created.user.id
        createdNew = true
      }

      // Bind membership atomically via the definer RPC (re-validates hash/expiry/email).
      const { data: bound, error: bErr } = await supabase.rpc('cpv2_accept_invitation', {
        p_token_hash: tokenHash, p_auth_user_id: authUserId, p_email: email,
      })
      if (bErr) {
        if (createdNew && authUserId) await supabase.auth.admin.deleteUser(authUserId).catch(() => {})
        return void bad(res, 400, 'invitation_invalid')
      }

      const b = bound as { membership_id?: string; client_id?: string; business_id?: string } | null
      if (b?.business_id) {
        await appendAudit(supabase, {
          businessId: b.business_id, clientId: b.client_id ?? null, actorType: 'client',
          actorUserId: authUserId, action: 'invitation_accepted',
          targetType: 'membership', targetId: b.membership_id ?? null, metadata: { email },
        })
      }
      // `created` tells the page to sign in with the password it just chose.
      return void res.status(200).json({ ok: true, email, requires_login: false, created: createdNew })
    }

    return void bad(res, 400, 'unknown_action')
  } catch (e) {
    console.error('[client-portal] internal_error', e)
    return void bad(res, 500, 'internal_error')
  }
}

/** Id of the user whose access token is in the Authorization header, or null. */
async function signedInUserId(req: VercelRequest): Promise<string | null> {
  const header = req.headers.authorization
  const jwt = typeof header === 'string' && header.startsWith('Bearer ') ? header.slice(7).trim() : ''
  if (!jwt) return null
  const { data, error } = await supabase!.auth.getUser(jwt)
  return error ? null : data?.user?.id ?? null
}

type InvitationRow = { id: string; client_id: string; email: string; status: string; expires_at: string }
async function lookupInvitation(rawToken: string): Promise<InvitationRow | null> {
  const sb = supabase!
  const tokenHash = sha256Hex(rawToken)
  const { data } = await sb.from('client_invitations')
    .select('id, client_id, email, status, expires_at').eq('token_hash', tokenHash).maybeSingle()
  return (data as InvitationRow) ?? null
}

export default withSentry('client-portal', handler)
