// Mobile build only: how the Coach should run on this phone.
//
// Two answers. "Use my self-hosted openGym" hands the whole thing to the paired server — the
// same Coach the web app has, with whatever provider its admin configured; the phone only has
// to be paired. "Bring my own API key" runs the pipeline on the phone against Anthropic,
// OpenAI, Gemini or an OpenAI-compatible endpoint, with a key that stays in secure storage.
//
// The promise this screen keeps: nothing AI-shaped is loaded until a mode is chosen. Its only
// imports from the Coach core are the provider table and the five category names — the
// catalogue, the prompts and the validator arrive through one dynamic import, behind a
// progress line that reports real steps rather than a pretend byte counter.
import { useEffect, useState } from 'react'
import { useNavigate } from 'react-router-dom'
import { useStore } from '../store/useStore.js'
import { useUI } from '../store/useUI.js'
import { t, tn } from '../lib/i18n.js'
import { MOBILE } from '../lib/mobile.js'
import { CATEGORY_TEXT } from '../lib/coach.js'
import { getApiKey, setApiKey, clearApiKey } from '../lib/coach-secrets.js'
import { coachLimits, clampCoachLimit, COACH_LIMITS } from '../lib/coach-device.js'
import { HTTP_PROVIDERS, HTTP_PROVIDER_IDS, baseUrlFor, validateBaseUrl, phoneMayCall, providerOfKey, priceTier } from '../../../api/coach/core/providers.js'
import { DATA_CATEGORIES } from '../../../api/coach/core/categories.js'
import { ConnectSheet } from './MobileOnboarding.jsx'
import { AiConsentSection } from '../components/CoachConsentSheet.jsx'
import Icon from '../components/Icon.jsx'
import { Section, Row, Button, TextField, SearchField } from '../components/ui.jsx'

// Literal t() calls, so check-source-strings sees the three lines; t(s) over a list of keys hid them.
const STEPS = () => [t('Loading the exercise catalogue…'), t('Checking the endpoint…'), t('Ready')]

// The phone calls the provider through CapacitorHttp, native networking. A model on the home
// network (llama.cpp, Ollama, LM Studio on 192.168.x.x) has no certificate a phone trusts, so
// plain http:// is allowed there (#913), and only there: providers.js phoneMayCall says what
// counts as the home network. Android lets the app speak cleartext to any host
// (network_security_config.xml, #428: it cannot scope that to address ranges) and iOS to local
// addresses (Info.plist NSAllowsLocalNetworking), so this check is what keeps a key and training
// data from ever going over the internet unencrypted. It runs again before every call
// (coach-local.js). The web app has no such screen: in a browser the Coach always runs on the
// server, which reaches http:// on its own network (an https page could not call http:// itself).
// The big cards: the ways most people get going. `local` is the compatible endpoint, found on the
// network; MiniMax and a hand-typed compatible endpoint stay one tap further, as chips.
const CARDS = [
  { id: 'openrouter', provider: 'openrouter', icon: 'sparkles', tint: 'var(--indigo)', line: () => t('Many AIs, one sign-in') },
  { id: 'anthropic', provider: 'anthropic', icon: 'bolt', tint: 'var(--orange)', line: () => t('Claude, own API key') },
  { id: 'openai', provider: 'openai', icon: 'globe', tint: 'var(--green)', line: () => t('GPT, own API key') },
  { id: 'gemini', provider: 'gemini', icon: 'star', tint: 'var(--blue)', line: () => t('Gemini, free tier') },
  { id: 'local', provider: 'compatible', icon: 'house', tint: 'var(--teal)', wide: true, title: () => t('On my network'), line: () => t('Ollama or LM Studio on your home Wi-Fi') }
]
const TIER = { free: () => t('free'), low: () => '$', mid: () => '$$', high: () => '$$$' }
const tierOf = (m, prices) => { const k = priceTier(m, prices && prices[m]); return k ? TIER[k]() : '' }
const CATEGORY_ICON = {
  plan: { icon: 'calendar', tint: 'var(--indigo)' },
  training: { icon: 'dumbbell', tint: 'var(--green)' },
  bodyweight: { icon: 'scale', tint: 'var(--teal)' },
  profile: { icon: 'person', tint: 'var(--blue)' },
  prefs: { icon: 'gear', tint: 'var(--orange)' },
}

