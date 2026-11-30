// Event lead-capture pages (`events` table) behind a QR code at `/event/{id}`.

import { supabase } from '@/shared/lib/supabase'
import type { EventConfig } from '@/shared/types'

/** The active event with this id, or null, as `{ data, error }`. */
export async function getActiveEvent(eventId: string) {
  return supabase.rpc('get_active_event', { p_event_id: eventId }).maybeSingle<EventConfig>()
}
