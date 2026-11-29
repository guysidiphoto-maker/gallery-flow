// download-access.test.ts — offline proof that links and ZIPs follow the gallery's
// own rules. Needs Node 24:
//   npx -y -p node@24 node --import tsx tests/download-access.test.ts

import { registerHooks } from 'node:module'

const G = '11111111-1111-4111-8111-111111111111'
const IMG_A = '22222222-2222-4222-8222-222222222222'
const IMG_HIDDEN = '33333333-3333-4333-8333-333333333333'

const state = {
  decision: 'ok' as string,
  signed: [] as string[],
  zipped: [] as string[],
  ds: { downloadsEnabled: true, downloadQuality: 'high' } as Record<string, unknown>,
  codeOk: false,
}

function fake() {
  return {
    auth: { getUser: async () => ({ data: { user: null }, error: { message: 'none' } }) },
    rpc: async (name: string) => {
      if (name === 'storage_access_check') return { data: state.decision, error: null }
      if (name === 'verify_public_gallery_session') return { data: true, error: null }
      if (name === 'gallery_token_is_valid') return { data: true, error: null }
      if (name === '_gallery_client_code_ok') return { data: state.codeOk, error: null }
      return { data: null, error: null }
    },
    storage: {
      from: () => ({
        createSignedUrl: async (path: string) => { state.signed.push(path); return { data: { signedUrl: 'https://signed/' + path }, error: null } },
        download: async (path: string) => { state.zipped.push(path); return { data: new Blob(['x']), error: null } },
      }),
    },
    from(table: string) {
      const b: any = {
        select: () => b, eq: () => b, in: () => b,
        maybeSingle: async () => ({ data: table === 'galleries' ? { delivery_settings: state.ds } : null, error: null }),
        then: (r: (x: unknown) => void) => r({
          data: table === 'images'
            ? [
                { id: IMG_A, filename: 'a.jpg', original_path: 'b/g/originals/a.jpg', original_uploaded: true, web_preview_path: 'b/g/web/a.jpg' },
                { id: IMG_HIDDEN, filename: 'h.jpg', original_path: 'b/g/originals/h.jpg', original_uploaded: true, web_preview_path: 'b/g/web/h.jpg' },
              ]
            : table === 'gallery_hidden_images' ? [{ image_id: IMG_HIDDEN }] : [],
          error: null,
        }),
      }
      return b
    },
  }
}
;(globalThis as unknown as { __FAKE__: unknown }).__FAKE__ = fake()

registerHooks({
  resolve(spec, ctx, next) {
    if (spec === '@supabase/supabase-js') return { url: 'virtual:supabase-mock', shortCircuit: true }
    if (spec === 'archiver') return { url: 'virtual:archiver-mock', shortCircuit: true }
    return next(spec, ctx)
  },
  load(url, ctx, next) {
    if (url === 'virtual:supabase-mock') {
      return { format: 'module', shortCircuit: true, source: 'export function createClient(){ return globalThis.__FAKE__ }' }
    }
    if (url === 'virtual:archiver-mock') {
      return { format: 'module', shortCircuit: true, source: 'export default function(){ return { on(){}, pipe(){}, append(){}, finalize: async () => {} } }' }
    }
    return next(url, ctx)
  },
})

process.env.SUPABASE_URL = 'http://localhost:54321'
process.env.SUPABASE_SERVICE_ROLE_KEY = 'k'

import type { VercelRequest, VercelResponse } from '@vercel/node'

let pass = 0, fail = 0
function ok(name: string, cond: boolean, detail = '') {
  if (cond) { pass++; console.log(`  PASS  ${name}`) } else { fail++; console.log(`  FAIL  ${name}  ${detail}`) }
}
const req = (body: unknown) =>
  ({ method: 'POST', body, headers: { origin: 'https://pixflow-ai.com' }, socket: {} }) as unknown as VercelRequest
function res() {
  const out: { status?: number; body?: any } = {}
  const r = {
    status(c: number) { out.status = c; return r }, json(b: unknown) { out.body = b; return r },
    setHeader() { return r }, end() { return r }, write() { return true }, on() { return r }, once() { return r }, emit() { return true },
  } as unknown as VercelResponse
  return { r, out }
}

async function run() {
  const access = (await import('../api/gallery-access.js')).default
  for (const [decision, status] of [['pvt_required', 401], ['unlock_required', 401], ['original_not_available', 403], ['not_found', 404]] as const) {
    state.decision = decision; state.signed = []
    const { r, out } = res()
    await access(req({ action: 'signed_url', bucket: 'gallery-images', path: 'b/g/originals/a.jpg', pvt: 'x' }), r)
    ok(`signed_url ${decision} → ${status}, nothing signed`, out.status === status && state.signed.length === 0, `${out.status}`)
  }
  {
    state.decision = 'ok'; state.signed = []
    const { r, out } = res()
    await access(req({ action: 'signed_url', bucket: 'gallery-images', path: 'b/g/web/a.jpg', pvt: 'x' }), r)
    ok('signed_url ok → signed', out.body?.ok === true && state.signed.length === 1)
  }
  {
    const { r, out } = res()
    await access(req({ action: 'signed_url', bucket: 'demo-uploads', path: 'x/y.jpg' }), r)
    ok('retired demo bucket refused', out.status === 400)
  }

  const zip = (await import('../api/gallery-zip.js')).default
  const zipBody = { galleryId: G, imageIds: [IMG_A, IMG_HIDDEN], pvt: 'x' }
  {
    state.ds = { downloadsEnabled: false }
    const { r, out } = res()
    await zip(req(zipBody), r)
    ok('zip refused when downloads are off', out.status === 403 && out.body?.error === 'downloads_disabled')
  }
  {
    state.ds = { downloadsEnabled: true, downloadQuality: 'high' }; state.zipped = []; state.codeOk = false
    const { r } = res()
    await zip(req(zipBody), r)
    ok('zip at "high" uses web copies', state.zipped.length > 0 && state.zipped.every(p => p.includes('/web/')), state.zipped.join(','))
    ok('zip leaves out hidden photos for guests', !state.zipped.some(p => p.includes('/h.jpg')))
  }
  {
    state.ds = { downloadsEnabled: true, downloadQuality: 'original' }; state.zipped = []; state.codeOk = true
    const { r } = res()
    await zip(req({ ...zipBody, clientCode: 'GOOD' }), r)
    ok('zip at "original" uses originals', state.zipped.every(p => p.includes('/originals/')))
    ok('zip includes hidden photos for the client', state.zipped.some(p => p.includes('/h.jpg')))
  }
  {
    state.ds = { downloadsEnabled: true, watermarkEnabled: true }
    const { r, out } = res()
    await zip(req(zipBody), r)
    ok('zip defers watermarked galleries to per-file marking', out.status === 409)
  }

  console.log(`\n  ${pass} passed, ${fail} failed`)
  if (fail) process.exit(1)
}
run().catch(e => { console.error(e); process.exit(1) })
