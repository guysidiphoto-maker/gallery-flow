import { useEffect, useRef, useState } from 'react'
import { supabase } from '@/shared/lib/supabase'
import { resolveDashboardUrl } from '../lib/bootstrap'

const MIN_PASSWORD = 8

interface ValidateResponse {
  ok: boolean
  valid: boolean
  email: string | null
  client_name: string | null
  expired: boolean
  status: string | null
}
type AcceptResponse =
  | { ok: true; email: string; requires_login: boolean; created?: boolean }
  | { ok: false; error: string }

const ACCEPT_ERROR_HE: Record<string, string> = {
  weak_password: 'הסיסמה חייבת להכיל לפחות 8 תווים.',
  invalid_email: 'כתובת האימייל אינה תקינה.',
  invitation_invalid: 'ההזמנה אינה תקפה או שפג תוקפה.',
  token_required: 'קישור ההזמנה חסר או שגוי.',
}

export type InvitePhase = 'loading' | 'invalid' | 'form' | 'accepting' | 'redirecting' | 'requires_login'

const sameEmail = (a?: string | null, b?: string | null) =>
  !!a && !!b && a.trim().toLowerCase() === b.trim().toLowerCase()

async function postAccept(token: string, email: string, password: string): Promise<AcceptResponse | null> {
  const { data: { session } } = await supabase.auth.getSession()
  const headers: Record<string, string> = { 'Content-Type': 'application/json' }
  // Only the invited account's own session counts; another signed-in user would be refused.
  if (session?.access_token && sameEmail(session.user?.email, email)) headers.Authorization = `Bearer ${session.access_token}`
  const res = await fetch('/api/client-portal', {
    method: 'POST',
    headers,
    body: JSON.stringify({ action: 'accept_invitation', token, email, password }),
  })
  return (await res.json().catch(() => null)) as AcceptResponse | null
}

/**
 * Validates an invitation token and accepts it. A new invitee picks a password.
 * An email that already has an account must sign in as that account first; the
 * server binds the invitation only to the signed-in owner of the email.
 */
export function useInviteAccept(token: string) {
  const [phase, setPhase] = useState<InvitePhase>('loading')
  const [email, setEmail] = useState<string>('')
  const [clientName, setClientName] = useState<string>('')
  const [password, setPassword] = useState('')
  const [confirm, setConfirm] = useState('')
  const [loginPassword, setLoginPassword] = useState('')
  const [error, setError] = useState<string | null>(null)
  const autoTried = useRef(false)

  async function finish() {
    const url = await resolveDashboardUrl()
    setPhase('redirecting')
    window.location.replace(url ?? '/client-login')
  }

  /** Accept with the current session (if any). Returns false when sign-in is still needed. */
  async function acceptAs(inviteEmail: string, newPassword: string): Promise<boolean> {
    const json = await postAccept(token, inviteEmail, newPassword)
    if (!json || json.ok !== true) {
      const code = json && 'error' in json ? json.error : ''
      setError(ACCEPT_ERROR_HE[code] ?? 'אירעה שגיאה. נסו שוב.')
      setPhase('form')
      return true
    }
    if (json.requires_login) return false
    if (json.created) {
      const { error: signInErr } = await supabase.auth.signInWithPassword({ email: inviteEmail, password: newPassword })
      if (signInErr) { setPhase('requires_login'); return true }
    }
    await finish()
    return true
  }

  useEffect(() => {
    let cancelled = false
    if (!token) { setPhase('invalid'); return }
    ;(async () => {
      try {
        const res = await fetch('/api/client-portal', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ action: 'validate_invitation', token }),
        })
        const json = (await res.json().catch(() => null)) as ValidateResponse | null
        if (cancelled) return
        if (!json || !json.ok || !json.valid || !json.email) {
          setPhase('invalid')
          return
        }
        setEmail(json.email)
        setClientName(json.client_name ?? '')
        // Back from signing in (e.g. Google) as the invited email: accept straight away.
        const { data: { session } } = await supabase.auth.getSession()
        if (!cancelled && !autoTried.current && sameEmail(session?.user?.email, json.email)) {
          autoTried.current = true
          setPhase('accepting')
          if (!(await acceptAs(json.email, ''))) setPhase('requires_login')
          return
        }
        if (!cancelled) setPhase('form')
      } catch {
        if (!cancelled) setPhase('invalid')
      }
    })()
    return () => { cancelled = true }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [token])

  async function handleAccept() {
    setError(null)
    if (password.length < MIN_PASSWORD) {
      setError(ACCEPT_ERROR_HE.weak_password)
      return
    }
    if (password !== confirm) {
      setError('הסיסמאות אינן תואמות.')
      return
    }
    setPhase('accepting')
    try {
      if (await acceptAs(email, password)) return
      // The email already has an account. If the password just typed is that
      // account's password, sign in and finish without another screen.
      const { error: signInErr } = await supabase.auth.signInWithPassword({ email, password })
      if (!signInErr && (await acceptAs(email, ''))) return
      setPhase('requires_login')
    } catch {
      setError('שגיאת רשת. נסו שוב.')
      setPhase('form')
    }
  }

  async function handleSignInAndAccept() {
    setError(null)
    if (!loginPassword) { setError('הזינו את הסיסמה של החשבון הקיים.'); return }
    setPhase('accepting')
    try {
      const { error: signInErr } = await supabase.auth.signInWithPassword({ email, password: loginPassword })
      if (signInErr) {
        setError('הסיסמה שגויה.')
        setPhase('requires_login')
        return
      }
      if (!(await acceptAs(email, ''))) {
        setError('ההזמנה אינה תקפה או שפג תוקפה.')
        setPhase('requires_login')
      }
    } catch {
      setError('שגיאת רשת. נסו שוב.')
      setPhase('requires_login')
    }
  }

  async function handleGoogle() {
    await supabase.auth.signInWithOAuth({
      provider: 'google',
      options: { redirectTo: window.location.href, queryParams: { login_hint: email } },
    })
  }

  const changePassword = (v: string) => { setPassword(v); setError(null) }
  const changeConfirm = (v: string) => { setConfirm(v); setError(null) }
  const changeLoginPassword = (v: string) => { setLoginPassword(v); setError(null) }

  return {
    phase, email, clientName, password, confirm, loginPassword, error,
    changePassword, changeConfirm, changeLoginPassword,
    handleAccept, handleSignInAndAccept, handleGoogle,
  }
}
