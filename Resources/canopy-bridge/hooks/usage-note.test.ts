import { expect, test } from 'claude-code/testing'
import { USAGE_CHECK_EVERY_MS } from './register.ts'

// Stands for the engine: a store, a clock the test moves, and a daemon whose usage the test sets.
function engine(on) {
  const clock = { now: 1_800_000_000_000 }
  const daemon = { accounts: [] as unknown[], exitCode: 0, runs: 0, stdout: undefined as string | undefined, argv: [] as string[] }
  const store = new Map()
  on('ui.log', () => ({ value: undefined }))
  on('session.id', () => ({ value: 'sid' }))
  on('session.cwd', () => ({ value: '/Users/me/work' }))
  on('store.get', (_, e) => ({ value: store.get(e.key) }))
  on('store.set', (_, e) => { store.set(e.key, e.value); return { value: undefined } })
  on('store.delete', (_, e) => { store.delete(e.key); return { value: undefined } })
  on('clock.now', () => ({ value: clock.now }))
  on('process.run', (_, e) => {
    const argv = e.argv ?? e.command ?? []
    if (argv[0] !== 'canopyctl' || argv[1] !== 'usage') {
      return { value: { exitCode: 0, stdout: '', stderr: '' } }
    }
    daemon.runs += 1
    daemon.argv = argv
    const stdout = daemon.stdout ?? JSON.stringify({ result: { accounts: daemon.accounts } })
    return { value: { exitCode: daemon.exitCode, stdout, stderr: '' } }
  })
  on('tool.call', (_, e) => (e.file_path === 'refused' ? { deny: 'no' } : { result: {} }))
  return { clock, daemon }
}

const local = (sessionPct: number, weeklyPct: number, nowMs: number) => ({
  local: true, session: true, sessionPct, weeklyPct, updatedAt: Math.floor(nowMs / 1000),
  sessionResetsAt: Math.floor(nowMs / 1000) + 3 * 3600 + 20 * 60,
  weeklyResetsAt: Math.floor(nowMs / 1000) + 4 * 86400,
})
const note = r => (r.context ?? []).find(c => c.startsWith('[usage]'))

test('below every band says nothing', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(44, 70, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test('crossing a band says it once, with both windows and time to reset', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(44, 84, clock.now)]
  const first = note(await $.tool.call({ tool: 'Read', file_path: '/a' }))
  expect(first).toContain('reached 80%')
  expect(first).toContain('5h 44% (resets in 3h20m)')
  expect(first).toContain('weekly 84% (resets in 4d0h)')
  clock.now += USAGE_CHECK_EVERY_MS
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test('each higher band gets its own note', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(81, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 80%')
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [local(96, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 95%')
})

test('a reset re-arms the band without a note', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(91, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 90%')
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [local(3, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [local(90, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 90%')
})

test('the daemon is asked at most once in the interval', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(10, 10, clock.now)]
  await $.tool.call({ tool: 'Read', file_path: '/a' })
  clock.now += USAGE_CHECK_EVERY_MS - 1
  await $.tool.call({ tool: 'Read', file_path: '/a' })
  expect(daemon.runs).toBe(1)
  clock.now += 1
  await $.tool.call({ tool: 'Read', file_path: '/a' })
  expect(daemon.runs).toBe(2)
})

test('an older daemon without get_usage says nothing', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(99, 99, clock.now)]
  daemon.exitCode = 1
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test('another account at the limit does not speak for this one', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [{ ...local(99, 99, clock.now), local: false, session: false, account: 'b@x' }, local(10, 10, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test("the session's own account speaks, not this Mac's", async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [{ ...local(99, 99, clock.now), session: false }, { ...local(97, 30, clock.now), local: false, account: 'b@x' }]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('5h 97%')
  expect(daemon.argv).toEqual(['canopyctl', 'usage', '--session-id', 'sid'])
})

test('an account with no numbers yet says nothing and keeps the band', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(91, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 90%')
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [{ local: true }]
  await $.tool.call({ tool: 'Read', file_path: '/a' })
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [local(91, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test('an account with no 5h window is judged by its weekly one', async ($, on) => {
  const { clock, daemon } = engine(on)
  const { sessionPct, sessionResetsAt, ...weeklyOnly } = local(0, 91, clock.now)
  daemon.accounts = [weeklyOnly]
  const text = note(await $.tool.call({ tool: 'Read', file_path: '/a' }))
  expect(text).toContain('reached 90%')
  expect(text).not.toContain('5h')
})

test('a model-scoped window counts', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [{ ...local(10, 10, clock.now), modelScoped: [{ name: 'Weekly Fable', pct: 96 }] }]
  const text = note(await $.tool.call({ tool: 'Read', file_path: '/a' }))
  expect(text).toContain('reached 95%')
  expect(text).toContain('Weekly Fable 96%')
})

test('a refused call asks nothing and carries no note', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(99, 99, clock.now)]
  const r = await $.tool.call({ tool: 'Read', file_path: 'refused' })
  expect(r.deny).toBe('no')
  expect(daemon.runs).toBe(0)
})

test('an unreadable answer leaves the tool result alone', async ($, on) => {
  const { daemon } = engine(on)
  daemon.stdout = 'not json'
  const r = await $.tool.call({ tool: 'Read', file_path: '/a' })
  expect(r.deny).toBe(undefined)
  expect(note(r)).toBe(undefined)
})

test('a session the daemon did not find gets nothing, not this Mac\'s numbers', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [{ ...local(99, 99, clock.now), session: false }]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})

test("a subagent's tool call neither gets the note nor uses it up", async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(91, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a', agentId: 'sub1' }))).toBe(undefined)
  expect(daemon.runs).toBe(0)
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 90%')
})

test('a switch to another account is judged afresh', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [local(91, 50, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('reached 90%')
  clock.now += USAGE_CHECK_EVERY_MS
  daemon.accounts = [{ ...local(92, 50, clock.now), local: false, account: 'b@x' }]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('5h 92%')
})

test('the Sonnet weekly window counts', async ($, on) => {
  const { clock, daemon } = engine(on)
  daemon.accounts = [{ ...local(10, 10, clock.now), weeklySonnetPct: 93 }]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toContain('weekly Sonnet 93%')
})
