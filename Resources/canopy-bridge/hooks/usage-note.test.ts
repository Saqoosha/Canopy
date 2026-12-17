import { expect, test } from 'claude-code/testing'
import { USAGE_CHECK_EVERY_MS } from './register.ts'

// Stands for the engine: a store, a clock the test moves, and a daemon whose usage the test sets.
function engine(on) {
  const clock = { now: 1_800_000_000_000 }
  const daemon = { accounts: [] as unknown[], exitCode: 0, runs: 0 }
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
    return { value: { exitCode: daemon.exitCode, stdout: JSON.stringify({ result: { accounts: daemon.accounts } }), stderr: '' } }
  })
  on('tool.call', () => ({ result: {} }))
  return { clock, daemon }
}

const local = (sessionPct: number, weeklyPct: number, nowMs: number) => ({
  local: true, sessionPct, weeklyPct,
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
  daemon.accounts = [{ ...local(99, 99, clock.now), local: false }, local(10, 10, clock.now)]
  expect(note(await $.tool.call({ tool: 'Read', file_path: '/a' }))).toBe(undefined)
})
