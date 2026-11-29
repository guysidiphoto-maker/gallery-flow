import type { VercelRequest } from '@vercel/node'

/**
 * Vercel Cron sends `Authorization: Bearer $CRON_SECRET` when that env var is set.
 * Other headers (x-vercel-cron) can be sent by anyone, so the secret is the only
 * proof; with no secret configured, nothing is accepted.
 */
export function isCronRequest(req: VercelRequest): boolean {
  const secret = process.env.CRON_SECRET || ''
  return !!secret && req.headers.authorization === `Bearer ${secret}`
}
