import { afterEach, assert, mockHost, mount, test, type TestPanel } from 'orca/testing'
import * as panel from './panel'
import type { StageConfigPatch, StagePanelSnapshot } from './protocol'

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
    appearanceScope: 'all',
    hostMode: 'hosts',
    activeHost: 'orca',
    activeHostName: 'Orca',
    dockEdge: 'auto',
    resolvedDockMode: 'bottom-right',
    engagedWindowSec: 600,
    maxConcurrentPets: 3,
    edgePeekEnabled: true,
    hideInFullscreen: true,
    optionPassthroughEnabled: true,
    askingSoundEnabled: true,
    doneSoundEnabled: false,
    interactionEffectsEnabled: true,
    fullscreenHidden: false,
    optionPassthrough: false,
    activeInteractions: [],
    discoveredPetsCount: 2,
    usingProceduralFallback: false,
    ttsConfigured: false,
    ttsOnline: false,
    ttsSpeakConfigured: false,
    ttsSpeakEnabled: true,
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

test('renders minimalist settings panel without debug clutter and wires demo, reload, reset, unpin, show, and advanced', async () => {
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
          activeBots: state.activeBots.map((b) => (b.bot === botId ? { ...b, anchored: false } : b)),
          discoveredBots: state.discoveredBots.map((b) => (b.id === botId ? { ...b, anchored: false } : b))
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
      }
    }
  })

  view = await mount(panel, { host })

  // Minimalist top bar & settings
  assert.ok(view.find({ text: '● Running' }))
  assert.ok(view.find({ label: 'Enabled' }))
  assert.ok(view.find({ text: 'Demo' }))
  assert.ok(view.find({ label: 'Refresh' }))
  assert.ok(view.find({ label: 'Host Mode' }))
  assert.ok(view.find({ label: 'Dock' }))
  assert.ok(view.find({ label: 'Trigger' }))
  assert.ok(view.find({ label: 'Click Voice' }))
  assert.ok(view.find({ label: 'Keep All' }))
  assert.ok(view.find({ text: 'Skins' }))
  assert.ok(view.find({ label: 'Atlas' }))
  assert.ok(view.find({ text: 'Unpin' }))
  assert.ok(view.find({ text: 'Show' }))

  // Clutter & removed features must NOT appear
  assert.equal(view.find({ label: 'Privacy demo mode' }), null)
  assert.equal(view.find({ text: /Active Pets/ }), null)
  assert.equal(view.find({ text: 'Clear Bubbles' }), null)
  assert.equal(view.find({ text: /Click to interact/ }), null)
  assert.equal(view.find({ text: /2 \.codex-pet/ }), null)
  assert.equal(view.find({ label: 'Code Workspaces' }), null)
  assert.equal(view.find({ label: 'Sound' }), null)
  assert.equal(view.find({ label: 'Edge Peek' }), null)
  assert.equal(view.find({ label: 'Collab' }), null)
  assert.equal(view.find({ label: 'Fullscreen Hide' }), null)
  assert.equal(view.find({ label: 'Option Click-Through' }), null)

  // Advanced disclosure reveals Code Workspaces and v0.4.0 short switches cleanly
  await view.press({ text: 'Advanced' })
  assert.ok(view.find({ label: 'Sound' }))
  assert.ok(view.find({ label: 'Edge Peek' }))
  assert.ok(view.find({ label: 'Collab' }))
  assert.ok(view.find({ label: 'Fullscreen Hide' }))
  assert.ok(view.find({ label: 'Option Click-Through' }))
  assert.ok(view.find({ label: 'Code Workspaces' }))

  // Actions wire directly to RPC handlers and stay quiet on success
  await view.press({ text: 'Reset Positions' })
  await view.press({ text: 'Unpin' })
  await view.press({ text: 'Show' })
  await view.press({ text: 'Demo' })
  await view.press({ label: 'Refresh' })

  assert.deepEqual(triggered, [
    'stage.resetPositions',
    'stage.unpinBot:atlas',
    'stage.unhideBot:nova',
    'stage.demo',
    'stage.reload'
  ])

  // Quiet success: no lingering toast text after successful actions
  assert.equal(view.find({ text: /Reloaded 2 bot/ }), null)
  assert.equal(view.find({ text: 'Demo started' }), null)

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('shows concise offline hint, disables Trigger when Keep All is on, and disables Reset Positions when clean', async () => {
  const offlineSnap = createSnapshot({
    stageOnline: false,
    errorKind: 'unreachable',
    visible: false,
    activeCount: 0,
    activeBots: [],
    hiddenBots: [],
    discoveredBots: []
  })

  const host = mockHost({
    requests: {
      'stage.status': () => offlineSnap
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: '○ Offline' }))
  assert.ok(view.find({ text: /Start OrcaPetStage/ }))
  assert.equal(view.find({ text: 'Skins' }), null)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
  view.unmount()

  const cleanKeepAllSnap = createSnapshot({
    showDiscoveredBots: true,
    hiddenBots: [],
    activeBots: [],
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
        anchored: false
      }
    ]
  })
  const cleanHost = mockHost({
    requests: {
      'stage.status': () => cleanKeepAllSnap
    }
  })
  view = await mount(panel, { host: cleanHost })
  const triggerSelect = view.find({ label: 'Trigger' })
  assert.equal(triggerSelect?.props.disabled, true)
  const resetBtn = view.find({ text: 'Reset Positions' })
  assert.equal(resetBtn?.props.disabled, true)
  assert.equal(view.find({ text: 'Unpin' }), null)
  assert.equal(view.find({ text: 'Show' }), null)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('wires Advanced v0.4.0 switches to stage.setConfig with concise labels', async () => {
  let state = createSnapshot()
  const patches: StageConfigPatch[] = []

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.setConfig': (patch) => {
        patches.push(patch)
        state = createSnapshot({ ...state, ...patch })
        return { ok: true, message: 'Updated', snapshot: state }
      }
    }
  })

  view = await mount(panel, { host })
  await view.press({ text: 'Advanced' })

  await view.toggle({ label: 'Sound' })
  await view.toggle({ label: 'Edge Peek' })
  await view.toggle({ label: 'Collab' })
  await view.toggle({ label: 'Fullscreen Hide' })
  await view.toggle({ label: 'Option Click-Through' })

  assert.deepEqual(patches, [
    { askingSoundEnabled: false },
    { edgePeekEnabled: false },
    { interactionEffectsEnabled: false },
    { hideInFullscreen: false },
    { optionPassthroughEnabled: false }
  ])

  assert.equal(view.valueOf({ label: 'Sound' }), false)
  assert.equal(view.valueOf({ label: 'Edge Peek' }), false)
  assert.equal(view.valueOf({ label: 'Collab' }), false)
  assert.equal(view.valueOf({ label: 'Fullscreen Hide' }), false)
  assert.equal(view.valueOf({ label: 'Option Click-Through' }), false)

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})
