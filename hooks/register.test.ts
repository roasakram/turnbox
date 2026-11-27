import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'
import { clean, parseCard, parseReply } from './register'

const HOME = '/Users/test'
const DIR = `${HOME}/.claude/turnbox`

/** The engine beneath the mod: a file system in memory, a session, a model and a prompt box. */
function world(on: On, opts: { modelText?: string } = {}) {
  const files = new Map<string, string>()
  const submitted: string[] = []
  mock.env(on, { HOME, CLAUDE_CODE_HOST_SESSION_ID: 'local_abc-123' })
  const clock = mock.clock(on, { now: 1000 })
  on('session.id', () => ({ value: 'sess-1' }))
  on('session.root', () => ({ value: '/Users/test/my-project' }))
  on('session.surfaces', () => ({ value: ['desktop'] }))
  on('command.register', () => ({ value: { command: 'turnbox' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('fs.read', (_, e) => {
    const text = files.get(e.path)
    if (text === undefined) throw new Error('ENOENT')
    return { value: text }
  })
  on('fs.write', (_, e) => {
    files.set(e.path, e.text)
    return { value: undefined }
  })
  on('fs.exists', (_, e) => ({ value: files.has(e.path) }))
  on('process.run', (_, e) => {
    const [cmd, ...args] = e.argv
    if (cmd === '/bin/rm') for (const f of args.filter(a => !a.startsWith('-'))) files.delete(f)
    if (cmd === '/bin/mv') {
      const [from, to] = args.filter(a => !a.startsWith('-'))
      if (from !== undefined && to !== undefined && files.has(from)) {
        files.set(to, files.get(from) ?? '')
        files.delete(from)
      }
    }
    // pgrep says the app is already running, so nothing is opened.
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('model.complete', () => ({
    value: {
      isAnswered: true,
      text:
        opts.modelText ??
        '{"title":"Turnbox Build","summary":"The mod is written and tested. Do you want the app built now?","options":["Yes, build it","Not yet"]}',
      usage: { input_tokens: 1, output_tokens: 1, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 },
    },
  }))
  on('prompt.submit', (_, e) => {
    submitted.push(e.text)
    return { text: e.text }
  })
  on('turn.complete', (_, e) => ({ text: e.reason === 'answer' ? e.answer : '' }))
  return { files, submitted, clock }
}

const settle = async (clock: { advance: (ms: number) => Promise<void> }) => {
  for (let i = 0; i < 5; i++) await clock.advance(1)
}

test('a finished main reply writes this session’s card', async ($, on) => {
  const w = world(on)
  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  await $.turn.complete({ turnId: 't1', reason: 'answer', answer: 'Done. Should I build the app?', durationMs: 5, isAborted: false })
  await settle(w.clock)

  const card = JSON.parse(w.files.get(`${DIR}/cards/sess-1.json`) ?? '{}')
  expect(card.sessionId).toBe('sess-1')
  expect(card.title).toBe('Turnbox Build')
  expect(card.project).toBe('my-project')
  expect(card.options).toEqual(['Yes, build it', 'Not yet'])
  expect(card.hostSessionId).toBe('local_abc-123')
  expect(w.files.has(`${DIR}/cards/.sess-1.tmp`)).toBe(false)
})

test('a subagent’s turn writes no card', async ($, on) => {
  const w = world(on)
  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  await $.turn.complete({ turnId: 't2', reason: 'answer', answer: 'report', durationMs: 5, isAborted: false, agentId: 'a1' })
  await settle(w.clock)
  expect(w.files.has(`${DIR}/cards/sess-1.json`)).toBe(false)
})

test('a reply typed on the card becomes the next prompt, once', async ($, on) => {
  const w = world(on)
  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  w.files.set(`${DIR}/cards/sess-1.json`, '{}')
  w.files.set(`${DIR}/replies/sess-1.json`, JSON.stringify({ sessionId: 'sess-1', text: 'Yes, build it' }))
  await w.clock.advance(600)
  await settle(w.clock)
  await w.clock.advance(600)

  expect(w.submitted).toEqual(['Yes, build it'])
  expect(w.files.has(`${DIR}/replies/sess-1.json`)).toBe(false)
  expect(w.files.has(`${DIR}/cards/sess-1.json`)).toBe(false)
})

test('another session’s reply file is left alone', async ($, on) => {
  const w = world(on)
  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  w.files.set(`${DIR}/replies/sess-2.json`, JSON.stringify({ sessionId: 'sess-2', text: 'hi' }))
  await w.clock.advance(1200)
  expect(w.submitted).toEqual([])
  expect(w.files.has(`${DIR}/replies/sess-2.json`)).toBe(true)
})

test('turned off, no card is written', async ($, on) => {
  const w = world(on)
  w.files.set(`${DIR}/setting.json`, '{"isOn":false}')
  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  await $.turn.complete({ turnId: 't3', reason: 'answer', answer: 'Done.', durationMs: 5, isAborted: false })
  await settle(w.clock)
  expect(w.files.has(`${DIR}/cards/sess-1.json`)).toBe(false)
})

test('helpers read the model and reply files leniently', () => {
  expect(parseCard('sure: {"title":"X","summary":"Done **now**.","options":[1,"ok"]}')).toEqual({
    title: 'X',
    summary: 'Done now.',
    options: ['ok'],
  })
  expect(parseCard('no json')).toBe(undefined)
  expect(parseReply('{"sessionId":"b","text":"x"}', 'a')).toBe(undefined)
  expect(parseReply('{"text":"  yes  "}', 'a')).toBe('yes')
  expect(clean('see `src/a.ts` at https://x.y now', 100)).toBe('see src/a.ts at now')
})
