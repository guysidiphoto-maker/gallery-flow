// Cron: carries out queued deletions (storage_cleanup_queue) that deleting a photo,
// story or gallery records. Files go through the Storage API (removing rows alone
// leaves the files), face data through the rekognition function's internal action.
// Never deletes a path that a photo or story still uses.

import type { VercelRequest, VercelResponse } from '@vercel/node'
import { withSentry } from '../server/sentryServer.js'
import { serviceClient } from '../server/supabase.js'
import { isCronRequest } from '../server/cron.js'
import { SUPABASE_URL } from '../server/env.js'

export const maxDuration = 300

const BATCH = 500
const REMOVE_CHUNK = 100
const PREFIX_PAGE = 1000
const MAX_ATTEMPTS = 5

type Row = {
  id: number; kind: 'object' | 'prefix' | 'rekognition_collection' | 'rekognition_faces'
  bucket: string | null; path: string | null; collection_id: string | null; face_ids: string[] | null
  attempts: number
}

const chunks = <T,>(xs: T[], n: number): T[][] =>
  Array.from({ length: Math.ceil(xs.length / n) }, (_, i) => xs.slice(i * n, i * n + n))

async function handler(req: VercelRequest, res: VercelResponse) {
  if (!isCronRequest(req)) return res.status(401).json({ ok: false, error: 'unauthorized' })
  const sb = serviceClient()
  if (!sb) return res.status(500).json({ ok: false, error: 'server_misconfigured' })

  const { data, error } = await sb.from('storage_cleanup_queue')
    .select('id, kind, bucket, path, collection_id, face_ids, attempts')
    .is('done_at', null).lt('attempts', MAX_ATTEMPTS)
    .order('id', { ascending: true }).limit(BATCH)
  if (error) {
    console.error('[process-cleanup] queue read failed', error.message)
    return res.status(500).json({ ok: false, error: 'queue_read_failed' })
  }
  const rows = (data ?? []) as Row[]
  const done: number[] = []
  const failed = new Map<number, string>()
  let filesRemoved = 0

  /** Removes the paths no photo or story uses any more. */
  async function removeUnused(bucket: string, paths: string[]): Promise<void> {
    for (const part of chunks([...new Set(paths)], REMOVE_CHUNK)) {
      const { data: inUse, error: useErr } = await sb!.rpc('cleanup_paths_in_use', { p_paths: part })
      if (useErr) throw new Error(`in_use_check: ${useErr.message}`)
      const keep = new Set(((inUse ?? []) as Array<{ path: string }>).map(r => r.path))
      const toRemove = part.filter(p => !keep.has(p))
      if (toRemove.length === 0) continue
      const { error: rmErr } = await sb!.storage.from(bucket).remove(toRemove)
      if (rmErr) throw new Error(`remove: ${rmErr.message}`)
      filesRemoved += toRemove.length
    }
  }

  // Single files, grouped per bucket.
  const objects = rows.filter(r => r.kind === 'object' && r.bucket && r.path)
  for (const [bucket, group] of Object.entries(Object.groupBy(objects, r => r.bucket!))) {
    try {
      await removeUnused(bucket, (group ?? []).map(r => r.path!))
      done.push(...(group ?? []).map(r => r.id))
    } catch (e) {
      for (const r of group ?? []) failed.set(r.id, (e as Error).message)
    }
  }

  // Whole folders; a full page means more remain, so the row stays for the next run.
  for (const r of rows.filter(r => r.kind === 'prefix' && r.bucket && r.path)) {
    try {
      const { data: names, error: listErr } = await sb.rpc('cleanup_list_prefix', {
        p_bucket: r.bucket, p_prefix: r.path, p_limit: PREFIX_PAGE,
      })
      if (listErr) throw new Error(`list: ${listErr.message}`)
      const list = ((names ?? []) as Array<{ name: string }>).map(n => n.name)
      await removeUnused(r.bucket!, list)
      if (list.length < PREFIX_PAGE) done.push(r.id)
    } catch (e) {
      failed.set(r.id, (e as Error).message)
    }
  }

  // Face data: one call for all collections and face sets.
  const faceRows = rows.filter(r => r.kind === 'rekognition_collection' || r.kind === 'rekognition_faces')
  if (faceRows.length > 0) {
    try {
      const key = process.env.SUPABASE_SERVICE_ROLE_KEY!
      const resp = await fetch(`${SUPABASE_URL}/functions/v1/rekognition`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${key}`, 'x-internal-secret': key, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'cleanup_internal',
          items: faceRows.map(r => ({ id: r.id, collectionId: r.collection_id, faceIds: r.face_ids ?? undefined })),
        }),
      })
      const out = (await resp.json().catch(() => null)) as { results?: Array<{ id: number; ok: boolean; error?: string }> } | null
      if (!resp.ok || !out?.results) throw new Error(`rekognition_http_${resp.status}`)
      for (const r of out.results) (r.ok ? done.push(r.id) : failed.set(r.id, r.error ?? 'failed'))
    } catch (e) {
      for (const r of faceRows) failed.set(r.id, (e as Error).message)
    }
  }

  if (done.length > 0) {
    for (const part of chunks(done, 500)) {
      await sb.from('storage_cleanup_queue').update({ done_at: new Date().toISOString(), last_error: null }).in('id', part)
    }
  }
  for (const [id, msg] of failed) {
    const attempts = (rows.find(r => r.id === id)?.attempts ?? 0) + 1
    await sb.from('storage_cleanup_queue').update({ attempts, last_error: msg.slice(0, 500) }).eq('id', id)
  }

  return res.status(200).json({ ok: true, picked: rows.length, done: done.length, failed: failed.size, filesRemoved })
}

export default withSentry('process-cleanup', handler)
