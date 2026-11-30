// public-form-limits.test.ts — offline proof that the public forms can't be used
// to send unlimited SMS/email. Needs Node 24:
//   npx -y -p node@24 node --import tsx tests/public-form-limits.test.ts

import { registerHooks } from 'node:module'

const EVENT_ID = '11111111-1111-4111-8111-111111111111'
const Q_ID = '22222222-2222-4222-8222-222222222222'

const state = {
  lead: null as null | { id: string; whatsapp_status: string; whatsapp_message_id: string | null },
  sendLogCount: 0,
  inserts: [] as { table: string; row: any }[],
  questionnaire: { id: Q_ID, questions: [], is_active: true, send_method: 'email', gallery_id: null },
}

function fake() {
  return {
    from(table: string) {
      let isCount = false
      const b: any = {
        select: (_c?: string, o?: { head?: boolean }) => { if (o?.head) isCount = true; return b },
        eq: () => b, gte: () => b, lt: () => b, in: () => b, order: () => b, limit: () => b,
        update: () => b,
        insert: (row: any) => {
          state.inserts.push({ table, row })
          if (table === 'event_leads') state.lead = { id: 'lead1', whatsapp_status: 'pending', whatsapp_message_id: null }
          return b
        },
        single: async () => ({
          data: table === 'events' ? { id: EVENT_ID, name: 'e', gallery_url: 'https://pixflow-ai.com/x/y', is_active: true }
            : table === 'questionnaires' ? state.questionnaire
            : table === 'event_leads' ? state.lead : null,
          error: null,
        }),
        maybeSingle: async () => ({ data: table === 'event_leads' ? state.lead : null, error: null }),
        then: (r: (x: unknown) => void) => r({
          data: null, error: null, count: isCount && table === 'public_send_log' ? state.sendLogCount : 0,
        }),
      }
      return b
    },
    rpc: async () => ({ data: null, error: null }),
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
process.env.CF_TURNSTILE_SECRET = 'test-turnstile-secret'
process.env.TWILIO_ACCOUNT_SID = 'AC1'; process.env.TWILIO_AUTH_TOKEN = 't'; process.env.TWILIO_PHONE_NUMBER = '+1'
process.env.RESEND_API_KEY = 'r'
process.env.CRON_SECRET = 'cron-secret'

const sent = { sms: [] as string[], email: [] as string[] }
globalThis.fetch = (async (url: string, init?: { body?: unknown }) => {
  const u = String(url)
  if (u.includes('turnstile')) return new Response(JSON.stringify({ success: true }), { status: 200 })
  if (u.includes('twilio')) { sent.sms.push(String((init?.body as URLSearchParams)?.get('Body'))); return new Response(JSON.stringify({ sid: 'SM1' }), { status: 201 }) }
  if (u.includes('resend')) { sent.email.push(JSON.parse(String(init?.body)).html); return new Response('{}', { status: 200 }) }
  throw new Error('unexpected fetch ' + u)
}) as typeof fetch

import type { VercelRequest, VercelResponse } from '@vercel/node'

let pass = 0, fail = 0
function ok(name: string, cond: boolean, detail = '') {
  if (cond) { pass++; console.log(`  PASS  ${name}`) } else { fail++; console.log(`  FAIL  ${name}  ${detail}`) }
}
const req = (body: unknown, headers: Record<string, string> = {}, method = 'POST') =>
  ({ method, body, headers: { 'x-forwarded-for': '9.9.9.9', ...headers }, socket: {} }) as unknown as VercelRequest
function res() {
  const out: { status?: number; body?: any } = {}
  const r = {
    status(c: number) { out.status = c; return r }, json(b: unknown) { out.body = b; return r },
    setHeader() { return r }, end() { return r },
  } as unknown as VercelResponse
  return { r, out }
}
const lead = (extra: Record<string, unknown> = {}) =>
  ({ eventId: EVENT_ID, name: 'דנה', phone: '0521234567', turnstileToken: 'tok', ...extra })

async function run() {
  const { smsSafeName } = await import('../server/sms.js')
  ok('sms name keeps Hebrew', smsSafeName('דנה כהן') === 'דנה כהן')
  ok('sms name drops link characters', !/[.:/]/.test(smsSafeName('visit evil.example/win now')), smsSafeName('visit evil.example/win now'))

  const capture = (await import('../api/capture-lead.js')).default

  {
    sent.sms = []; state.lead = null; state.sendLogCount = 0
    const { r, out } = res()
    await capture(req(lead()), r)
    ok('first lead with a token → one SMS', out.body?.smsSent === true && sent.sms.length === 1, JSON.stringify(out.body))
  }
  {
    sent.sms = []; state.sendLogCount = 3
    const { r, out } = res()
    await capture(req(lead()), r)
    ok('recipient at the daily cap → no SMS', sent.sms.length === 0 && out.body?.reason === 'recipient_limit', JSON.stringify(out.body))
    ok('…but the guest still gets the link', out.body?.ok === true && !!out.body?.galleryUrl)
    state.sendLogCount = 0
  }
  {
    sent.sms = []; state.lead = { id: 'lead1', whatsapp_status: 'sent', whatsapp_message_id: 'SM1' }
    const { r, out } = res()
    await capture(req(lead({ name: 'someone else' })), r)
    ok('already delivered → no new SMS', sent.sms.length === 0 && out.body?.duplicate === true)
    const leadInserts = state.inserts.filter(i => i.table === 'event_leads').length
    ok('repeat does not create or overwrite the lead', leadInserts === 1, String(leadInserts))
  }
  {
    sent.sms = []; state.lead = null
    const { r, out } = res()
    await capture(req(lead({ turnstileToken: undefined })), r)
    ok('no bot-check token → no SMS', sent.sms.length === 0 && out.body?.reason === 'verification_required', JSON.stringify(out.body))
    ok('…lead still saved', out.body?.ok === true)
  }

  const questionnaire = (await import('../api/submit-questionnaire.js')).default
  {
    sent.email = []; state.sendLogCount = 0
    const { r } = res()
    await questionnaire(req({
      questionnaireId: Q_ID, respondentName: '<a href=https://evil.example>x</a>',
      respondentEmail: 'v@example.com', answers: {}, turnstileToken: 'tok',
    }), r)
    ok('questionnaire email sent once', sent.email.length === 1)
    ok('name is escaped in the email HTML', sent.email[0] && !sent.email[0].includes('<a href=https://evil') && sent.email[0].includes('&lt;a href'))
  }
  {
    sent.email = []; state.sendLogCount = 3
    const { r, out } = res()
    await questionnaire(req({ questionnaireId: Q_ID, respondentName: 'x', respondentEmail: 'v@example.com', answers: {}, turnstileToken: 'tok' }), r)
    ok('questionnaire recipient at the cap → no email', sent.email.length === 0 && out.body?.ok === true)
    state.sendLogCount = 0
  }

  const retry = (await import('../api/retry-failed-sends.js')).default
  const sweep = (await import('../api/stories/sweep-stale.js')).default
  for (const [name, h] of [['retry-failed-sends', retry], ['sweep-stale', sweep]] as const) {
    const a = res(); await h(req({}, { 'x-vercel-cron': '1' }, 'GET'), a.r)
    ok(`${name}: x-vercel-cron alone → 401`, a.out.status === 401, String(a.out.status))
    const b = res(); await h(req({}, { authorization: 'Bearer cron-secret' }, 'GET'), b.r)
    ok(`${name}: CRON_SECRET bearer → allowed`, b.out.status !== 401, String(b.out.status))
  }

  console.log(`\n  ${pass} passed, ${fail} failed`)
  if (fail) process.exit(1)
}
run().catch(e => { console.error(e); process.exit(1) })
