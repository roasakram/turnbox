import type { EngineInterface, Register } from 'claude-code'

// turnbox: when a session finishes a reply and waits on the person, write a card
// (title, short summary, suggested replies) that Turnbox.app draws in the screen
// corner, and send a reply typed on that card back into this session.
// The two sides talk through small JSON files in ~/.claude/turnbox/.

type $ = EngineInterface

const DATA_DIR = '.claude/turnbox'
const APP_PATH = 'Applications/Turnbox.app'
const AGENT_LABEL = 'io.github.roasakram.turnbox'
const POLL_MS = 500
const MAX_REPLY = 4000
const MAX_SUMMARY = 220
const MAX_OPTION = 40
const SUMMARY_TIMEOUT_MS = 8000

export type Card = {
  sessionId: string
  title: string
  project: string
  summary: string
  options: string[]
  createdAt: number
  /** The desktop app's id for this session (local_…), when the app runs it: the card's Open button. */
  hostSessionId?: string
}

const SYSTEM = [
  "You turn a coding assistant's finished reply into a small notification card for the user.",
  'Answer with one JSON object and nothing else: {"title": string, "summary": string, "options": string[]}.',
  'title: 2 to 4 words naming what this session is working on, Title Case, no punctuation. If a current title is given and still fits, repeat it.',
  `summary: 1 to 3 short plain sentences, under ${MAX_SUMMARY} characters, saying what was done or found and what the user has to decide or do. No code, commands, file paths, URLs, markdown or emoji.`,
  `options: only when the reply asks the user a question or offers choices, up to 3 short replies the user could send back, each under ${MAX_OPTION} characters, written as the user would type them. Otherwise an empty list.`,
].join('\n')

// ---------- pure helpers (exported for the tests) ----------