const isCleartext = url => /^http:\/\//i.test(String(url || '').trim())
const cleartextRefused = () => t('Plain http:// only works for an address on your home network, like 192.168.x.x, a .local name or a Tailscale 100.x address. Anything on the internet needs https://.')

export default function CoachSetup() {
  const nav = useNavigate()
  const user = useStore(s => s.user)
  const config = useStore(s => s.config)
  const coachLocal = useStore(s => s.coachLocal)
  const setCoachLocal = useStore(s => s.setCoachLocal)
  const refreshConfig = useStore(s => s.refreshConfig)
  const toast = useUI(s => s.toast)
  const openSheet = useUI(s => s.openSheet)

  const [choice, setChoice] = useState(null)              // 'server' | 'byok' | null
  const [provider, setProvider] = useState(coachLocal?.provider || 'anthropic')
  const [baseUrl, setBaseUrl] = useState(coachLocal?.baseUrl || '')
  const [model, setModel] = useState(coachLocal?.model || '')
  const [key, setKey] = useState('')
  const [hasKey, setHasKey] = useState(false)
  const [models, setModels] = useState(null)
  const [prices, setPrices] = useState(null)
  const cardFor = id => (id === 'compatible' ? 'local' : CARDS.some(c => c.id === id) ? id : null)
  const [card, setCard] = useState(cardFor(coachLocal?.provider || 'anthropic'))
  const [found, setFound] = useState(null)               // local discovery: null idle, [] none, [...]
  const [orSession, setOrSession] = useState(null)       // a running OpenRouter sign-in, for the paste fallback
  const [orCode, setOrCode] = useState('')
  const [step, setStep] = useState(-1)                     // -1 idle, 0..2 running, 3 done
  const [busy, setBusy] = useState(false)
  const [switching, setSwitching] = useState(false)
  const [privacyOpen, setPrivacyOpen] = useState(() => coachLocal?.mode !== 'byok')
  // The three dials the server's admin card has and the phone never did (issue #527). Read from
  // the device file as clamped, effective values; kept in local state so a number can be typed
  // freely and is only clamped and saved when the field is left.
  const [limits, setLimits] = useState(() => coachLimits(coachLocal))

  useEffect(() => { if (!MOBILE) nav('/settings', { replace: true }) }, [])
  useEffect(() => { getApiKey().then(k => setHasKey(!!k)) }, [])
  // Ask the paired server afresh: the admin may have switched the Coach on since this phone booted.
  useEffect(() => { if (user) refreshConfig() }, [user])
  useEffect(() => {
    setLimits(coachLimits(coachLocal))
    setPrivacyOpen(coachLocal?.mode !== 'byok')
  }, [coachLocal])

  const selectProvider = next => {
    setProvider(next)
    setModels(null)
    setPrices(null)
    setModel(coachLocal?.provider === next ? (coachLocal?.model || '') : '')
  }

  const editLimit = (k, raw) => setLimits(l => ({ ...l, [k]: raw }))
  const commitLimit = k => {
    const clamped = clampCoachLimit(k, limits[k])
    setLimits(l => ({ ...l, [k]: clamped }))
    setCoachLocal({ limits: { ...limits, [k]: clamped } })
  }

  const meta = HTTP_PROVIDERS[provider] || {}
  const host = hostOf(baseUrlFor(provider, { providerOptions: { [provider]: { baseUrl } } }))
  const serverHasCoach = !!(user && config?.coach?.enabled)

  const useServer = async () => {
    if (!user) return openSheet(close => <ConnectSheet close={close} />)
    await setCoachLocal({ mode: 'server' })
    toast(t('The Coach is on'))
    nav('/coach')
  }

  // The lazy load, and the reachability check, as three real steps.
  // `typed`: a key just pasted, tested before React has the state for it (the Gemini flow).
  const prepare = async (typed, opts = {}) => {
    const fresh = typeof typed === 'string' ? typed : key
    const p = opts.provider || provider
    const pMeta = HTTP_PROVIDERS[p] || {}
    const pBase = opts.baseUrl !== undefined ? opts.baseUrl : (opts.provider ? '' : baseUrl)
    const v = validateBaseUrl(pMeta.baseUrl ? pBase : '')
    if (!v.ok) { toast(v.error); return null }
    // An empty field passes the validator on purpose: for a provider with a fixed endpoint,
    // empty means the default. This one has no default, so empty is nowhere to call.
    if (pMeta.baseUrl && !pMeta.defaultBase && !v.value) { toast(t('Enter the endpoint URL')); return null }
    if (v.value && !phoneMayCall(v.value)) { toast(cleartextRefused()); return null }
    setBusy(true); setStep(0)
    try {
      const k = fresh.trim() || await getApiKey()
      if (!pMeta.keyOptional && !k) { setStep(-1); toast(t('Enter your API key')); return null }
      const local = await import('../lib/coach-local.js')
      setStep(1)
      const r = await local.localModels({ provider: p, baseUrl: v.value }, k)
      if (!r.ok) { setStep(-1); toast(t('Could not reach the provider: {0}', r.error)); return null }
      setModels(r.models)
      setPrices(r.prices || null)

      setStep(2)
      const curModel = opts.model !== undefined ? opts.model : model
      let nextModel = curModel
      if (!curModel && pMeta.defaultModel && r.models.includes(pMeta.defaultModel)) nextModel = pMeta.defaultModel
      if (nextModel !== model || opts.model !== undefined) setModel(nextModel)
      return { models: r.models, prices: r.prices || null, model: nextModel, baseUrl: v.value, provider: p, meta: pMeta }
    } catch (e) {
      setStep(-1); toast(e.message || t('Could not connect')); return null
    } finally { setBusy(false) }
  }

  const save = async () => {
    // The same check "List models" makes. The endpoint field stays editable after a successful
    // listing, and taking `.value` off an unchecked result turned a typo into `baseUrl: null` —
    // saved, "The Coach is on", and the phone pointed at nothing.
    const v = validateBaseUrl(meta.baseUrl ? baseUrl : '')
    if (!v.ok) return toast(v.error)
    if (meta.baseUrl && !meta.defaultBase && !v.value) return toast(t('Enter the endpoint URL'))
    const chosen = model || meta.defaultModel
    if (!chosen) return toast(t('Pick a model'))
    // The endpoint can still be edited after the models were listed.
    if (v.value && !phoneMayCall(v.value)) return toast(cleartextRefused())
    setBusy(true)
    try {
      // The mode first, the key second: the settings file is the cheap, reliable write, the
      // key goes through the platform's secure store, which is the step that can misbehave.
      // Either way the user hears what happened instead of watching a greyed-out button (#42).
      await setCoachLocal({ mode: 'byok', provider, model: chosen, baseUrl: meta.baseUrl ? v.value : null })
      if (key.trim()) { await setApiKey(key.trim()); setHasKey(true); setKey('') }
      toast(t('The Coach is on'))
      nav('/coach')
    } catch (e) {
      toast(e?.message || t('Could not connect'))
    } finally { setBusy(false) }
  }

  // A pasted key that has another provider's shape switches to that provider, said out loud.
  const onKey = v => {
    const before = key
    setKey(v)
    const other = providerOfKey(v)
    if (other && other !== provider && HTTP_PROVIDERS[other]) {
      selectProvider(other)
      setCard(cardFor(other))
      toast(t('That looks like a {0} key, so I switched to {0}.', HTTP_PROVIDERS[other].label))
      return
    }
    // A whole key pasted in one go, of this provider's shape: test it straight away, so the
    // one-minute Gemini flow ends on "It works!" without another tap.
    if (other === provider && v.trim().length >= 30 && v.length - before.length > 20 && !busy) prepare(v)
  }
  const pasteKey = async () => {
    let v = ''
    try { v = (await navigator.clipboard?.readText?.()) || '' } catch { /* refused: say so below */ }
    if (!v.trim()) return toast(t('Nothing to paste. Copy the key first, then try again.'))
    onKey(v.trim())
  }
  const pick = c => { setCard(c.id); selectProvider(c.provider); setFound(null); setOrSession(null) }

  // A key from OpenRouter's own sign-in goes where a pasted one would, then the models are listed.
  const gotOpenRouterKey = async k => {
    await setApiKey(k); setHasKey(true); setKey(''); setOrSession(null); setOrCode('')
    toast(t('Signed in with OpenRouter'))
    await prepare()
  }
  const signInOpenRouter = async () => {
    setBusy(true)
    const m = await import('../lib/openrouter-signin.js')
    const sess = await m.phoneSession()
    setOrSession(sess)
    try { await gotOpenRouterKey(await m.phoneSignIn({ session: sess })) }
    catch (e) { if (e?.code !== 'cancelled') toast(t('The OpenRouter sign-in did not work: {0}', e.message)) }
    finally { setBusy(false) }
  }
  const redeemOpenRouter = async () => {
    if (!orSession) return
    setBusy(true)
    try { await gotOpenRouterKey(await orSession.redeem(orCode)) }
    catch (e) { toast(e?.code === 'nocode' ? t('That doesn’t look like a code from OpenRouter.') : t('The OpenRouter sign-in did not work: {0}', e.message)) }
    finally { setBusy(false) }
  }
  const pasteInstead = async () => {
    const sess = orSession || await (await import('../lib/openrouter-signin.js')).phoneSession()
    setOrSession(sess)
    window.open(sess.headlessUrl, '_blank', 'noopener')
  }

  // Ollama, LM Studio or llama.cpp: the paired server's machine first, then this phone's own names.
  const findLocal = async () => {
    setBusy(true); setFound(null)
    try {
      const { candidatesFor, discoverLocal } = await import('../../../api/coach/core/local-discovery.js')
      const { loadRemote } = await import('../lib/remote.js')
      const remote = await loadRemote().catch(() => null)
      const hosts = [hostOf(remote?.url || '').replace(/:\d+$/, ''), 'localhost', 'ollama.local', 'lmstudio.local'].filter(Boolean)
      const local = await import('../lib/coach-local.js')
      setFound(await discoverLocal(candidatesFor(hosts), { fetch: local.guardedFetch }))
    } catch { setFound([]) }
    finally { setBusy(false) }
  }
  const useFound = f => { setBaseUrl(f.base); setModels(f.models); setPrices(null); setStep(2); if (f.models[0]) setModel(f.models[0]) }

  const turnOff = async () => {
    await clearApiKey(); setHasKey(false)
    await setCoachLocal({ mode: 'off' })
    const local = await import('../lib/coach-local.js').catch(() => null)
    if (local) await local.localForget()
    setChoice(null)
    toast(t('The Coach is off'))
  }

  const current = coachLocal?.mode === 'server' ? t('Running on your server.')
    : coachLocal?.mode === 'byok' ? t('Running on this phone with your key.')
    : t('Not set up yet.')
  const activeProvider = coachLocal?.mode === 'byok' ? HTTP_PROVIDERS[coachLocal.provider] : null
  const activeModel = coachLocal?.mode === 'byok' ? (coachLocal.model || activeProvider?.defaultModel || t('Default')) : ''
  const openModelSheet = (list, priceMap, selected, pMeta, onPick) => {
    openSheet(close => <ModelPickerSheet models={list} prices={priceMap} selected={selected} providerMeta={pMeta} onPick={onPick} close={close} />)
  }
  const changeModel = async () => {
    const p = coachLocal?.provider || provider
    const b = coachLocal?.baseUrl || ''
    const m = coachLocal?.model || ''
    setCard(cardFor(p))
    selectProvider(p)
    setBaseUrl(b)
    setModel(m)
    setKey('')
    setSwitching(true)
    try {
      const res = await prepare('', { provider: p, baseUrl: b, model: m })
      if (!res) { setChoice('byok'); return }
      openModelSheet(res.models, res.prices, res.model, res.meta, async picked => {
        setModel(picked)
        try {
          await setCoachLocal({
            mode: 'byok',
            provider: res.provider,
            model: picked,
            baseUrl: res.meta.baseUrl ? res.baseUrl : null
          })
          toast(t('Switched to {0}.', picked))
        } catch (e) {
          toast(e?.message || t('Could not connect'))
        }
      })
    } finally { setSwitching(false) }
  }

  return <div className="narrow">
    <div className="hdr">
      <button className="iconbtn" data-back="/settings" onClick={() => nav('/settings')} aria-label={t('Back')}><Icon name="chevronLeft" /></button>
      <div style={{ flex: 1, marginInlineStart: 12 }}><h1>{t('AI Coach')}</h1></div>
    </div>

    {coachLocal?.mode === 'byok' && <Section title={t('Active model')}>
      <Row icon="sparkles" iconTint="var(--acc)" title={<span translate="no">{activeModel}</span>}
        subtitle={activeProvider?.label || coachLocal.provider}>
        <Button size="sm" variant="tinted" disabled={busy} onClick={changeModel}>
          {switching ? t('Loading…') : t('Change')}
        </Button>
      </Row>
    </Section>}

    <Section title={t('How should the Coach run?')} footer={<>{current} {t('Also unlocks custom Coach voice lines.')}</>}>
      <Row icon="rocket" iconTint="var(--indigo)" title={t('Use my self-hosted openGym')}
        subtitle={user ? (serverHasCoach ? t('Runs through your openGym server. Nothing new leaves your phone.') : config == null ? t('Loading…') : t('Not enabled on your server. Ask its admin, or use your own key below.')) : t('Connect to my server')}
        accessory="chevron" onClick={() => { if (!user || serverHasCoach) useServer(); else setChoice(c => c === 'server' ? null : 'server') }} />
      <Row icon="key" iconTint="var(--orange)" title={t('Bring my own API key')}
        subtitle={t('Calls the provider from your phone using your key and account.')}
        accessory="chevron" onClick={() => setChoice(c => c === 'byok' ? null : 'byok')} />
    </Section>

    <Section footer={t('No API key needed. Connects openGym to your existing plan.')}>
      <Row icon="chat" iconTint="var(--blue)" title={t('Use your Claude, ChatGPT or Gemini plan')} subtitle={t('Connect openGym to the app you already pay for')}
        accessory="chevron" onClick={() => nav('/assistants')} />
    </Section>

    {choice === 'server' && !serverHasCoach && <div className="card">
      <div className="muted small">{t('Not enabled on your server. Ask its admin, or use your own key below.')}</div>
    </div>}

    {choice === 'byok' && <div className="cs-byok">
      <Section title={t('Pick your AI')}>
        <div className="cs-cards">
          {CARDS.map(c => <button key={c.id} type="button" className={'cs-card' + (c.wide ? ' wide' : '') + (card === c.id ? ' on' : '')} disabled={busy} aria-pressed={card === c.id} onClick={() => pick(c)}>
            <span className="cs-card-i" style={{ color: c.tint }}><Icon name={c.icon} /></span>
            <span className="cs-card-b">
              <span className="cs-card-t">{c.title ? c.title() : HTTP_PROVIDERS[c.provider].label}</span>
              <span className="cs-card-s">{c.line()}</span>
            </span>
          </button>)}
        </div>
        <div className="cs-more">
          {HTTP_PROVIDER_IDS.filter(id => !CARDS.some(c => c.provider === id && c.id !== 'local')).map(id => <button key={id} className={'chip' + (id === provider && !card ? ' on' : '')} disabled={busy}
            onClick={() => { setCard(null); selectProvider(id); setFound(null) }}>{HTTP_PROVIDERS[id].label}</button>)}
        </div>
      </Section>

      {card === 'local' && <Section title={t('On my network')} footer={t('Looks for Ollama, LM Studio and llama.cpp on your server or home network.')}>
        <Row icon="magnifier" iconTint="var(--teal)" title={t('Find it for me')} accessory="chevron" onClick={busy ? undefined : findLocal} />
        {found && !found.length && <div className="muted small" style={{ padding: '4px 12px 10px' }}>{t('Nothing answered. Type its address below, like http://192.168.1.20:11434.')}</div>}
        {(found || []).map(f => <Row key={f.base} icon="check" iconTint="var(--green)" title={f.kind} subtitle={f.base + ' · ' + tn('{0} model', '{0} models', f.models.length)} accessory="chevron" onClick={() => useFound(f)} />)}
      </Section>}

      {meta.baseUrl && <Section title={t('Endpoint')}
        footer={isCleartext(baseUrl) && !phoneMayCall(baseUrl) ? <span style={{ color: 'var(--red)' }}>{cleartextRefused()}</span> : t('Plain http only on your home network')}>
        <div style={{ padding: '8px 12px' }}>
          <TextField value={baseUrl} placeholder="https://ollama.example.com" inputMode="url" autoCapitalize="none" autoCorrect="off"
            onChange={e => setBaseUrl(e.target.value)} />
        </div>
      </Section>}

      {meta.signIn === 'pkce' && <Section title={t('Sign in')} footer={t('Creates a key just for this phone using your OpenRouter balance. Revoke it there anytime.')}>
        <div className="row" style={{ gap: 8, flexWrap: 'wrap', padding: '8px 12px' }}>
          <Button variant="primary" icon="person" disabled={busy} onClick={signInOpenRouter}>{t('Sign in with OpenRouter')}</Button>
          <Button variant="tinted" disabled={busy} onClick={pasteInstead}>{t('Paste a code instead')}</Button>
        </div>
        {orSession && <div className="row" style={{ gap: 8, padding: '0 12px 10px' }}>
          <div style={{ flex: 1 }}><TextField value={orCode} placeholder={t('Code from OpenRouter')} autoCapitalize="none" autoCorrect="off" onChange={e => setOrCode(e.target.value)} /></div>
          <Button disabled={busy || !orCode.trim()} onClick={redeemOpenRouter}>{t('Use code')}</Button>
        </div>}
      </Section>}

      <Section title={meta.signIn === 'pkce' ? t('Or paste a key') : t('API key')} footer={t('Saved safely on this phone. Only sent to the AI provider.')}>
        <div style={{ padding: '8px 12px' }}>
          <TextField value={key} type="password" placeholder={hasKey ? '••••••••  ' + t('(saved)') : (meta.keyPlaceholder || 'sk-…')} autoCapitalize="none" autoCorrect="off"
            onChange={e => onKey(e.target.value)} />
        </div>
        {provider === 'gemini' && <ol className="cs-steps">
          <li>{t('Open Google AI Studio and sign in.')}</li>
          <li>{t('Tap Create API key and copy it.')}</li>
          <li>{t('Come back and paste it here. We test it automatically.')}</li>
        </ol>}
        {meta.keyUrl && <Row icon="link" iconTint="var(--acc)" title={provider === 'gemini' ? t('Open Google AI Studio') : t('Get a key from {0}', meta.label)} subtitle={hostOf(meta.keyUrl)} accessory="chevron" onClick={() => window.open(meta.keyUrl, '_blank', 'noopener')} />}
        {provider === 'anthropic' && <Row icon="lightbulb" iconTint="var(--yellow)" title={t('Have Claude Max? Use your monthly API credits')}
          subtitle={t('Works with Max, Ultra and Team. Link Console under Billing on claude.ai.')} accessory="chevron" onClick={() => window.open('https://platform.claude.com/settings/keys', '_blank', 'noopener')} />}
        <Row icon="clipboard" iconTint="var(--grey)" title={t('Paste the key')} accessory="none" onClick={busy ? undefined : pasteKey} />
      </Section>

      <Section title={t('What leaves this phone')}
        footer={t('Sent straight to {0} with your key. No one else sees it.', host || meta.label)}>
        {coachLocal?.mode === 'byok' && <button type="button" className="cs-priv-tog" aria-expanded={privacyOpen} onClick={() => setPrivacyOpen(o => !o)}>
          <span className="cs-priv-tog-t">{t('Review what is shared')}</span>
          <span className="cs-priv-ch" aria-hidden="true"><Icon name="chevronDown" /></span>
        </button>}
        {privacyOpen && <div className="cs-priv-list">
          {DATA_CATEGORIES.map(k => {
            const [title, sub] = CATEGORY_TEXT[k]?.() || [k, '']
            const ic = CATEGORY_ICON[k] || { icon: 'list', tint: 'var(--label-2)' }
            return <div key={k} className="cs-priv-item">
              <span className="cs-priv-i" style={{ color: ic.tint }} aria-hidden="true"><Icon name={ic.icon} /></span>
              <div className="cs-priv-b">
                <div className="lrow-t">{title}</div>
                {sub && <div className="lrow-s">{sub}</div>}
              </div>
            </div>
          })}
        </div>}
      </Section>

      {step >= 0 && <div className="card">
        {STEPS().map((s, i) => <div key={s} className="row" style={{ gap: 8, padding: '3px 0', opacity: i > step ? .4 : 1 }}>
          <span style={{ color: i < step || step === 2 ? 'var(--green)' : i === step ? 'var(--acc)' : 'var(--dim)' }}><Icon name={i < step || step === 2 ? 'check' : 'hourglass'} /></span>
          <span className="small">{s}</span>
        </div>)}
      </div>}

      {models && step === 2 && <div className="cs-ok" role="status"><Icon name="checkCircle" /> {tn('It works! {0} model to pick from.', 'It works! {0} models to pick from.', models.length)}</div>}

      {models && <Section title={t('Model')}>
        <Row icon="sparkles" iconTint="var(--acc)"
          title={<span translate="no">{model || t('Pick a model')}</span>}
          subtitle={model ? (tierOf(model, prices) ? `${meta.label} · ${tierOf(model, prices)}` : meta.label) : t('Tap to choose')}
          accessory="chevron"
          onClick={() => openModelSheet(models, prices, model, meta, picked => setModel(picked))} />
      </Section>}

      {/* The server's admin card, for the person who owns this phone: in BYOK mode there is no
          other profile, so the limits protect nobody but the account already holding the key. */}
      <Section title={t('Advanced')}>
        <LimitRow label={t('Max output tokens')} hint={t('Max length of one reply. Raise this if plans get cut short.')}
          value={limits.maxOutputTokens} min={COACH_LIMITS.maxOutputTokens.min} max={COACH_LIMITS.maxOutputTokens.max}
          onChange={v => editLimit('maxOutputTokens', v)} onCommit={() => commitLimit('maxOutputTokens')} />
        <LimitRow label={t('Daily runs')} hint={t('Max AI requests per day. 0 means unlimited.')}
          value={limits.daily} min={COACH_LIMITS.daily.min} max={COACH_LIMITS.daily.max}
          onChange={v => editLimit('daily', v)} onCommit={() => commitLimit('daily')} />
        <LimitRow label={t('Max message length')} hint={t('Max characters you can send per message.')}
          value={limits.maxMessageLen} min={COACH_LIMITS.maxMessageLen.min} max={COACH_LIMITS.maxMessageLen.max}
          onChange={v => editLimit('maxMessageLen', v)} onCommit={() => commitLimit('maxMessageLen')} />
      </Section>

      <div className="cs-actions">
        {!models
          ? <Button variant="primary" icon="sparkles" disabled={busy} onClick={prepare}>{t('Test it')}</Button>
          : <Button variant="primary" icon="check" disabled={busy} onClick={save}>{t('Save and use the Coach')}</Button>}
        {models && <Button disabled={busy} onClick={prepare}>{t('Test it')}</Button>}
      </div>
    </div>}

    {coachLocal?.mode && coachLocal.mode !== 'off' && <AiConsentSection />}

    {coachLocal?.mode && coachLocal.mode !== 'off' && <Section title={t('Controls')}>
      <Row icon="signOut" iconTint="var(--red)" title={t('Turn the Coach off on this phone')} danger onClick={turnOff} />
    </Section>}
  </div>
}

