import { afterEach, assert, mockHost, mount, test, type TestPanel } from 'orca/testing'
import * as panel from './panel'
import type { StagePanelSnapshot } from './protocol'

let view: TestPanel | undefined
afterEach(() => view?.unmount())

function createSnapshot(partial?: Partial<StagePanelSnapshot>): StagePanelSnapshot {
  return {
    stageOnline: true,
    visible: true,
    visibilityReason: 'ok',
    enabled: true,
    dutyBot: null,
    spriteScale: 1.0,
    bubbleDurationSec: 7.0,
    language: 'en',
    trackAllWorkspaces: false,
    discoveredPetsCount: 2,
    usingProceduralFallback: false,
    ttsConfigured: false,
    ttsOnline: false,
    focusedBot: 'atlas',
    activeCount: 1,
    activeBots: [
      {
        bot: 'atlas',
        displayName: 'Atlas',
        accentColor: '#6C9BD2',
        petPackId: 'fox-pixel',
        phase: 'working',
        animation: 'running',
        bubbleText: null,
        bubbleKind: null,
        bubbleFromTTS: false
      }
    ],
    discoveredBots: [
      {
        id: 'atlas',
        displayName: 'Atlas',
        accentColor: '#6C9BD2',
        explicitPetId: null,
        assignedPetId: 'fox-pixel',
        assignedPetName: 'Pixel Fox',
        isProcedural: false
      },
      {
        id: 'nova',
        displayName: 'Nova',
        accentColor: '#D99B52',
        explicitPetId: 'owl-coder',
        assignedPetId: 'owl-coder',
        assignedPetName: 'Owl Coder',
        isProcedural: false
      }
    ],
    discoveredPets: [
      { id: 'fox-pixel', displayName: 'Pixel Fox', directoryName: 'fox-pixel.codex-pet' },
      { id: 'owl-coder', displayName: 'Owl Coder', directoryName: 'owl-coder.codex-pet' }
    ],
    ...partial
  }
}

test('renders generalized pet stage panel and triggers demo, clear, and refresh actions', async () => {
  let state = createSnapshot()
  const triggered: string[] = []

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.demo': () => {
        triggered.push('stage.demo')
        state = createSnapshot({ activeCount: 3 })
        return {
          ok: true,
          message: 'Triggered multi-bot stage demo',
          snapshot: state
        }
      },
      'stage.clear': () => {
        triggered.push('stage.clear')
        state = createSnapshot({ activeCount: 0, activeBots: [], visible: false })
        return {
          ok: true,
          message: 'Cleared pixel pet stage',
          snapshot: state
        }
      }
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: 'Stage Online' }))
  assert.ok(view.find({ text: '2 .codex-pet' }))
  assert.ok(view.find({ label: 'Atlas' }))
  assert.ok(view.find({ text: 'Bot Pet Assignments (2)' }))

  await view.press({ text: 'Demo Multi-Bot' })
  assert.deepEqual(triggered, ['stage.demo'])
  assert.ok(view.find({ text: /Triggered multi-bot stage demo/ }))

  await view.press({ text: 'Clear Stage' })
  assert.deepEqual(triggered, ['stage.demo', 'stage.clear'])
  assert.ok(view.find({ text: /Cleared pixel pet stage/ }))
  assert.ok(view.find({ text: 'Active Bots (0)' }))

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})