/** Plain text fit for a card line: no markdown, code, URLs or paths, cut at `max`. */
export const clean = (raw: string, max: number): string => {
  let text = raw
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/https?:\/\/\S+/gi, ' ')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^\s*(?:[-*+]|\d+\.)\s+/gm, '')
    .replace(/[*_#>|]/g, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (text.length <= max) return text
  const cut = text.slice(0, max)
  const end = Math.max(cut.lastIndexOf('. '), cut.lastIndexOf('! '), cut.lastIndexOf('? '))
  text = end > 40 ? cut.slice(0, end + 1) : `${cut.slice(0, cut.lastIndexOf(' ')).trim()}…`
  return text
}

/** Fallback when the model gives nothing: the reply's first two sentences. */
export const firstSentences = (answer: string): string => {
  const prose = answer
    .replace(/```[\s\S]*?```/g, ' ')
    .split('\n')
    .filter(line => line.trim() !== '' && !/^\s*(?:#|\||[-*+]\s|\d+\.\s)/.test(line))
    .join(' ')
  const sentences = prose.match(/[^.!?]+[.!?]+/g) ?? [prose]
  return clean(sentences.slice(0, 2).join(' '), MAX_SUMMARY)
}

/** The model's JSON, read leniently; undefined when there is no usable summary. */
export const parseCard = (
  text: string,
): { title: string; summary: string; options: string[] } | undefined => {
  const start = text.indexOf('{')
  const end = text.lastIndexOf('}')
  if (start < 0 || end <= start) return undefined
  try {
    const raw = JSON.parse(text.slice(start, end + 1)) as Record<string, unknown>
    const summary = typeof raw.summary === 'string' ? clean(raw.summary, MAX_SUMMARY) : ''
    if (summary === '') return undefined
    const title = typeof raw.title === 'string' ? clean(raw.title, 40) : ''
    const options = Array.isArray(raw.options)
      ? raw.options
          .filter((o): o is string => typeof o === 'string')
          .map(o => clean(o, MAX_OPTION))
          .filter(o => o !== '')
          .slice(0, 3)
      : []
    return { title, summary, options }
  } catch {
    return undefined
  }
}

/** The reply text from a reply file, or undefined when it is empty or not ours. */
export const parseReply = (text: string, sessionId: string): string | undefined => {
  try {
    const raw = JSON.parse(text) as { text?: unknown; sessionId?: unknown }
    if (raw.sessionId !== undefined && raw.sessionId !== sessionId) return undefined
    const reply = typeof raw.text === 'string' ? raw.text.trim().slice(0, MAX_REPLY) : ''
    return reply === '' ? undefined : reply
  } catch {
    return undefined
  }
}

/** A missing or unreadable setting means on. */
export const parseSetting = (text: string | undefined): boolean => {
  try {
    return (JSON.parse(text ?? '{}') as { isOn?: unknown }).isOn !== false
  } catch {
    return true
  }
}

const baseName = (path: string): string => path.replace(/\/+$/, '').split('/').pop() || 'Claude'

// ---------- the mod ----------

const st: {
  isInteractive: boolean
  titles: Map<string, string>
  isPolling: boolean
  poll: { cancel: () => void } | undefined
  hasHintedSetup: boolean
} = { isInteractive: false, titles: new Map(), isPolling: false, poll: undefined, hasHintedSetup: false }

async function home($: $): Promise<string> {
  return `${(await $.env.get('HOME')) ?? ''}/${DATA_DIR}`
}

async function paths($: $) {
  const dir = await home($)
  const id = await $.session.id()
  return {
    dir,
    id,
    card: `${dir}/cards/${id}.json`,
    cardTmp: `${dir}/cards/.${id}.tmp`,
    reply: `${dir}/replies/${id}.json`,
    setting: `${dir}/setting.json`,
  }
}

async function rm($: $, ...files: string[]): Promise<void> {
  await $.process.run(['/bin/rm', '-f', ...files]).catch(() => undefined)
}

async function isOn($: $): Promise<boolean> {
  const p = await paths($)
  return parseSetting(await $.fs.read(p.setting).catch(() => undefined))
}

/** A person's session only: never a subagent's claude, a scheduled run, Cowork or -p. */
async function mayShowHere($: $): Promise<boolean> {
  if (await $.env.get('CLAUDE_CODE_CHILD_SESSION')) return false
  if (await $.env.get('CLAUDE_CODE_HOST_SCHEDULED_RUN')) return false
  if ((await $.env.get('CLAUDE_CODE_ENTRYPOINT')) === 'local-agent') return false
  if (st.isInteractive) return true
  return ((await $.session.surfaces().catch(() => [])) ?? []).length > 0
}

async function buildCard($: $, answer: string): Promise<Card> {
  const id = await $.session.id()
  const project = baseName(await $.session.root().catch(() => ''))
  const known = st.titles.get(id)
  const reply = await $.model
    .complete({
      model: 'haiku',
      system: SYSTEM,
      prompt: `${known ? `Current title: ${known}\n` : ''}Project folder: ${project}\nThe reply:\n<reply>\n${answer.slice(0, 6000)}\n</reply>`,
      maxTokens: 300,
      effort: 'low',
      timeoutMs: SUMMARY_TIMEOUT_MS,
    })
    .catch(() => undefined)
  const parsed = reply?.isAnswered ? parseCard(reply.text) : undefined
  const host = (await $.env.get('CLAUDE_CODE_HOST_SESSION_ID'))?.trim()
  const title = parsed?.title || known || project
  st.titles.set(id, title)
  return {
    sessionId: id,
    title,
    project,
    summary: parsed?.summary || firstSentences(answer) || 'Finished. Your turn.',
    options: parsed?.options ?? [],
    createdAt: await $.clock.now(),
    ...(host && /^local_[A-Za-z0-9-]{1,64}$/.test(host) ? { hostSessionId: host } : {}),
  }
}

async function ensureApp($: $): Promise<void> {
  const running = await $.process.run(['/usr/bin/pgrep', '-x', 'Turnbox']).catch(() => undefined)
  if (running?.exitCode === 0) return
  // The LaunchAgent first: launchd never starts a second copy.
  const uid = (await $.process.run(['/usr/bin/id', '-u']).catch(() => undefined))?.stdout.trim()
  const kick = uid
    ? await $.process.run(['/bin/launchctl', 'kickstart', `gui/${uid}/${AGENT_LABEL}`]).catch(() => undefined)
    : undefined
  if (kick?.exitCode === 0) return
  for (const app of [`/${APP_PATH}`, `${(await $.env.get('HOME')) ?? ''}/${APP_PATH}`]) {
    if (await $.fs.exists(app).catch(() => false)) {
      await $.process.run(['/usr/bin/open', '-g', '-a', app]).catch(() => undefined)
      return
    }
  }
  // No app yet (a fresh install): say once per session how to get it.
  if (!st.hasHintedSetup) {
    st.hasHintedSetup = true
    $.ui.toast('Turnbox: run /turnbox setup once to install the corner card app.', { timeoutMs: 12000 })
  }
}

async function writeCard($: $, card: Card): Promise<void> {
  const p = await paths($)
  await $.process.run(['/bin/mkdir', '-p', '-m', '700', p.dir, `${p.dir}/cards`, `${p.dir}/replies`])
  await $.fs.write(p.cardTmp, JSON.stringify(card))
  await $.process.run(['/bin/mv', '-f', p.cardTmp, p.card])
  await ensureApp($)
}

async function showCard($: $, answer: string): Promise<void> {
  const card = await buildCard($, answer)
  await writeCard($, card)
}

async function clearCard($: $): Promise<void> {
  const p = await paths($)
  await rm($, p.card, p.cardTmp)
}

/** A reply typed on this session's card: picked up, removed, and sent as the next prompt. */
async function pickUpReply($: $): Promise<void> {
  if (st.isPolling) return
  st.isPolling = true
  try {
    const p = await paths($)
    if (!(await $.fs.exists(p.reply).catch(() => false))) return
    const text = await $.fs.read(p.reply).catch(() => undefined)
    await rm($, p.reply, p.card)
    const reply = text === undefined ? undefined : parseReply(text, p.id)
    if (reply !== undefined) await $.prompt.submit({ text: reply })
  } finally {
    st.isPolling = false
  }
}

export const register: Register = (on) => {
  on('session.start', async ($, e, next) => {
    st.isInteractive = e.isInteractive
    await $.command.register({
      name: 'turnbox',
      description: 'Corner card when a reply finishes: /turnbox setup, on, off, uninstall; alone says which',
      argumentHint: '[setup|on|off|uninstall]',
      immediate: true,
    })
    if (st.poll === undefined && (await mayShowHere($))) {
      st.poll = $.clock.every(POLL_MS, () => {
        void pickUpReply($).catch(() => undefined)
      })
    }
    return next(e)
  })

  on('command.run', { command: 'turnbox' }, async ($, e) => {
    const arg = e.args.trim().toLowerCase()
    const p = await paths($)
    if (arg === 'setup' || arg === 'uninstall') {
      const script = `${$.plugin.root}/app/install.sh`
      const ran = await $.process
        .run(['/bin/bash', script, ...(arg === 'uninstall' ? ['--uninstall'] : [])], { timeoutMs: 300_000 })
        .catch(err => ({ exitCode: 1, stdout: '', stderr: err instanceof Error ? err.message : String(err) }))
      const said = (ran.exitCode === 0 ? ran.stdout : ran.stderr || ran.stdout).trim().split('\n').pop() ?? ''
      return { text: ran.exitCode === 0 ? said : `Turnbox ${arg} failed: ${said.slice(0, 300)}` }
    }
    if (arg === 'on' || arg === 'off') {
      await $.process.run(['/bin/mkdir', '-p', '-m', '700', p.dir])
      await $.fs.write(p.setting, JSON.stringify({ isOn: arg === 'on' }))
      if (arg === 'off') await clearCard($)
      return { text: `Turnbox cards are ${arg} in every session.` }
    }
    const here = (await mayShowHere($)) ? '' : ' This session shows none: no person is attached to it.'
    return { text: `Turnbox cards are ${(await isOn($)) ? 'on' : 'off'} in every session.${here}` }
  }).catch(() => ({ text: 'turnbox: /turnbox failed.' }))

  // The person has moved on in this session: its card goes.
  on('prompt.submit', async ($, e, next) => {
    await clearCard($).catch(() => undefined)
    return next(e)
  }).catch(($, e, next) => next(e))

  on('turn.complete', async ($, e, next) => {
    const result = await next(e)
    const isMainAnswer = e.agentId === undefined && e.reason === 'answer' && e.answer.trim() !== ''
    if (!isMainAnswer) return result
    if (!(await mayShowHere($)) || !(await isOn($))) return result
    void showCard($, e.answer).catch(err => {
      $.ui.toast(`turnbox: ${err instanceof Error ? err.message.slice(0, 100) : 'card failed'}`)
    })
    return result
  })

  on('session.end', async ($, e, next) => {
    st.poll?.cancel()
    st.poll = undefined
    await clearCard($).catch(() => undefined)
    return next(e)
  })
}
