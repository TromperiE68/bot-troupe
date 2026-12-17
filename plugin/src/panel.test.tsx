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
    showDiscoveredBots: false,
    appearanceScope: 'engaged',
    engagedWindowSec: 600,
    maxConcurrentPets: 3,
    discoveredPetsCount: 2,
    usingProceduralFallback: false,
    ttsConfigured: false,
    ttsOnline: false,
    ttsSpeakConfigured: false,
    focusedBot: 'atlas',
    activeCount: 1,
    hiddenBots: ['nova'],
    activeBots: [
      {
        bot: 'atlas',
        displayName: 'Atlas',
        accentColor: '#6C9BD2',
        petPackId: 'fox-pixel',
        phase: 'roaming',
        animation: 'idle',
        anchored: true,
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
        isProcedural: false,
        hidden: false,
        anchored: true
      },
      {
        id: 'nova',
        displayName: 'Nova',
        accentColor: '#D99B52',
        explicitPetId: 'owl-coder',
        assignedPetId: 'owl-coder',
        assignedPetName: 'Owl Coder',
        isProcedural: false,
        hidden: true,
        anchored: false
      }
    ],
    discoveredPets: [
      { id: 'fox-pixel', displayName: 'Pixel Fox', directoryName: 'fox-pixel.codex-pet' },
      { id: 'owl-coder', displayName: 'Owl Coder', directoryName: 'owl-coder.codex-pet' }
    ],
    ...partial
  }
}

test('renders interactive pet stage panel and triggers resetPositions, demo, and clear', async () => {
  let state = createSnapshot()
  const triggered: string[] = []

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.setAppearanceScope': ({ appearanceScope }) => {
        triggered.push(`stage.setAppearanceScope:${appearanceScope}`)
        state = createSnapshot({ appearanceScope })
        return {
          ok: true,
          message: `Scope: ${appearanceScope}`,
          snapshot: state
        }
      },
      'stage.resetPositions': () => {
        triggered.push('stage.resetPositions')
        state = createSnapshot({ hiddenBots: [], activeCount: 2 })
        return {
          ok: true,
          message: 'Positions reset and all pets shown',
          snapshot: state
        }
      },
      'stage.demo': () => {
        triggered.push('stage.demo')
        state = createSnapshot({ activeCount: 3 })
        return {
          ok: true,
          message: 'Demo started',
          snapshot: state
        }
      },
      'stage.clear': () => {
        triggered.push('stage.clear')
        state = createSnapshot({ activeCount: 0, activeBots: [], visible: false })
        return {
          ok: true,
          message: 'Cleared',
          snapshot: state
        }
      }
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: 'Online' }))
  assert.ok(view.find({ text: '2 .codex-pet' }))
  assert.ok(view.find({ text: '1 hidden' }))
  assert.ok(view.find({ text: 'Pinned' }))
  assert.ok(view.find({ label: 'Appearance scope' }))
  assert.ok(view.find({ label: 'Atlas' }))

  await view.press({ text: 'Reset Positions' })
  assert.deepEqual(triggered, ['stage.resetPositions'])
  assert.ok(view.find({ text: /Positions reset/ }))

  await view.press({ text: 'Demo' })
  assert.deepEqual(triggered, ['stage.resetPositions', 'stage.demo'])

  await view.press({ text: 'Clear' })
  assert.deepEqual(triggered, ['stage.resetPositions', 'stage.demo', 'stage.clear'])
  assert.ok(view.find({ text: 'Active Pets (0)' }))

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})
