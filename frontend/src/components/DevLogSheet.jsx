import { useEffect, useState } from 'react'
import { MOBILE } from '../lib/mobile.js'
import { clearDevLog, getDevLog } from '../lib/dev-log.js'
import { useUI } from '../store/useUI.js'
import { Button, Row, Section } from './ui.jsx'

async function copyText(str) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(str)
      return true
    }
  } catch {}
  try {
    const ta = document.createElement('textarea')
    ta.value = str
    ta.style.position = 'fixed'
    ta.style.opacity = '0'
    document.body.appendChild(ta)
    ta.select()
    const ok = document.execCommand('copy')
    ta.remove()
    return ok
  } catch {
    return false
  }
}

function DevLogSheet({ close, onChanged }) {
  const [text, setText] = useState('')
  const [count, setCount] = useState(0)

  const reload = () => {
    getDevLog().then(d => {
      setText(d.text)
      setCount(d.count)
      onChanged?.(d.count)
    })
  }

  useEffect(() => { reload() }, [])

  const onCopy = async () => {
    const ok = await copyText(text)
    useUI.getState().toast(ok ? 'Copied debug log' : 'Could not copy log')
  }

  const onClear = async () => {
    await clearDevLog()
    reload()
    useUI.getState().toast('Cleared debug log')
  }

  return <>
    <h3>Dev debug log ({count})</h3>
    <div style={{ display: 'flex', gap: 8, margin: '8px 0 10px' }}>
      <Button variant="primary" size="sm" onClick={onCopy}>Copy log</Button>
      <Button variant="tinted" size="sm" onClick={reload}>Refresh</Button>
      <Button variant="ghost" size="sm" onClick={onClear}>Clear</Button>
    </div>
    <pre style={{
      margin: '0 0 12px',
      padding: 12,
      maxHeight: '52vh',
      overflow: 'auto',
      borderRadius: 12,
      background: 'var(--surface-2, rgba(128,128,128,.12))',
      fontSize: 11,
      lineHeight: 1.38,
      fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
      whiteSpace: 'pre-wrap',
      wordBreak: 'break-word',
      userSelect: 'text',
      WebkitUserSelect: 'text',
    }}>{text || 'No events recorded yet.'}</pre>
    <Button variant="tinted" onClick={close}>Done</Button>
  </>
}

/** Shown only on native DEBUG builds (hidden automatically on web and Release builds). */
export function DevLogRow({ wrapped = false }) {
  const [info, setInfo] = useState({ enabled: false, count: 0 })

  useEffect(() => {
    if (!MOBILE) return
    let alive = true
    getDevLog().then(d => { if (alive && d.enabled) setInfo({ enabled: true, count: d.count }) })
    return () => { alive = false }
  }, [])

  if (!info.enabled) return null

  const open = () => useUI.getState().openSheet(close => (
    <DevLogSheet close={close} onChanged={count => setInfo(x => ({ ...x, count }))} />
  ))

  const row = <Row icon="wrench" iconTint="var(--orange)" title="Dev debug log"
    subtitle="Audio, voice, and watch events (DEV build)"
    value={String(info.count)} accessory="chevron" onClick={open} />
  return wrapped ? <Section>{row}</Section> : row
}
