import { useEffect, useState } from 'react'
import { listClientGalleries, listClientTopPicks } from '@/shared/data/clientPortal'
import { loadPortfolioSettings, DEFAULT_SETTINGS, type PortfolioSettings } from '../portfolioSettings'
import { imgUrl, readStr, type GalleryRow, type ImageRow } from './lib'

/** Live galleries, first-image covers and top picks for one client's public portfolio. */
export function usePortfolioData(clientId: string) {
  const [loading, setLoading] = useState(true)
  const [clientName, setClientName] = useState('')
  const [studioName, setStudioName] = useState('')
  const [galleries, setGalleries] = useState<GalleryRow[]>([])
  const [topPicks, setTopPicks] = useState<ImageRow[]>([])
  const [covers, setCovers] = useState<Map<string, string>>(new Map())
  const [settings, setSettings] = useState<PortfolioSettings>(DEFAULT_SETTINGS)

  useEffect(() => {
    if (!clientId) { setLoading(false); return }
    ;(async () => {
      const { data: rows } = await listClientGalleries(clientId)
      const data = (rows ?? []) as Array<GalleryRow & { cover_path: string | null }>
      if (!data.length) { setLoading(false); return }
      setGalleries(data)
      const s0 = (data[0].delivery_settings || {}) as Record<string, unknown>
      setClientName(data[0].client_name || readStr(s0, 'clientName') || '')
      setStudioName(readStr(s0, 'studioName'))
      const cm = new Map<string, string>()
      data.forEach(g => { if (g.cover_path) cm.set(g.id, imgUrl(g.cover_path)) })
      setCovers(cm)
      const { data: picks } = await listClientTopPicks(clientId)
      if (picks) setTopPicks(picks as ImageRow[])
      setSettings(loadPortfolioSettings(clientId))
      setLoading(false)
    })()
  }, [clientId])

  return { loading, clientName, studioName, galleries, topPicks, covers, settings }
}
