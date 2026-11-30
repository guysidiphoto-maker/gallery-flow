// client-invite-takeover.test.ts — offline proof that holding an invite link is
// not enough to take over an existing account, and that password resets are
// emailed to the member instead of returned to the studio. Needs Node 24:
//   npx -y -p node@24 node --import tsx tests/client-invite-takeover.test.ts

import { registerHooks } from 'node:module'

const VICTIM_ID = 'victim-user'
const VICTIM_EMAIL = 'victim@example.com'
const STUDIO_USER = 'studio-user'
const SESSIONS: Record<string, string> = { 'jwt-victim': VICTIM_ID, 'jwt-other': 'someone-else', 'jwt-studio': STUDIO_USER }

const calls = { accept: [] as unknown[], createUser: 0, resetEmail: [] as string[], generateLink: 0 }
let existingUserId: string | null = VICTIM_ID

const TABLES: Record<string, unknown> = {
  client_invitations: {
    id: 'inv1', client_id: 'c1', email: VICTIM_EMAIL, status: 'pending',
    expires_at: new Date(Date.now() + 86_400_000).toISOString(),
  },
  businesses: { id: 'biz1' },
  clients: { id: 'c1' },
  client_memberships: { id: 'm1', business_id: 'biz1', client_id: 'c1', email: VICTIM_EMAIL, auth_user_id: VICTIM_ID },
}

function fake() {
  return {
    auth: {
      getUser: async (jwt: string) => SESSIONS[jwt]
        ? { data: { user: { id: SESSIONS[jwt] } }, error: null }
        : { data: { user: null }, error: { message: 'bad jwt' } },
      resetPasswordForEmail: async (email: string) => { calls.resetEmail.push(email); return { data: {}, error: null } },
      admin: {
        createUser: async () => { calls.createUser++; return { data: { user: { id: 'new-user' } }, error: null } },
        deleteUser: async () => ({}),
        generateLink: async () => { calls.generateLink++; return { data: { properties: { action_link: 'https://leak' } }, error: null } },
      },
    },
    from(table: string) {
      const b: any = {
        select: () => b, eq: () => b, gte: () => b, insert: () => b, update: () => b,
        maybeSingle: async () => ({ data: TABLES[table] ?? null, error: null }),
        then: (r: (x: unknown) => void) => r({ data: null, error: null, count: 0 }),
      }
      return b
    },
    rpc: async (name: string, args: unknown) => {
      if (name === 'cpv2_auth_user_id_by_email') return { data: existingUserId, error: null }
      if (name === 'cpv2_accept_invitation') {
        calls.accept.push(args)
        return { data: { membership_id: 'm1', client_id: 'c1', business_id: 'biz1' }, error: null }
      }
      return { data: null, error: null }
    },
  }
}
;(globalThis as unknown as { __FAKE__: unknown }).__FAKE__ = fake()

registerHooks({
  resolve(spec, ctx, next) {
    if (spec === '@supabase/supabase-js') return { url: 'virtual:supabase-mock', shortCircuit: true }
    return next(spec, ctx)
  },
  load(url, ctx, next) {
    if (url === 'virtual:supabase-mock') {
      return { format: 'module', shortCircuit: true, source: 'export function createClient(){ return globalThis.__FAKE__ }' }
    }
    return next(url, ctx)
  },
})

process.env.SUPABASE_URL = 'http://localhost:54321'
process.env.SUPABASE_SERVICE_ROLE_KEY = 'test-service-role-key'
process.env.SITE_ORIGIN = 'https://pixflow-ai.com'

import type { VercelRequest, VercelResponse } from '@vercel/node'

let pass = 0, fail = 0
function ok(name: string, cond: boolean, detail = '') {
  if (cond) { pass++; console.log(`  PASS  ${name}`) } else { fail++; console.log(`  FAIL  ${name}  ${detail}`) }
}
function req(body: Record<string, unknown>, jwt?: string): VercelRequest {
  return {
    method: 'POST', body, socket: {},
    headers: { origin: 'https://pixflow-ai.com', ...(jwt ? { authorization: `Bearer ${jwt}` } : {}) },
  } as unknown as VercelRequest
}
function res() {
  const out: { status?: number; body?: any } = {}
  const r = {
    status(c: number) { out.status = c; return r }, json(b: unknown) { out.body = b; return r },
    setHeader() { return r }, end() { return r },
  } as unknown as VercelResponse
  return { r, out }
}

async function run() {
  const portal = (await import('../api/client-portal.js')).default
  const admin = (await import('../api/client-admin.js')).default
  const accept = { action: 'accept_invitation', token: 'tok', email: VICTIM_EMAIL, password: 'whatever123' }

  {
    calls.accept = []
    const { r, out } = res()
    await portal(req(accept), r)
    ok('existing account, no session → asks to sign in', out.body?.ok === true && out.body?.requires_login === true, JSON.stringify(out.body))
    ok('existing account, no session → not bound', calls.accept.length === 0)
  }
  {
    calls.accept = []
    const { r, out } = res()
    await portal(req(accept, 'jwt-studio'), r)
    ok('existing account, someone else signed in → refused', out.status === 400 && out.body?.error === 'invitation_invalid')
    ok('existing account, someone else signed in → not bound', calls.accept.length === 0)
  }
  {
    calls.accept = []
    const { r, out } = res()
    await portal(req({ ...accept, password: '' }, 'jwt-victim'), r)
    ok('existing account, its own session → bound', out.body?.ok === true && calls.accept.length === 1, JSON.stringify(out.body))
    ok('bound to the signed-in account', (calls.accept[0] as any)?.p_auth_user_id === VICTIM_ID)
    ok('no account created for an existing email', calls.createUser === 0)
  }
  {
    existingUserId = null
    calls.accept = []
    const short = res()
    await portal(req({ ...accept, password: 'short' }), short.r)
    ok('new account still needs an 8+ char password', short.out.body?.error === 'weak_password')
    const { r, out } = res()
    await portal(req(accept), r)
    ok('new email → account created and bound', out.body?.ok === true && out.body?.created === true && calls.createUser === 1)
    existingUserId = VICTIM_ID
  }
  {
    const { r, out } = res()
    await admin(req({ action: 'send_password_reset', membershipId: 'm1' }, 'jwt-studio'), r)
    const text = JSON.stringify(out.body ?? {})
    ok('reset → ok, sent by email', out.body?.ok === true && out.body?.sent === true, text)
    ok('reset → no link in the response', !text.includes('http') && !('reset_link' in (out.body ?? {})))
    ok('reset → email goes to the member', calls.resetEmail.length === 1 && calls.resetEmail[0] === VICTIM_EMAIL)
    ok('reset → no admin recovery link generated', calls.generateLink === 0)
  }
  {
    const { r, out } = res()
    await admin(req({ action: 'invite_member', clientId: 'c1', email: 'new@example.com' }, 'jwt-studio'), r)
    const link = out.body?.invite?.link ?? ''
    ok('invite link uses the site origin', link.startsWith('https://pixflow-ai.com/client-invite/accept?token='), link)
  }

  console.log(`\n  ${pass} passed, ${fail} failed`)
  if (fail) process.exit(1)
}
run().catch(e => { console.error(e); process.exit(1) })
