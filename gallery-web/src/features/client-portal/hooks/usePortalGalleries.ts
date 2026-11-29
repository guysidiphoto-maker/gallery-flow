import { useEffect, useState } from 'react'
import { storageUrl } from '@/shared/lib/supabase'
import { clientHasLegacyPin, listClientGalleries } from '@/shared/data/clientPortal'

export interface PortalGalleryRow {
  id: string; name: string; client_name: string | null; image_count: number
  published_at: string | null; delivery_settings: Record<string, unknown> | null
}

/** Live galleries of the client, their first-image covers, and whether a legacy PIN gates them. */
export function usePortalGalleries(clientId: string, resolveErr: string | null) {
  const [galleries, setGalleries] = useState<PortalGalleryRow[]>([])
  const [covers, setCovers] = useState<Map<string, string>>(new Map())
  const [hasPin, setHasPin] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [loading, setLoading] = useState(true)

  useEffect(() => {
    if (!clientId) {
      // Slug URL still resolving (stay loading) or resolution failed.
      if (resolveErr) { setError(resolveErr); setLoading(false) }
      return
    }
    load()
    async function load() {
      const { data, error: e } = await listClientGalleries(clientId)
      const rows = (data ?? []) as Array<PortalGalleryRow & { cover_path: string | null }>
      if (e || !rows.length) { setError(e ? 'Could not load' : 'No galleries found'); setLoading(false); return }
      setGalleries(rows)
      setHasPin(await clientHasLegacyPin(clientId))
      const cm = new Map<string, string>()
      rows.forEach(g => { if (g.cover_path) cm.set(g.id, storageUrl('gallery-images', g.cover_path)) })
      setCovers(cm)
      setLoading(false)
    }
  }, [clientId, resolveErr])

  return { galleries, covers, hasPin, error, loading }
}
