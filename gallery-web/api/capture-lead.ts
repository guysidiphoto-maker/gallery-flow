import { serviceClient } from '../server/supabase.js'
import type { VercelRequest, VercelResponse } from '@vercel/node'
import {
  isPublicFormsEnabled, isUuid, isValidEmail, cleanText, clientIp, maskPhone,
  verifyTurnstileToken, isTurnstileConfigured,
} from '../server/publicEndpointGuards.js'
import { withSentry, captureApiError } from '../server/sentryServer.js'
import { galleryReadySms, normalizePhone, sendSms, smsSafeName } from '../server/sms.js'
import { recordSend, sendAllowed } from '../server/sendLimits.js'

// When the SMS is withheld the lead is still saved and the gallery URL returned.
const GUEST_NAME_MAX = 80
const LEAD_COLUMNS = 'id, whatsapp_status, whatsapp_message_id'

async function handler(req: VercelRequest, res: VercelResponse) {
  // Emergency kill switch — return a clean disabled response before ANY work.
  if (!isPublicFormsEnabled()) {
    return res.status(404).json({ error: 'This endpoint is not enabled' })
  }
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed' })

  const { eventId, name, phone, email, turnstileToken } = req.body || {}
  const ip = clientIp(req)

  // ── Input validation (reject garbage before any provider/DB work) ──────────
  if (!isUuid(eventId)) {
    return res.status(400).json({ ok: false, error: 'invalid_event' })
  }
  const guestName = cleanText(name, GUEST_NAME_MAX)
  if (!guestName || !smsSafeName(guestName)) {
    return res.status(400).json({ ok: false, error: 'missing_name', message: 'נא להזין שם מלא' })
  }
  const normalizedPhone = normalizePhone(cleanText(phone, 40))
  if (!normalizedPhone) {
    return res.status(400).json({ ok: false, error: 'invalid_phone', message: 'מספר הטלפון לא תקין' })
  }
  let guestEmail: string | null = null
  const rawEmail = cleanText(email, 254)
  if (rawEmail) {
    if (!isValidEmail(rawEmail)) {
      return res.status(400).json({ ok: false, error: 'invalid_email', message: 'כתובת האימייל לא תקינה' })
    }
    guestEmail = rawEmail
  }

  // ── Turnstile: block a definitively invalid token; see isTurnstileConfigured.
  const ts = await verifyTurnstileToken(cleanText(turnstileToken, 4096), ip)
  if (ts === 'invalid') {
    console.warn(`[capture-lead] blocked reason=turnstile event=${eventId} ip=${ip}`)
    return res.status(400).json({ ok: false, error: 'turnstile_failed' })
  }

  const supabase = serviceClient()
  if (!supabase) return res.status(500).json({ ok: false, error: 'Server misconfigured' })

  try {
    // Fetch event
    const { data: event, error: eventErr } = await supabase
      .from('events')
      .select('id, name, gallery_url, is_active')
      .eq('id', eventId)
      .single()

    if (eventErr || !event) {
      return res.status(404).json({ ok: false, error: 'event_not_found' })
    }
    if (!event.is_active) {
      return res.status(410).json({ ok: false, error: 'event_closed', message: 'האירוע הזה כבר לא פעיל' })
    }

    // A repeat submission keeps the guest's first details and never re-arms an SMS.
    let { data: lead } = await supabase
      .from('event_leads').select(LEAD_COLUMNS)
      .eq('event_id', eventId).eq('phone', normalizedPhone).maybeSingle()
    if (!lead) {
      const { data: inserted, error: insertErr } = await supabase
        .from('event_leads')
        .insert({ event_id: eventId, name: guestName, phone: normalizedPhone, email: guestEmail, whatsapp_status: 'pending' })
        .select(LEAD_COLUMNS)
        .single()
      if (insertErr?.code === '23505') {
        ;({ data: lead } = await supabase
          .from('event_leads').select(LEAD_COLUMNS)
          .eq('event_id', eventId).eq('phone', normalizedPhone).maybeSingle())
      } else if (insertErr) {
        await captureApiError(insertErr, { endpoint: 'capture-lead', action: 'insert_lead', status: 500, eventId, reason: 'storage_failed' })
        return res.status(500).json({ ok: false, error: 'storage_failed' })
      } else {
        lead = inserted
      }
    }
    if (!lead) return res.status(500).json({ ok: false, error: 'storage_failed' })

    if (lead.whatsapp_status === 'sent') {
      return res.status(200).json({ ok: true, galleryUrl: event.gallery_url, smsSent: true, duplicate: true })
    }

    const target = { channel: 'sms' as const, recipient: normalizedPhone, ip, scopeId: eventId }
    const withheld = ts === 'absent' && isTurnstileConfigured()
      ? 'verification_required'
      : await sendAllowed(supabase, target).then(d => (d.ok ? null : d.reason))
    if (withheld) {
      console.warn(`[capture-lead] sms withheld reason=${withheld} event=${eventId} phone=${maskPhone(normalizedPhone)} ip=${ip}`)
      await supabase.from('event_leads').update({ whatsapp_error: withheld }).eq('id', lead.id)
      return res.status(200).json({ ok: true, galleryUrl: event.gallery_url, smsSent: false, reason: withheld })
    }
    await recordSend(supabase, target)

    // Send SMS (one inline retry on failure)
    let result = await sendSms(normalizedPhone, galleryReadySms(guestName, event.gallery_url))
    if (!result.ok) {
      await new Promise(r => setTimeout(r, 2000))
      result = await sendSms(normalizedPhone, galleryReadySms(guestName, event.gallery_url))
    }

    await supabase
      .from('event_leads')
      .update({
        whatsapp_status: result.ok ? 'sent' : 'failed',
        whatsapp_message_id: result.messageId || null,
        whatsapp_error: result.error || null,
        retry_count: result.ok ? 0 : 1,
      })
      .eq('id', lead.id)

    return res.status(200).json({ ok: true, galleryUrl: event.gallery_url, smsSent: result.ok })
  } catch (err) {
    await captureApiError(err, { endpoint: 'capture-lead', status: 500, eventId, reason: 'unhandled' })
    return res.status(500).json({ ok: false, error: 'internal_error' })
  }
}

export default withSentry('capture-lead', handler)
