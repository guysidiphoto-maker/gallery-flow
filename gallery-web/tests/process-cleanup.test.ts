// process-cleanup.test.ts — offline proof that the deletion worker removes only
// files nothing uses, pages through folders, and records face-data results.
//   npx -y -p node@24 node --import tsx tests/process-cleanup.test.ts

import { registerHooks } from 'node:module'

const state = {
  queue: [] as any[],
  inUse: new Set<string>(),
  prefixFiles: [] as string[],
  removed: [] as string[],
  updates: [] as { ids: number[]; patch: any }[],
  faceCall: null as any,
}

function fake() {
  return {
    rpc: async (name: string, args: any) => {
      if (name === 'cleanup_paths_in_use') return { data: args.p_paths.filter((p: string) => state.inUse.has(p)).map((path: string) => ({ path })), error: null }
      if (name === 'cleanup_list_prefix') return { data: state.prefixFiles.slice(0, args.p_limit).map(name => ({ name })), error: null }
      return { data: null, error: null }
    },
    storage: { from: () => ({ remove: async (paths: string[]) => { state.removed.push(...paths); return { data: paths, error: null } } }) },
    from() {
      let patch: any = null
      const b: any = {
        select: () => b, is: () => b, lt: () => b, order: () => b,
        limit: async () => ({ data: state.queue, error: null }),
        update: (p: any) => { patch = p; return b },
        in: async (_c: string, ids: number[]) => { state.updates.push({ ids, patch }); return { error: null } },
        eq: async (_c: string, id: number) => { state.updates.push({ ids: [id], patch }); return { error: null } },
      }
      return b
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
process.env.SUPABASE_SERVICE_ROLE_KEY = 'svc'
process.env.CRON_SECRET = 'cron'
globalThis.fetch = (async (_url: string, init?: { body?: string }) => {
  state.faceCall = JSON.parse(String(init?.body))
  const results = state.faceCall.items.map((i: any) => ({ id: i.id, ok: i.collectionId !== 'bad' }))
  return new Response(JSON.stringify({ results }), { status: 200 })
}) as typeof fetch

import type { VercelRequest, VercelResponse } from '@vercel/node'

let pass = 0, fail = 0
function ok(name: string, cond: boolean, detail = '') {
  if (cond) { pass++; console.log(`  PASS  ${name}`) } else { fail++; console.log(`  FAIL  ${name}  ${detail}`) }
}
const req = (auth?: string) =>
  ({ method: 'GET', headers: auth ? { authorization: auth } : {}, socket: {} }) as unknown as VercelRequest
function res() {
  const out: { status?: number; body?: any } = {}
  const r = { status(c: number) { out.status = c; return r }, json(b: unknown) { out.body = b; return r } } as unknown as VercelResponse
  return { r, out }
}
const doneIds = () => state.updates.filter(u => u.patch?.done_at).flatMap(u => u.ids)

async function run() {
  const worker = (await import('../api/process-cleanup.js')).default
  {
    const { r, out } = res()
    await worker(req(), r)
    ok('needs the cron secret', out.status === 401)
  }
  {
    state.queue = [
      { id: 1, kind: 'object', bucket: 'gallery-images', path: 'b/g/web/a.jpg', attempts: 0 },
      { id: 2, kind: 'object', bucket: 'gallery-images', path: 'b/g/web/shared.jpg', attempts: 0 },
      { id: 3, kind: 'prefix', bucket: 'gallery-images', path: 'b/g/', attempts: 0 },
      { id: 4, kind: 'rekognition_collection', collection_id: 'g1', attempts: 0 },
      { id: 5, kind: 'rekognition_faces', collection_id: 'bad', face_ids: ['f1'], attempts: 0 },
    ]
    state.inUse = new Set(['b/g/web/shared.jpg'])
    state.prefixFiles = ['b/g/covers/c.jpg', 'b/g/web/shared.jpg']
    const { r, out } = res()
    await worker(req('Bearer cron'), r)
    ok('removes unused files', state.removed.includes('b/g/web/a.jpg') && state.removed.includes('b/g/covers/c.jpg'))
    ok('keeps a file a photo still uses', !state.removed.includes('b/g/web/shared.jpg'))
    ok('finished rows marked done', [1, 2, 3, 4].every(id => doneIds().includes(id)), JSON.stringify(doneIds()))
    ok('a failed face deletion stays queued with an error', !doneIds().includes(5)
      && state.updates.some(u => u.ids.includes(5) && u.patch?.attempts === 1))
    ok('face data sent to the internal action', state.faceCall?.action === 'cleanup_internal' && state.faceCall.items.length === 2)
    ok('summary', out.body?.done === 4 && out.body?.failed === 1, JSON.stringify(out.body))
  }
  {
    state.updates = []; state.removed = []; state.inUse = new Set()
    state.queue = [{ id: 9, kind: 'prefix', bucket: 'gallery-images', path: 'b/big/', attempts: 0 }]
    state.prefixFiles = Array.from({ length: 1500 }, (_, i) => `b/big/web/${i}.jpg`)
    const { r } = res()
    await worker(req('Bearer cron'), r)
    ok('a large folder is removed a page at a time and stays queued', state.removed.length === 1000 && !doneIds().includes(9))
  }

  console.log(`\n  ${pass} passed, ${fail} failed`)
  if (fail) process.exit(1)
}
run().catch(e => { console.error(e); process.exit(1) })
