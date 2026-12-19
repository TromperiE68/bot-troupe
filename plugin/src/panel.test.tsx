import { afterEach, assert, mockHost, mount, test, type TestPanel } from 'orca/testing'
import * as panel from './panel'
import type { StagePanelSnapshot } from './protocol'

let view: TestPanel | undefined
afterEach(() => view?.unmount())

function createSnapshot(partial?: Partial<StagePanelSnapshot>): StagePanelSnapshot {
  return {
    stageOnline: true,
    errorKind: null,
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
    dockEdge: 'auto',
    resolvedDockMode: 'bottom-right',
    engagedWindowSec: 600,
    maxConcurrentPets: 3,
    discoveredPetsCount: 2,
    usingProceduralFallback: false,
    ttsConfigured: false,
    ttsOnline: false,
    ttsSpeakConfigured: false,
    ttsSpeakEnabled: true,
    privacyDemoMode: false,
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
        simulated: false,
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

test('renders interactive pet stage panel with dock, unpin, show hidden, reload, demo, and clear bubbles', async () => {
  let state = createSnapshot()
  const triggered: string[] = []

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.reload': () => {
        triggered.push('stage.reload')
        return { ok: true, message: 'Reloaded 2 bot(s), 2 skin(s)', snapshot: state }
      },
      'stage.unpinBot': ({ botId }) => {
        triggered.push(`stage.unpinBot:${botId}`)
        state = createSnapshot({
          activeBots: state.activeBots.map((b) => (b.bot === botId ? { ...b, anchored: false } : b))
        })
        return { ok: true, message: `Unpinned ${botId}`, snapshot: state }
      },
      'stage.unhideBot': ({ botId }) => {
        triggered.push(`stage.unhideBot:${botId}`)
        state = createSnapshot({
          hiddenBots: state.hiddenBots.filter((id) => id !== botId),
          discoveredBots: state.discoveredBots.map((b) => (b.id === botId ? { ...b, hidden: false } : b))
        })
        return { ok: true, message: `Shown ${botId}`, snapshot: state }
      },
      'stage.resetPositions': () => {
        triggered.push('stage.resetPositions')
        return { ok: true, message: 'Reset to safe dock position', snapshot: state }
      },
      'stage.demo': () => {
        triggered.push('stage.demo')
        state = createSnapshot({ activeCount: 3 })
        return { ok: true, message: 'Demo started', snapshot: state }
      },
      'stage.clear': () => {
        triggered.push('stage.clear')
        return { ok: true, message: 'Bubbles cleared', snapshot: state }
      }
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: 'Online' }))
  assert.ok(view.find({ text: '2 .codex-pet' }))
  assert.ok(view.find({ text: '1 hidden' }))
  assert.ok(view.find({ label: 'Dock position' }))
  assert.ok(view.find({ label: 'Appearance scope' }))
  assert.ok(view.find({ label: 'Click voice' }))
  assert.ok(view.find({ label: 'Privacy demo mode' }))
  assert.ok(view.find({ label: 'Atlas' }))
  assert.ok(view.find({ text: 'Unpin' }))
  assert.ok(view.find({ text: 'Show Nova' }))
  assert.ok(view.find({ text: 'Click to interact · Drag to pin · Right-click menu' }))

  await view.press({ text: 'Unpin' })
  assert.deepEqual(triggered, ['stage.unpinBot:atlas'])

  await view.press({ text: 'Show Nova' })
  assert.deepEqual(triggered, ['stage.unpinBot:atlas', 'stage.unhideBot:nova'])

  await view.press({ text: 'Reset Positions' })
  assert.deepEqual(triggered, ['stage.unpinBot:atlas', 'stage.unhideBot:nova', 'stage.resetPositions'])

  await view.press({ text: 'Demo' })
  await view.press({ text: 'Clear Bubbles' })
  await view.press({ text: 'Refresh' })
  assert.deepEqual(triggered, [
    'stage.unpinBot:atlas',
    'stage.unhideBot:nova',
    'stage.resetPositions',
    'stage.demo',
    'stage.clear',
    'stage.reload'
  ])

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('shows empty state Try Demo Now button and disabled guide when stage is turned off', async () => {
  const emptySnap = createSnapshot({ activeCount: 0, activeBots: [], hiddenBots: [] })
  let demoPressed = false

  const host = mockHost({
    requests: {
      'stage.status': () => emptySnap,
      'stage.demo': () => {
        demoPressed = true
        return { ok: true, message: 'Demo started', snapshot: createSnapshot() }
      }
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: 'Try Demo Now' }))
  await view.press({ text: 'Try Demo Now' })
  assert.equal(demoPressed, true)
  view.unmount()

  const offSnap = createSnapshot({ enabled: false })
  const offHost = mockHost({
    requests: {
      'stage.status': () => offSnap
    }
  })
  view = await mount(panel, { host: offHost })
  assert.ok(view.find({ text: /Pets are off/ }))
  assert.deepEqual(view.errors, [])
})
