// Lead questionnaires (`questionnaires` table) that prospects fill in via `/q/...`.

import { supabase } from '@/shared/lib/supabase'
import type { QuestionnaireConfig } from '@/shared/types'

/** The active questionnaire with this id or slug, or null, as `{ data, error }`. */
export async function getActiveQuestionnaire(key: { id: string } | { slug: string }) {
  const args = 'id' in key ? { p_id: key.id } : { p_slug: key.slug }
  return supabase.rpc('get_active_questionnaire', args).maybeSingle<QuestionnaireConfig>()
}
