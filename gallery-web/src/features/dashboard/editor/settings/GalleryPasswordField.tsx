import { useState } from 'react'
import { Button, Input } from '@/shared/ui'
import { useEditor, useOpenGallery } from '../EditorContext'

// Guests must enter this password before any photo is sent to them. Only a hash
// is stored, so the current password can't be shown, only replaced or removed.
export function GalleryPasswordField() {
  const { settings: { setGalleryPassword } } = useEditor()
  const gallery = useOpenGallery()
  const isSet = gallery.access_type === 'password'
  const [value, setValue] = useState('')
  const [busy, setBusy] = useState(false)

  async function save(password: string) {
    setBusy(true)
    const ok = await setGalleryPassword(password)
    setBusy(false)
    if (ok) setValue('')
  }

  return (
    <div className="border-t border-line pt-3.5">
      <label htmlFor="gallery-password-input" className="mb-1.5 block text-[12px] font-medium text-ink">
        סיסמה לגלריה
      </label>
      <div className="flex gap-2">
        <Input
          id="gallery-password-input"
          type="password"
          dir="ltr"
          autoComplete="new-password"
          value={value}
          onChange={e => setValue(e.target.value)}
          placeholder={isSet ? 'הזינו סיסמה חדשה להחלפה' : 'לפחות 6 תווים'}
          disabled={busy}
          className="flex-1 px-[13px] py-[11px] text-left text-[14px]"
        />
        <Button size="sm" onClick={() => void save(value)} disabled={busy || value.trim().length < 6}>
          {isSet ? 'החלפה' : 'הגנה'}
        </Button>
      </div>
      <div className="mt-1.5 flex items-center justify-between gap-2 text-[11px] leading-normal text-muted">
        <span>{isSet
          ? 'הגלריה מוגנת. אורחים יראו תמונות רק אחרי הזנת הסיסמה.'
          : 'ללא סיסמה, כל מי שיש לו את הקישור רואה את הגלריה.'}</span>
        {isSet && (
          <Button variant="link" size="sm" onClick={() => void save('')} disabled={busy}>
            הסרת הסיסמה
          </Button>
        )}
      </div>
    </div>
  )
}
