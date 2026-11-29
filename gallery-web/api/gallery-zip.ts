// Streams a ZIP of selected images to an anonymous viewer from the private bucket.
// Requires an allowed origin, a live pvt scoped to the gallery, and every image
// id belonging to that gallery. Very large galleries (>2GB) risk the 300s timeout.

import type { VercelRequest, VercelResponse } from '@vercel/node'
import { withSentry } from '../server/sentryServer.js'
import { serviceClient } from '../server/supabase.js'
import { isAllowedOrigin } from '../server/origin.js'
import archiver from 'archiver'

export const config = {
  runtime: 'nodejs',
}
export const maxDuration = 300 // 5 minutes (Vercel Pro)

const supabase = serviceClient()

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const PRIVATE_BUCKET = 'gallery-images'
const MAX_IMAGES_PER_REQUEST = 500
const FETCH_CONCURRENCY = 6


interface ZipBody {
  galleryId?: string
  imageIds?: string[]
  pvt?: string
  /** P2.2: password-gallery unlock token. Required (via gallery_token_is_valid)
   *  for password galleries; no-op for non-password galleries. */
  unlockToken?: string
  filenameStem?: string
  /** Lets the client include photos they hid; checked server-side. */
  clientCode?: string
}

async function handler(req: VercelRequest, res: VercelResponse) {
  if (req.method !== 'POST') {
    res.status(405).json({ ok: false, error: 'method_not_allowed' }); return
  }
  if (!isAllowedOrigin(req.headers.origin as string | undefined)) {
    res.status(403).json({ ok: false, error: 'origin_not_allowed' }); return
  }
  if (!supabase) {
    res.status(500).json({ ok: false, error: 'supabase_not_configured' }); return
  }

  const body = (req.body || {}) as ZipBody
  const galleryId = String(body.galleryId ?? '').trim()
  const pvt = String(body.pvt ?? '').trim()
  const filenameStem = (body.filenameStem ?? 'photos').replace(/[^a-zA-Z0-9_\-]/g, '').slice(0, 60) || 'photos'
  const imageIds: string[] = Array.isArray(body.imageIds) ? body.imageIds.filter(s => typeof s === 'string') : []

  if (!galleryId || !UUID_RE.test(galleryId)) {
    res.status(400).json({ ok: false, error: 'invalid_payload' }); return
  }
  if (imageIds.length === 0) {
    res.status(400).json({ ok: false, error: 'no_images_requested' }); return
  }
  if (imageIds.length > MAX_IMAGES_PER_REQUEST) {
    res.status(400).json({ ok: false, error: 'too_many_images', max: MAX_IMAGES_PER_REQUEST }); return
  }
  if (!imageIds.every(id => UUID_RE.test(id))) {
    res.status(400).json({ ok: false, error: 'invalid_image_id' }); return
  }

  // Public-viewer token check. Mirrors signed_url's pattern but here we
  // require the token (this endpoint is gated behind PVT — the only path).
  if (!pvt) {
    res.status(401).json({ ok: false, error: 'missing_pvt' }); return
  }
  const { data: pvtOk, error: pvtErr } = await supabase.rpc('verify_public_gallery_session', {
    p_token: pvt,
    p_gallery_id: galleryId,
  })
  if (pvtErr || pvtOk !== true) {
    res.status(401).json({ ok: false, error: 'invalid_pvt' }); return
  }

  // Password galleries additionally require a valid unlock token.
  // gallery_token_is_valid returns true unconditionally for non-password
  // galleries, so this is a no-op there and an enforced gate for password ones.
  const unlockToken = String(body.unlockToken ?? '').trim()
  const { data: authzOk, error: authzErr } = await supabase.rpc('gallery_token_is_valid', {
    p_gallery_id: galleryId,
    p_token: unlockToken || null,
  })
  if (authzErr || authzOk !== true) {
    res.status(401).json({ ok: false, error: 'unlock_required' }); return
  }

  // The gallery's own settings decide what may be zipped, not the request.
  const { data: gallery } = await supabase
    .from('galleries').select('delivery_settings').eq('id', galleryId).maybeSingle()
  const ds = (gallery?.delivery_settings ?? {}) as Record<string, unknown>
  if (ds.downloadsEnabled === false) {
    res.status(403).json({ ok: false, error: 'downloads_disabled' }); return
  }
  if (ds.watermarkEnabled === true) {
    // Watermarked files are made one by one by /api/watermark; the viewer falls back to that.
    res.status(409).json({ ok: false, error: 'watermark_required' }); return
  }
  const deliversOriginals = ds.downloadQuality === 'original'

  // Verify all requested images belong to the gallery, fetch their paths.
  const { data: rows, error: rowsErr } = await supabase
    .from('images')
    .select('id, filename, original_path, original_uploaded, web_preview_path, thumbnail_path')
    .eq('gallery_id', galleryId)
    .in('id', imageIds)
  if (rowsErr) {
    console.error('[gallery-zip] db_query_failed', rowsErr.message)
    res.status(500).json({ ok: false, error: 'db_query_failed' }); return
  }

  // Photos the client hid go only to the client (valid code).
  const clientCode = String(body.clientCode ?? '').trim()
  const { data: codeOk } = clientCode
    ? await supabase.rpc('_gallery_client_code_ok', { p_gallery_id: galleryId, p_code: clientCode })
    : { data: false }
  let hiddenIds = new Set<string>()
  if (codeOk !== true) {
    const { data: hidden } = await supabase
      .from('gallery_hidden_images').select('image_id').eq('gallery_id', galleryId)
    hiddenIds = new Set((hidden ?? []).map(h => h.image_id as string))
  }
  type Row = {
    id: string
    filename: string | null
    original_path: string | null
    original_uploaded: boolean | null
    web_preview_path: string
    thumbnail_path: string | null
  }
  const allRows = ((rows ?? []) as unknown as Row[]).filter(r => !hiddenIds.has(r.id))
  if (allRows.length === 0) {
    res.status(404).json({ ok: false, error: 'no_matching_images' }); return
  }

  // Stream ZIP back to the browser.
  res.setHeader('Content-Type', 'application/zip')
  res.setHeader('Content-Disposition', `attachment; filename="${filenameStem}.zip"`)
  res.setHeader('Cache-Control', 'no-store')
  res.setHeader('X-Content-Type-Options', 'nosniff')

  const archive = archiver('zip', { zlib: { level: 5 } })
  archive.on('warning', err => { console.warn('[gallery-zip] archive warning', err) })
  archive.on('error', err => {
    console.error('[gallery-zip] archive error', err)
    try { res.end() } catch { /* ignore */ }
  })
  archive.pipe(res as unknown as NodeJS.WritableStream)

  // Pull bytes with bounded concurrency, push each into the archive as it
  // arrives. archiver is back-pressure-aware so memory stays low even on
  // large galleries.
  let cursor = 0
  let added = 0
  const seenNames = new Map<string, number>()
  const running = new Set<Promise<void>>()

  const dedupeName = (base: string): string => {
    const count = seenNames.get(base) ?? 0
    seenNames.set(base, count + 1)
    if (count === 0) return base
    const dot = base.lastIndexOf('.')
    if (dot < 0) return `${base}_${count + 1}`
    return `${base.slice(0, dot)}_${count + 1}${base.slice(dot)}`
  }

  const downloadOne = async (row: Row) => {
    // 'web'/'high' quality delivers the 2048px web copy; originals only when the gallery delivers them.
    const path = deliversOriginals && row.original_uploaded && row.original_path
      ? row.original_path
      : row.web_preview_path
    if (!path) return
    const { data, error } = await supabase!.storage.from(PRIVATE_BUCKET).download(path)
    if (error || !data) {
      console.warn('[gallery-zip] download failed', { id: row.id, error: error?.message })
      return
    }
    const buf = Buffer.from(await data.arrayBuffer())
    const safeBase = (row.filename ?? `photo_${row.id.slice(0, 8)}.jpg`).replace(/[^\w.\- ]/g, '_')
    const name = dedupeName(safeBase)
    archive.append(buf, { name })
    added += 1
  }

  while (cursor < allRows.length || running.size > 0) {
    while (cursor < allRows.length && running.size < FETCH_CONCURRENCY) {
      const p = downloadOne(allRows[cursor++]).then(() => { running.delete(p) })
      running.add(p)
    }
    if (running.size > 0) await Promise.race(running)
  }

  if (added === 0) {
    // Streaming already started; we can't switch to JSON. Just close out
    // an empty archive so the browser sees a proper (empty) ZIP rather
    // than a broken stream.
    console.warn('[gallery-zip] zero images successfully added')
  }

  await archive.finalize()
  // archive.pipe() already calls res.end via the readable stream lifecycle
}

export default withSentry('gallery-zip', handler)
