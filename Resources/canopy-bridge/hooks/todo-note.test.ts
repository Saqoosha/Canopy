import { expect, test } from 'claude-code/testing'
import { TODO_NOTE } from './register.ts'

const base = { model: 'm', promptModel: 'm', surfaces: [], outputStyle: null, traits: [] }
const engine = on => on('prompt.compose', () => ({ sections: [{ id: 'intro', text: 'hi', scope: 'shared' }] }))

test('a session with TodoWrite is told about the card, after its own sections', async ($, on) => {
  engine(on)
  const { sections } = await $.prompt.compose({ ...base, tools: ['Bash', 'TodoWrite'] })
  expect(sections.map(s => s.id)).toEqual(['intro', 'canopy-bridge:todo'])
  expect(sections[1].text).toBe(TODO_NOTE)
})

test('a session without TodoWrite is told nothing', async ($, on) => {
  engine(on)
  const { sections } = await $.prompt.compose({ ...base, tools: ['Bash'] })
  expect(sections.map(s => s.id)).toEqual(['intro'])
})
