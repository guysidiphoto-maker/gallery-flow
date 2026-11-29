// "Find my photos": the `rekognition` edge function compares a selfie with the
// gallery's faces (AWS Rekognition) and returns matching image ids + rows.

import { supabase } from '@/shared/lib/supabase'
import { ensurePublicSession } from '@/shared/lib/publicSession'

/** `{ data: { matches, images } | { error }, error }` for a selfie; pass the unlock token for gated galleries. */
export async function searchFacesBySelfie(galleryId: string, selfie: File | Blob, token: string | null) {
  // The search requires the gallery's viewer session.
  const session = await ensurePublicSession(galleryId, { force: true })
  const form = new FormData()
  form.append('galleryId', galleryId)
  form.append('selfie', selfie)
  if (session.token) form.append('pvt', session.token)
  if (token) form.append('token', token)
  return supabase.functions.invoke('rekognition', { body: form })
}

/** Starts (idempotent) face indexing of a gallery's photos; already indexed images are skipped. */
export async function requestGalleryFaceIndex(galleryId: string) {
  return supabase.functions.invoke('rekognition', { body: { action: 'index_gallery', galleryId } })
}
