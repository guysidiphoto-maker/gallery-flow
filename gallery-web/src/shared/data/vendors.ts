// Vendors (florists, venues …) the photographer tagged on photos; they open a
// code link to download their tagged images.

import { supabase } from '@/shared/lib/supabase'

/** The vendor behind an access code (RPC; row or one-row array, empty when invalid). */
export async function getVendorByCode(code: string) {
  return supabase.rpc('get_vendor_by_code', { p_code: code })
}

/** Photos tagged for the vendor behind `code`, in that vendor's live galleries (code-checked server-side). */
export async function getVendorImages(code: string) {
  return supabase.rpc('get_vendor_images', { p_code: code })
}

/** `{ id, name, published_at }` of the galleries holding the vendor's tagged photos. */
export async function getVendorGalleries(code: string) {
  return supabase.rpc('get_vendor_galleries', { p_code: code })
}
