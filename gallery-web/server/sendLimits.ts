// Limits on SMS/email the public forms send, counted per recipient, per IP and per
// event/questionnaire in public_send_log. Fails closed: if the count can't be read,
// nothing is sent (the form submission itself is still saved).

import { createHash } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'

export const SEND_LIMITS = {
  perRecipientPerDay: 3,
  // Guests at one venue often share an IP, so this only stops a single machine
  // cycling through numbers; Turnstile is the main defence against that.
  perIpPerHour: 100,
  perScopePerMinute: 60,
}

export type Channel = 'sms' | 'email'
export interface SendTarget { channel: Channel; recipient: string; ip: string; scopeId: string | null }
export type SendDecision = { ok: true } | { ok: false; reason: 'recipient_limit' | 'ip_limit' | 'scope_limit' | 'limiter_unavailable' }

const SALT = process.env.SEND_LOG_SALT || process.env.SUPABASE_SERVICE_ROLE_KEY || ''

export function hashKey(value: string): string {
  return createHash('sha256').update(`${SALT}:${value.trim().toLowerCase()}`).digest('hex')
}

async function countSince(sb: SupabaseClient, column: string, value: string, seconds: number): Promise<number | null> {
  const since = new Date(Date.now() - seconds * 1000).toISOString()
  const { count, error } = await sb
    .from('public_send_log')
    .select('id', { count: 'exact', head: true })
    .eq(column, value)
    .gte('created_at', since)
  if (error) { console.warn(`[send-limits] count failed on ${column}: ${error.message}`); return null }
  return count ?? 0
}

export async function sendAllowed(sb: SupabaseClient, t: SendTarget): Promise<SendDecision> {
  const perRecipient = await countSince(sb, 'recipient_hash', hashKey(`${t.channel}:${t.recipient}`), 86_400)
  if (perRecipient === null) return { ok: false, reason: 'limiter_unavailable' }
  if (perRecipient >= SEND_LIMITS.perRecipientPerDay) return { ok: false, reason: 'recipient_limit' }
  if (t.ip) {
    const perIp = await countSince(sb, 'ip_hash', hashKey(t.ip), 3_600)
    if (perIp === null) return { ok: false, reason: 'limiter_unavailable' }
    if (perIp >= SEND_LIMITS.perIpPerHour) return { ok: false, reason: 'ip_limit' }
  }
  if (t.scopeId) {
    const perScope = await countSince(sb, 'scope_id', t.scopeId, 60)
    if (perScope === null) return { ok: false, reason: 'limiter_unavailable' }
    if (perScope >= SEND_LIMITS.perScopePerMinute) return { ok: false, reason: 'scope_limit' }
  }
  return { ok: true }
}

/** Record a send attempt (successful or not: failed attempts still cost money). */
export async function recordSend(sb: SupabaseClient, t: SendTarget): Promise<void> {
  const { error } = await sb.from('public_send_log').insert({
    channel: t.channel,
    recipient_hash: hashKey(`${t.channel}:${t.recipient}`),
    ip_hash: t.ip ? hashKey(t.ip) : null,
    scope_id: t.scopeId,
  })
  if (error) console.warn(`[send-limits] record failed: ${error.message}`)
}
