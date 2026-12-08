// DEBUG-only mobile diagnostic log bridge (DEV builds only; no-op in web and Release builds).
import { MOBILE } from './mobile.js'
import * as restAlert from './rest-alert.js'

let enabled = null
let wiredErrors = false

/** Whether native DEV logging is active in this build (false unless iOS DEBUG). */
export const isDevLogEnabled = () => enabled === true

/** Reads { enabled, text, count } from the native DEBUG ring buffer. */
export async function getDevLog() {
  if (!MOBILE || typeof restAlert.getDebugLogNative !== 'function') {
    return { enabled: false, text: '', count: 0 }
  }
  const res = await restAlert.getDebugLogNative().catch(() => null)
  if (!res || res.enabled !== true) {
    enabled = false
    return { enabled: false, text: '', count: 0 }
  }
  enabled = true
  return {
    enabled: true,
    text: String(res.text || ''),
    count: Number.isFinite(res.count) ? res.count : 0,
  }
}

/** Clears both the in-memory ring and Caches/opengym-dev.log on device. */
export async function clearDevLog() {
  if (!MOBILE || typeof restAlert.clearDebugLogNative !== 'function') return false
  return restAlert.clearDebugLogNative().catch(() => false)
}

/** Appends one timestamped line to the native DEV log when enabled. */
export function devLog(tag, msg) {
  if (!MOBILE || enabled !== true || typeof restAlert.appendDebugLogNative !== 'function') return
  restAlert.appendDebugLogNative(String(tag || 'js'), String(msg || '')).catch(() => {})
}

/** Probes native DEV mode once at mobile launch and wires unhandled JS error listeners when enabled. */
export async function initDevLog() {
  if (!MOBILE) return false
  const info = await getDevLog()
  if (!info.enabled) return false
  if (!wiredErrors && typeof window !== 'undefined') {
    wiredErrors = true
    window.addEventListener('error', ev => {
      devLog('js-err', `${ev?.message || 'error'} @ ${ev?.filename || ''}:${ev?.lineno || 0}`)
    })
    window.addEventListener('unhandledrejection', ev => {
      const r = ev?.reason
      devLog('js-rej', r?.message || String(r || 'unhandledrejection'))
    })
    devLog('boot', 'js dev-log ready')
  }
  return true
}