function ModelPickerSheet({ models, prices, selected, providerMeta, onPick, close }) {
  const [q, setQ] = useState('')
  const needle = q.trim().toLowerCase()
  const list = needle ? models.filter(m => m.toLowerCase().includes(needle)) : models
  const def = providerMeta?.defaultModel
  return <>
    <h3>{t('Pick a model')}</h3>
    {models.length > 8 && <div className="picker-search">
      <SearchField value={q} onChange={e => setQ(e.target.value)} onClear={() => setQ('')} placeholder={t('Search…')} />
    </div>}
    {list.length === 0 ? (
      <div className="empty"><div className="ico"><Icon name="magnifier" /></div>{t('Nothing matches that. Try fewer words.')}</div>
    ) : (
      <div className="sect-b cs-mlist">
        {list.map(m => {
          const rawTier = priceTier(m, prices && prices[m])
          const tier = rawTier ? TIER[rawTier]() : ''
          const isDef = def === m
          const isOn = selected === m
          return <button key={m} type="button" className="lrow tap" onClick={() => { onPick(m); close() }}>
            <span className="lrow-m">
              <span className="lrow-t" translate="no">{m}</span>
              {isDef && <span className="lrow-s">{t('Default')}</span>}
            </span>
            {tier && <span className={'cs-tier' + (rawTier === 'free' ? ' free' : '')}>{tier}</span>}
            {isOn && <Icon name="check" className="lrow-k" />}
          </button>
        })}
      </div>
    )}
    <div style={{ height: 8 }} />
  </>
}

const hostOf = url => { try { return new URL(url).host } catch { return '' } }

// One numeric dial of the Advanced section: a label and its hint on the left, a plain number
// field on the right, clamped and saved when it is left rather than on every keystroke — a
// floor applied mid-typing turns a just-typed "1" into "1024".
function LimitRow({ label, hint, value, min, max, onChange, onCommit }) {
  return <div className="row between" style={{ gap: 12, padding: '10px 12px', alignItems: 'flex-start' }}>
    <div style={{ minWidth: 0 }}>
      <div style={{ fontWeight: 500 }}>{label}</div>
      <div className="muted small">{hint}</div>
    </div>
    <div style={{ width: 118, flex: 'none' }}>
      <TextField type="number" inputMode="numeric" min={min} max={max} value={value}
        onChange={e => onChange(e.target.value)} onBlur={onCommit} />
    </div>
  </div>
}
