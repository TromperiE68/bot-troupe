import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, assert, mockHost, mountWorker, test } from 'orca/testing'
import * as main from './worker'
import {
  classifyPromptActivity,
  classifyToolActivity,
  isCompactPrompt,
  isNoiseTool,
  normalizeActivityKind,
  TurnToolCounter
} from './activity-classifier'
import {
  detectInteractionFromCommand,
  detectInteractionFromPrompt,
  detectInteractionFromTool,
  InteractionDeduper,
  sanitizeInteractionSummary
} from './handoff-detector'
import type { AppearanceScope } from './protocol'

interface RecordedCall {
  path: string
  method: string
  headers: Record<string, string>
  body: Record<string, unknown> | null
}

const originalFetch = globalThis.fetch

afterEach(() => {
  globalThis.fetch = originalFetch
  main.setClockForTesting(null)
  main.resetAuthTokenCacheForTesting()
  delete process.env.ORCA_PET_STAGE_TOKEN_PATH
})

function installStageFetchMock(initial?: {
  appearanceScope?: AppearanceScope
  engagedWindowSec?: number
  maxConcurrentPets?: number
  ttsPlaying?: boolean
  ttsBot?: string | null
  initialActiveBots?: Array<Record<string, unknown>>
  requiredToken?: string | null
  snakeCaseConfig?: boolean
  hangEventPosts?: boolean
}): RecordedCall[] {
  const calls: RecordedCall[] = []
  let enabled = true
  let dutyBot: string | null = null
  let trackAllWorkspaces = false
  let showDiscoveredBots = false
  let appearanceScope: AppearanceScope = initial?.appearanceScope ?? 'all'
  let dockEdge: 'auto' | 'bottom-left' | 'bottom-right' | 'above-composer' = 'auto'
  let ttsSpeakEnabled = true
  let engagedWindowSec = initial?.engagedWindowSec ?? 600
  let maxConcurrentPets = initial?.maxConcurrentPets ?? 3
  let edgePeekEnabled = true
  let hideInFullscreen = true
  let optionPassthroughEnabled = true
  let askingSoundEnabled = true
  let doneSoundEnabled = false
  let interactionEffectsEnabled = true
  const ttsPlaying = initial?.ttsPlaying ?? false
  const ttsBot = initial?.ttsBot ?? null
  const botPets: Record<string, string> = {}
  let hiddenBots: string[] = ['nova']
  let activeBots: Array<Record<string, unknown>> = initial?.initialActiveBots ? [...initial.initialActiveBots] : []

  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    const method = (init?.method ?? 'GET').toUpperCase()
    const rawHeaders = (init?.headers ?? {}) as Record<string, string>
    const headers: Record<string, string> = {}
    for (const [k, v] of Object.entries(rawHeaders)) {
      headers[k.toLowerCase()] = v
    }
    const body = typeof init?.body === 'string' ? (JSON.parse(init.body) as Record<string, unknown>) : null
    const path = new URL(url).pathname
    calls.push({ path, method, headers, body })

    if (initial?.hangEventPosts && (path === '/event' || path === '/interaction')) {
      return new Promise<Response>(() => {
        // Intentionally never resolves to assert hook handlers never block on network I/O.
      })
    }

    if (initial?.requiredToken && method === 'POST') {
      if (headers.authorization !== `Bearer ${initial.requiredToken}`) {
        return new Response(JSON.stringify({ ok: false, error: 'unauthorized' }), {
          status: 401,
          headers: { 'Content-Type': 'application/json' }
        })
      }
    }

    let payload: unknown = { ok: true }
    if (path === '/state') {
      payload = {
        ok: true,
        visible: enabled && activeBots.length > 0,
        visibility_reason: enabled ? (activeBots.length > 0 ? 'ok' : 'stage_idle') : 'disabled',
        discovered_pets_count: 2,
        using_procedural_fallback: false,
        active_count: activeBots.length,
        hidden_bots: hiddenBots,
        tts_configured: ttsPlaying,
        tts_online: ttsPlaying,
        tts_speak_configured: false,
        tts_playing: ttsPlaying,
        tts_current: ttsPlaying && ttsBot ? { bot: ttsBot, is_playing: true } : null,
        focused_bot: 'atlas',
        appearance_scope: appearanceScope,
        dock_edge: dockEdge,
        resolved_dock_mode: 'bottom-right',
        engaged_window_sec: engagedWindowSec,
        max_concurrent_pets: maxConcurrentPets,
        fullscreen_hidden: false,
        option_passthrough: true,
        active_interactions: [
          {
            id: 'ix-1',
            from_bot: 'atlas',
            to_bot: 'nova',
            kind: 'handoff',
            summary: 'Check build',
            started_at: 1730000000,
            expires_at: 1730000007
          }
        ],
        config: initial?.snakeCaseConfig
          ? {
              enabled,
              duty_bot: dutyBot,
              sprite_scale: 1.0,
              bubble_duration_sec: 7.0,
              language: 'en',
              track_all_workspaces: trackAllWorkspaces,
              show_discovered_bots: showDiscoveredBots,
              appearance_scope: appearanceScope,
              dock_edge: dockEdge,
              tts_speak_enabled: ttsSpeakEnabled,
              engaged_window_sec: engagedWindowSec,
              max_concurrent_pets: maxConcurrentPets,
              edge_peek_enabled: edgePeekEnabled,
              hide_in_fullscreen: hideInFullscreen,
              option_passthrough_enabled: optionPassthroughEnabled,
              asking_sound_enabled: askingSoundEnabled,
              done_sound_enabled: doneSoundEnabled,
              interaction_effects_enabled: interactionEffectsEnabled,
              botPets
            }
          : {
              enabled,
              dutyBot,
              spriteScale: 1.0,
              bubbleDurationSec: 7.0,
              language: 'en',
              trackAllWorkspaces,
              showDiscoveredBots,
              appearanceScope,
              dockEdge,
              ttsSpeakEnabled,
              engagedWindowSec,
              maxConcurrentPets,
              edgePeekEnabled,
              hideInFullscreen,
              optionPassthroughEnabled,
              askingSoundEnabled,
              doneSoundEnabled,
              interactionEffectsEnabled,
              botPets
            },
        discovered_bots: [
          {
            id: 'atlas',
            displayName: 'Atlas',
            accentColor: '#6C9BD2',
            explicitPetId: botPets.atlas ?? null,
            assignedPetId: botPets.atlas ?? 'fox-pixel',
            assignedPetName: 'Pixel Fox',
            isProcedural: false,
            hidden: hiddenBots.includes('atlas'),
            anchored: false
          },
          {
            id: 'nova',
            displayName: 'Nova',
            accentColor: '#D99B52',
            explicitPetId: botPets.nova ?? null,
            assignedPetId: botPets.nova ?? 'owl-coder',
            assignedPetName: 'Owl Coder',
            isProcedural: false,
            hidden: hiddenBots.includes('nova'),
            anchored: false
          }
        ],
        discovered_pets: [
          { id: 'fox-pixel', displayName: 'Pixel Fox', directoryName: 'fox-pixel.codex-pet' },
          { id: 'owl-coder', displayName: 'Owl Coder', directoryName: 'owl-coder.codex-pet' }
        ],
        active_bots: activeBots
      }
    } else if (path === '/config') {
      if (typeof body?.enabled === 'boolean') enabled = body.enabled
      if ('dutyBot' in (body ?? {})) dutyBot = (body?.dutyBot as string | null) ?? null
      if (typeof body?.trackAllWorkspaces === 'boolean') trackAllWorkspaces = body.trackAllWorkspaces
      if (typeof body?.showDiscoveredBots === 'boolean') showDiscoveredBots = body.showDiscoveredBots
      if (typeof body?.appearanceScope === 'string') {
        appearanceScope = main.normalizeAppearanceScope(body.appearanceScope)
      }
      if (typeof body?.dockEdge === 'string') {
        dockEdge = main.normalizeDockEdge(body.dockEdge)
      }
      if (typeof body?.ttsSpeakEnabled === 'boolean') ttsSpeakEnabled = body.ttsSpeakEnabled
      if (typeof body?.engagedWindowSec === 'number') engagedWindowSec = body.engagedWindowSec
      if (typeof body?.maxConcurrentPets === 'number') maxConcurrentPets = body.maxConcurrentPets
      if (typeof body?.edgePeekEnabled === 'boolean') edgePeekEnabled = body.edgePeekEnabled
      if (typeof body?.edge_peek_enabled === 'boolean') edgePeekEnabled = body.edge_peek_enabled
      if (typeof body?.hideInFullscreen === 'boolean') hideInFullscreen = body.hideInFullscreen
      if (typeof body?.hide_in_fullscreen === 'boolean') hideInFullscreen = body.hide_in_fullscreen
      if (typeof body?.optionPassthroughEnabled === 'boolean') {
        optionPassthroughEnabled = body.optionPassthroughEnabled
      }
      if (typeof body?.option_passthrough_enabled === 'boolean') {
        optionPassthroughEnabled = body.option_passthrough_enabled
      }
      if (typeof body?.askingSoundEnabled === 'boolean') askingSoundEnabled = body.askingSoundEnabled
      if (typeof body?.asking_sound_enabled === 'boolean') askingSoundEnabled = body.asking_sound_enabled
      if (typeof body?.doneSoundEnabled === 'boolean') doneSoundEnabled = body.doneSoundEnabled
      if (typeof body?.done_sound_enabled === 'boolean') doneSoundEnabled = body.done_sound_enabled
      if (typeof body?.interactionEffectsEnabled === 'boolean') {
        interactionEffectsEnabled = body.interactionEffectsEnabled
      }
      if (typeof body?.interaction_effects_enabled === 'boolean') {
        interactionEffectsEnabled = body.interaction_effects_enabled
      }
      if (body?.botPets && typeof body.botPets === 'object') {
        for (const [k, v] of Object.entries(body.botPets as Record<string, string | null>)) {
          if (v) botPets[k] = v
          else delete botPets[k]
        }
      }
      payload = { ok: true }
    } else if (path === '/reset-positions') {
      activeBots = [
        { bot: 'atlas', displayName: 'Atlas', phase: 'roaming', animation: 'idle', anchored: false }
      ]
      payload = { ok: true, active_count: 1, hidden_bots: hiddenBots }
    } else if (path === '/pet/action') {
      if (body?.action === 'show' && typeof body?.bot === 'string') {
        hiddenBots = hiddenBots.filter((b) => b !== body.bot)
      } else if (body?.action === 'show-all') {
        hiddenBots = []
      }
      payload = { ok: true, hidden_bots: hiddenBots }
    } else if (path === '/simulate') {
      if (body?.action === 'demo') {
        activeBots = [
          { bot: 'atlas', displayName: 'Atlas', phase: 'working', animation: 'running', anchored: false, simulated: true },
          {
            bot: 'nova',
            displayName: 'Nova',
            phase: 'reviewing',
            animation: 'review',
            anchored: false,
            simulated: true,
            bubble_from_tts: true,
            bubble_text: 'Build finished and tests are green.'
          }
        ]
      } else if (body?.action === 'clear-bubbles') {
        activeBots = activeBots.map((b) => ({ ...b, bubble_text: null, bubble_kind: null, bubble_from_tts: false }))
      } else if (body?.action === 'clear') {
        activeBots = []
      }
      payload = { ok: true }
    } else if (path === '/event' || path === '/reload' || path === '/interaction') {
      payload = { ok: true, interaction_id: 'ix-mock' }
    }

    return new Response(JSON.stringify(payload), {
      status: 200,
      headers: { 'Content-Type': 'application/json' }
    })
  }) as typeof fetch

  return calls
}

test('dynamically detects bots, syncs toggle & resetPositions, and handles botPets RPC', async () => {
  let fakeNow = 100_000
  main.setClockForTesting(() => fakeNow)

  const calls = installStageFetchMock()
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          {
            id: 'ws-atlas',
            kind: 'folder',
            name: 'Atlas Lead',
            path: '/home/dev/.orca/bots/atlas',
            branch: null,
            hostId: 'local'
          },
          {
            id: 'ws-nova',
            kind: 'folder',
            name: 'Nova',
            path: '/home/dev/.orca/bots/nova',
            branch: null,
            hostId: 'local'
          },
          {
            id: 'ws-repo',
            kind: 'worktree',
            name: 'my-web-app',
            path: '/home/dev/projects/my-web-app',
            branch: 'main',
            hostId: 'local'
          }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas Lead',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  // Advance past the 3s startup grace period for steady-state lifecycle assertions
  fakeNow += 4000

  // Non-bot workspace is ignored when trackAllWorkspaces is false
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-repo',
    workspaceListId: 'ws-repo',
    paneKey: 'pane-repo',
    sessionId: 'sess-repo',
    state: 'working',
    receivedAt: fakeNow
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'my-web-app').length, 0)

  // Parallel sessions aggregation on focused bot
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-a',
    sessionId: 'sess-a',
    state: 'working',
    receivedAt: fakeNow + 10
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-b',
    sessionId: 'sess-b',
    state: 'working',
    receivedAt: fakeNow + 20
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-a',
    sessionId: 'sess-a',
    state: 'done',
    receivedAt: fakeNow + 30
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)?.body?.state, 'working')

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-b',
    sessionId: 'sess-b',
    state: 'done',
    receivedAt: fakeNow + 40
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)?.body?.state, 'done')

  // Toggle hide & show (syncs with right-click Close)
  assert.equal(await worker.command('orca-pet-stage.toggle'), 'Pets hidden')
  assert.equal(await worker.command('orca-pet-stage.toggle'), 'Pets shown')

  // Reset positions resets custom anchors without silently unhiding hidden bots; unhideBot restores individually
  const resetRes = await worker.request('stage.resetPositions')
  assert.equal(resetRes.ok, true)
  assert.deepEqual(resetRes.snapshot.hiddenBots, ['nova'])

  const unhideRes = await worker.request('stage.unhideBot', { botId: 'nova' })
  assert.equal(unhideRes.ok, true)
  assert.deepEqual(unhideRes.snapshot.hiddenBots, [])

  // Demo, dockEdge, clickVoice, botPet assignment, trackAllWorkspaces, and clear bubbles
  const demoRes = await worker.request('stage.demo')
  assert.equal(demoRes.ok, true)
  assert.equal(demoRes.snapshot.activeCount, 2)

  const dockRes = await worker.request('stage.setDockEdge', { dockEdge: 'bottom-left' })
  assert.equal(dockRes.ok, true)
  assert.equal(dockRes.snapshot.dockEdge, 'bottom-left')

  const voiceRes = await worker.request('stage.setClickVoice', { ttsSpeakEnabled: false })
  assert.equal(voiceRes.ok, true)
  assert.equal(voiceRes.snapshot.ttsSpeakEnabled, false)

  const petRes = await worker.request('stage.setBotPet', { botId: 'atlas', petId: 'owl-coder' })
  assert.equal(petRes.ok, true)
  assert.equal(petRes.snapshot.discoveredBots.find((b) => b.id === 'atlas')?.explicitPetId, 'owl-coder')

  const scopeEngagedRes = await worker.request('stage.setAppearanceScope', { appearanceScope: 'engaged' })
  assert.equal(scopeEngagedRes.ok, true)
  assert.equal(scopeEngagedRes.snapshot.appearanceScope, 'engaged')

  const scopeAllRes = await worker.request('stage.setAppearanceScope', { appearanceScope: 'all' })
  assert.equal(scopeAllRes.ok, true)
  assert.equal(scopeAllRes.snapshot.appearanceScope, 'all')

  const trackRes = await worker.request('stage.setTrackAllWorkspaces', { trackAllWorkspaces: true })
  assert.equal(trackRes.ok, true)
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-repo',
    workspaceListId: 'ws-repo',
    paneKey: 'pane-repo-2',
    sessionId: 'sess-repo-2',
    state: 'working',
    receivedAt: fakeNow + 50
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'my-web-app').length, 1)

  const showAllRes = await worker.request('stage.setShowDiscoveredBots', { showDiscoveredBots: true })
  assert.equal(showAllRes.ok, true)
  assert.equal(showAllRes.snapshot.showDiscoveredBots, true)

  const clearRes = await worker.request('stage.clear')
  assert.equal(clearRes.ok, true)
  // Clear Bubbles clears speech bubbles only without removing pets from stage
  assert.equal(clearRes.snapshot.activeCount, 2)
  assert.equal(clearRes.snapshot.activeBots.every((b) => b.bubbleText === null), true)

  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('blocks replayed done without prior session, non-success outcomes, stale timestamps, and 3s startup grace', async () => {
  let fakeNow = 500_000
  main.setClockForTesting(() => fakeNow)

  const calls = installStageFetchMock({ appearanceScope: 'all' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          {
            id: 'ws-atlas',
            kind: 'folder',
            name: 'Atlas',
            path: '/home/dev/.orca/bots/atlas',
            branch: null,
            hostId: 'local'
          }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })

  // 1) Within 3s startup grace period: working -> done swallows `done` (clears quietly via idle instead)
  fakeNow += 1000
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-grace',
    sessionId: 'sess-grace',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-grace',
    sessionId: 'sess-grace',
    state: 'done',
    receivedAt: fakeNow + 50,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 45 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.state === 'done').length, 0)
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)?.body?.state, 'idle')

  // Move past 3s startup grace period
  fakeNow += 3000

  // 2) Replayed `done` with hadSession === false MUST be completely ignored
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-replay',
    sessionId: 'sess-unseen',
    state: 'done',
    receivedAt: fakeNow,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow - 5 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.state === 'done').length, 0)

  // 3) Ignored terminal outcomes (cancellation / interruption / superseded / unconfirmed) never emit `done`
  for (const outcome of ['cancellation', 'interruption', 'superseded', 'unconfirmed'] as const) {
    const sid = `sess-${outcome}`
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-atlas',
      workspaceListId: 'ws-atlas',
      paneKey: `pane-${outcome}`,
      sessionId: sid,
      state: 'working',
      receivedAt: fakeNow
    })
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-atlas',
      workspaceListId: 'ws-atlas',
      paneKey: `pane-${outcome}`,
      sessionId: sid,
      state: 'done',
      receivedAt: fakeNow + 100,
      mainAgent: { state: 'done', outcome, stateStartedAt: fakeNow + 90 }
    })
    assert.equal(calls.filter((c) => c.path === '/event' && c.body?.state === 'done').length, 0)
    assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)?.body?.state, 'idle')
  }

  // 4) Stale mainAgent.stateStartedAt (> 60s old) MUST NOT emit `done`
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-stale',
    sessionId: 'sess-stale',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-stale',
    sessionId: 'sess-stale',
    state: 'done',
    receivedAt: fakeNow + 200,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow - 120_000 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.state === 'done').length, 0)

  // 5) Real live working -> done after startup grace with fresh timestamp emits `done`
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-live',
    sessionId: 'sess-live',
    state: 'working',
    receivedAt: fakeNow + 300
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-live',
    sessionId: 'sess-live',
    state: 'done',
    receivedAt: fakeNow + 500,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 495 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.state === 'done').length, 1)

  await worker.deactivate()
})

test('filters group-* directories and local bot folders missing bot.json', () => {
  assert.equal(
    main.extractBotFromWorkspace({ id: 'ws-grp', name: 'Team Chat', path: '/Users/dev/.orca/bots/group-team' }, false),
    null
  )
  assert.equal(
    main.extractBotFromWorkspace({ id: 'ws-grp2', name: 'Group 2', path: '/Users/dev/.orca/bots/group-bot-2' }, true),
    null
  )

  const root = mkdtempSync(join(tmpdir(), 'orca-pet-stage-bots-'))
  try {
    const botsRoot = join(root, '.orca', 'bots')
    const validBotDir = join(botsRoot, 'alpha')
    const helperDir = join(botsRoot, 'stamps')
    mkdirSync(validBotDir, { recursive: true })
    mkdirSync(helperDir, { recursive: true })
    writeFileSync(join(validBotDir, 'bot.json'), JSON.stringify({ id: '1', name: 'Alpha' }))

    const valid = main.extractBotFromWorkspace({ id: 'ws-alpha', name: 'Alpha', path: validBotDir }, false)
    assert.deepEqual(valid, { botId: 'alpha', displayName: 'Alpha', isOrcaBot: true })

    const helper = main.extractBotFromWorkspace({ id: 'ws-stamps', name: 'stamps', path: helperDir }, false)
    assert.equal(helper, null)
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})

test('default all scope lets unvisited background bot appear immediately during cross-bot handoff while blocking standalone done replay', async () => {
  let fakeNow = 900_000
  main.setClockForTesting(() => fakeNow)

  assert.equal(main.normalizeAppearanceScope(undefined), 'all')
  assert.equal(main.normalizeAppearanceScope('engaged'), 'engaged')
  assert.equal(main.normalizeAppearanceScope('focused'), 'focused')

  // Default stage config uses appearanceScope: 'all'
  const calls = installStageFetchMock()
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' },
          { id: 'ws-nova', kind: 'folder', name: 'Nova', path: '/home/dev/.orca/bots/nova', branch: null, hostId: 'local' },
          { id: 'ws-echo', kind: 'folder', name: 'Echo', path: '/home/dev/.orca/bots/echo', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // User stays focused on Atlas; unvisited Nova starts working via cross-bot handoff -> MUST immediately emit working
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-nova',
    workspaceListId: 'ws-nova',
    paneKey: 'pane-nova-handoff',
    sessionId: 'sess-nova-handoff',
    state: 'working',
    receivedAt: fakeNow
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'nova' && c.body?.state === 'working').length,
    1
  )

  // Nova finishes work -> emits done cleanly
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-nova',
    workspaceListId: 'ws-nova',
    paneKey: 'pane-nova-handoff',
    sessionId: 'sess-nova-handoff',
    state: 'done',
    receivedAt: fakeNow + 150,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 145 }
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'nova' && c.body?.state === 'done').length,
    1
  )

  // Unvisited Echo receives standalone replayed `done` without prior `working` -> MUST still be blocked
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-replay',
    sessionId: 'sess-echo-replay',
    state: 'done',
    receivedAt: fakeNow + 200,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 195 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'echo').length, 0)

  await worker.deactivate()
})

test('enforces engaged (10m window), focused, and all appearanceScope rules', async () => {
  let fakeNow = 1_000_000
  main.setClockForTesting(() => fakeNow)

  const calls = installStageFetchMock({ appearanceScope: 'engaged', engagedWindowSec: 600 })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' },
          { id: 'ws-nova', kind: 'folder', name: 'Nova', path: '/home/dev/.orca/bots/nova', branch: null, hostId: 'local' },
          { id: 'ws-echo', kind: 'folder', name: 'Echo', path: '/home/dev/.orca/bots/echo', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // Engaged mode (default): atlas is focused -> allowed; unvisited echo -> blocked
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo',
    sessionId: 'sess-echo-bg',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo',
    sessionId: 'sess-echo-bg',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 95 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'echo').length, 0)

  // Switch focus from atlas -> nova: both nova (focused) and atlas (recently visited within 10m) are eligible in engaged mode
  await worker.emit('workspace.changed', {
    context: { workspaceId: 'ws-nova', branch: '', displayName: 'Nova', terminals: [] }
  })
  fakeNow += 120_000 // 2 minutes later (still within 10m engaged window)
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-atlas',
    sessionId: 'sess-atlas-recent',
    state: 'working',
    receivedAt: fakeNow
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'atlas' && c.body?.state === 'working').length,
    1
  )

  // Switch scope to `focused`: atlas (not currently focused) is dismissed via idle, and new events for atlas are blocked
  await worker.request('stage.setAppearanceScope', { appearanceScope: 'focused' })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'atlas').at(-1)?.body?.state,
    'idle'
  )

  const atlasWorkingBefore = calls.filter(
    (c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'atlas' && c.body?.state === 'working'
  ).length
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-atlas-2',
    sessionId: 'sess-atlas-2',
    state: 'working',
    receivedAt: fakeNow + 50
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'atlas' && c.body?.state === 'working').length,
    atlasWorkingBefore
  )

  // Switch back to `engaged` and advance past 10 minutes -> atlas expires out of engaged window
  await worker.request('stage.setAppearanceScope', { appearanceScope: 'engaged' })
  fakeNow += 650_000
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-atlas-expired',
    sessionId: 'sess-atlas-expired',
    state: 'working',
    receivedAt: fakeNow
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'atlas' && c.body?.state === 'working').length,
    atlasWorkingBefore
  )

  // Switch to `all` -> unvisited echo is now allowed
  await worker.request('stage.setAppearanceScope', { appearanceScope: 'all' })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-all',
    sessionId: 'sess-echo-all',
    state: 'working',
    receivedAt: fakeNow + 100
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'echo' && c.body?.state === 'working').length,
    1
  )

  await worker.deactivate()
})

test('reconcileAllBots preserves active session when agents.list transiently fails', async () => {
  let fakeNow = 2_000_000
  main.setClockForTesting(() => fakeNow)

  const calls = installStageFetchMock({ appearanceScope: 'all' })
  let shouldThrow = false
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => {
        if (shouldThrow) {
          throw new Error('transient host timeout')
        }
        return {
          agents: [
            {
              terminalId: null,
              title: null,
              agent: 'antigravity',
              state: 'working',
              stateStartedAt: fakeNow,
              sessionId: 'sess-keep'
            }
          ]
        }
      }
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // Trigger a reconcile via setAppearanceScope while agents.list throws
  shouldThrow = true
  await worker.request('stage.setAppearanceScope', { appearanceScope: 'all' })

  const lastSync = calls.filter((c) => c.path === '/event' && c.body?.type === 'sync').at(-1)
  const syncedBots = (lastSync?.body?.bots as Array<{ bot: string; state: string }>) ?? []
  assert.equal(syncedBots.some((b) => b.bot === 'atlas' && b.state === 'working'), true)

  await worker.deactivate()
})

test('blocks background TTS bypass, same-workspace terminal churn refresh, and unemitted session terminal events', async () => {
  let fakeNow = 3_000_000
  main.setClockForTesting(() => fakeNow)

  // Unvisited background bot `echo` is currently playing TTS — must NOT bypass `engaged` scope!
  const calls = installStageFetchMock({
    appearanceScope: 'engaged',
    engagedWindowSec: 600,
    ttsPlaying: true,
    ttsBot: 'echo'
  })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' },
          { id: 'ws-nova', kind: 'folder', name: 'Nova', path: '/home/dev/.orca/bots/nova', branch: null, hostId: 'local' },
          { id: 'ws-echo', kind: 'folder', name: 'Echo', path: '/home/dev/.orca/bots/echo', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // 1) Background `echo` speaking via TTS must still be blocked in `engaged` scope
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-tts',
    sessionId: 'sess-echo-tts',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-tts',
    sessionId: 'sess-echo-tts',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 95 }
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'echo').length, 0)

  // 2) No-op workspace.changed for same workspace (terminal open/close/rename) does not emit redundant events
  const wsCallsBefore = calls.filter((c) => c.path === '/event' && c.body?.type === 'workspace.changed').length
  await worker.emit('workspace.changed', {
    context: { workspaceId: 'ws-atlas', branch: '', displayName: 'Atlas', terminals: [{ id: 't-1', title: 'bg' }] }
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.type === 'workspace.changed').length,
    wsCallsBefore
  )

  // 3) Background session started while bot was ineligible must NOT emit `done` or `failed`
  //    even if `echo` later receives a terminal event after scope widens without ever being emitted as active.
  fakeNow += 200
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-bg',
    sessionId: 'sess-echo-unemitted',
    state: 'working',
    receivedAt: fakeNow
  })
  // Simulate config changing on stage directly (e.g. from another panel/HTTP call) without emitting `echo`
  await fetch('http://127.0.0.1:19882/config', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ appearanceScope: 'all' })
  })
  await worker.request('stage.status')
  fakeNow += 100
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-echo',
    workspaceListId: 'ws-echo',
    paneKey: 'pane-echo-bg',
    sessionId: 'sess-echo-unemitted',
    state: 'done',
    receivedAt: fakeNow,
    mainAgent: { state: 'done', outcome: 'failure', stateStartedAt: fakeNow - 5 }
  })
  assert.equal(
    calls.filter((c) => c.path === '/event' && c.body?.bot === 'echo' && (c.body?.state === 'done' || c.body?.state === 'failed')).length,
    0
  )

  await worker.deactivate()
})

test('activation syncs initial workspace, sends engaged_bots, and dismisses stale ineligible active bots on reload', async () => {
  let fakeNow = 4_000_000
  main.setClockForTesting(() => fakeNow)

  // Simulate plugin reload when Stage still had a stale unengaged bot `echo` active on screen
  const calls = installStageFetchMock({
    appearanceScope: 'engaged',
    engagedWindowSec: 600,
    initialActiveBots: [
      { bot: 'echo', displayName: 'Echo', phase: 'working', animation: 'running', anchored: false }
    ]
  })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' },
          { id: 'ws-echo', kind: 'folder', name: 'Echo', path: '/home/dev/.orca/bots/echo', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })

  // Activation must post initial workspace.changed for atlas, dismiss stale `echo`, and include engaged_bots in sync
  assert.equal(
    calls.some((c) => c.path === '/event' && c.body?.type === 'workspace.changed' && c.body?.bot === 'atlas'),
    true
  )
  assert.equal(
    calls.some((c) => c.path === '/event' && c.body?.type === 'agent.status' && c.body?.bot === 'echo' && c.body?.state === 'idle'),
    true
  )
  const syncCall = calls.filter((c) => c.path === '/event' && c.body?.type === 'sync').at(-1)
  assert.ok(syncCall)
  const engagedMap = (syncCall.body?.engaged_bots as Record<string, number>) ?? {}
  assert.equal('atlas' in engagedMap, true)
  assert.equal('echo' in engagedMap, false)

  await worker.deactivate()
})

test('sends auth.token Bearer header, retries once on token rotation, and preserves parallel waiting session on failure', async () => {
  let fakeNow = 5_000_000
  main.setClockForTesting(() => fakeNow)

  const tmpDir = mkdtempSync(join(tmpdir(), 'orca-pet-token-'))
  const tokenFile = join(tmpDir, 'auth.token')
  try {
    writeFileSync(tokenFile, 'old-token-0123456789abcdef0123456789abcdef\n')
    process.env.ORCA_PET_STAGE_TOKEN_PATH = tokenFile

    const rotatedToken = 'new-token-abcdef0123456789abcdef0123456789'
    let rotationTriggered = false
    const calls = installStageFetchMock({ appearanceScope: 'all', requiredToken: rotatedToken })

    // Wrap fetch so the first 401 triggers external token file rotation (simulating daemon restart)
    const innerFetch = globalThis.fetch
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const res = await innerFetch(input, init)
      if (res.status === 401 && !rotationTriggered) {
        rotationTriggered = true
        writeFileSync(tokenFile, `${rotatedToken}\n`)
      }
      return res
    }) as typeof fetch

    const host = mockHost({
      results: {
        'workspace.list': {
          workspaces: [
            { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' }
          ],
          truncated: false
        },
        'workspace.readContext': {
          workspaceId: 'ws-atlas',
          branch: '',
          displayName: 'Atlas',
          terminals: []
        },
        'agents.list': () => ({ agents: [] })
      }
    })

    const worker = await mountWorker(main, { host })
    fakeNow += 4000

    // Verify token rotation retry succeeded and authenticated POSTs carry the fresh Bearer token
    const postWithNewToken = calls.some(
      (c) => c.method === 'POST' && c.headers.authorization === `Bearer ${rotatedToken}`
    )
    assert.equal(postWithNewToken, true)

    // Parallel waiting + working session: when working fails, bot MUST remain `waiting` (not clobbered to `failed`)
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-atlas',
      workspaceListId: 'ws-atlas',
      paneKey: 'pane-wait',
      sessionId: 'sess-wait',
      state: 'waiting',
      receivedAt: fakeNow
    })
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-atlas',
      workspaceListId: 'ws-atlas',
      paneKey: 'pane-fail',
      sessionId: 'sess-fail',
      state: 'working',
      receivedAt: fakeNow + 10
    })
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-atlas',
      workspaceListId: 'ws-atlas',
      paneKey: 'pane-fail',
      sessionId: 'sess-fail',
      state: 'done',
      receivedAt: fakeNow + 30,
      mainAgent: { state: 'done', outcome: 'failure', stateStartedAt: fakeNow + 25 }
    })

    const lastAtlasEvent = calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)
    assert.equal(lastAtlasEvent?.body?.state, 'waiting')

    // Align normalizeBotId with Swift: 'undefined' returns null
    assert.equal(main.normalizeBotId('undefined'), null)

    await worker.deactivate()
  } finally {
    rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('tags all Orca events/sync with source: orca and syncs hostMode via POST /config', async () => {
  const calls = installStageFetchMock({ appearanceScope: 'all' })
  assert.equal(main.normalizeHostMode('hosts'), 'hosts')
  assert.equal(main.normalizeHostMode('multi-host'), 'hosts')
  assert.equal(main.normalizeHostMode('auto'), 'hosts')
  assert.equal(main.normalizeHostMode('orca-only'), 'orca')
  assert.equal(main.normalizeHostMode('desktop'), 'standalone')

  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-atlas', kind: 'folder', name: 'Atlas', path: '/home/dev/.orca/bots/atlas', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: []
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-1',
    sessionId: 'sess-1',
    state: 'working',
    receivedAt: Date.now()
  })

  const eventCalls = calls.filter((c) => c.path === '/event')
  assert.ok(eventCalls.length >= 2)
  for (const call of eventCalls) {
    assert.equal(call.body?.source, 'orca')
  }
  assert.ok(eventCalls.some((c) => c.body?.type === 'sync' && c.body?.source === 'orca'))

  const res = await worker.request('stage.setHostMode', { hostMode: 'standalone' })
  assert.equal(res.ok, true)
  const cfgCall = calls.filter((c) => c.path === '/config').at(-1)
  assert.equal(cfgCall?.body?.hostMode, 'standalone')

  await worker.deactivate()
})

async function flushAsyncWork(): Promise<void> {
  await Promise.resolve()
  await new Promise((resolve) => setTimeout(resolve, 15))
}

test('classifies tools across all activity kinds, ignores noise tools, and tracks turn tool counts', () => {
  assert.deepEqual(classifyToolActivity('ask_question'), { activity: 'asking', tool: 'ask_question', isAsyncAsk: false })
  assert.deepEqual(classifyToolActivity('AskUserQuestion'), { activity: 'asking', tool: 'AskUserQuestion', isAsyncAsk: false })
  assert.deepEqual(classifyToolActivity('request_user_input'), { activity: 'asking', tool: 'request_user_input', isAsyncAsk: false })
  assert.deepEqual(classifyToolActivity('request_user_input_async'), {
    activity: 'asking',
    tool: 'request_user_input_async',
    isAsyncAsk: true
  })
  assert.deepEqual(classifyToolActivity('exit_plan_mode'), { activity: 'asking', tool: 'exit_plan_mode', isAsyncAsk: false })
  assert.deepEqual(classifyToolActivity('clarify'), { activity: 'asking', tool: 'clarify', isAsyncAsk: false })

  assert.equal(classifyToolActivity('read_file')?.activity, 'reading')
  assert.equal(classifyToolActivity('view_file')?.activity, 'reading')
  assert.equal(classifyToolActivity('list_dir')?.activity, 'reading')
  assert.equal(classifyToolActivity('grep_search')?.activity, 'reading')
  assert.equal(classifyToolActivity('find_by_name')?.activity, 'reading')
  assert.equal(classifyToolActivity('code_search')?.activity, 'reading')
  assert.equal(classifyToolActivity('glob')?.activity, 'reading')
  assert.equal(classifyToolActivity('read_resource')?.activity, 'reading')
  assert.equal(classifyToolActivity('default_api:read_file')?.activity, 'reading')

  assert.equal(classifyToolActivity('edit_file')?.activity, 'coding')
  assert.equal(classifyToolActivity('write_file')?.activity, 'coding')
  assert.equal(classifyToolActivity('write_to_file')?.activity, 'coding')
  assert.equal(classifyToolActivity('replace_file_content')?.activity, 'coding')
  assert.equal(classifyToolActivity('multi_replace_file_content')?.activity, 'coding')
  assert.equal(classifyToolActivity('patch')?.activity, 'coding')
  assert.equal(classifyToolActivity('generate_image')?.activity, 'coding')

  assert.equal(classifyToolActivity('run_command')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('bash')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('shell_exec')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('send_command_input')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('read_terminal')?.activity, 'running_cmd')

  assert.equal(classifyToolActivity('search_web')?.activity, 'searching')
  assert.equal(classifyToolActivity('read_url_content')?.activity, 'searching')
  assert.equal(classifyToolActivity('open_browser_url')?.activity, 'searching')
  assert.equal(classifyToolActivity('fetch')?.activity, 'searching')
  assert.equal(classifyToolActivity('browser_navigate')?.activity, 'searching')

  assert.equal(classifyToolActivity('context_compact')?.activity, 'compacting')
  assert.equal(classifyToolActivity('compress_history')?.activity, 'compacting')
  assert.equal(isCompactPrompt('/compact'), true)
  assert.equal(isCompactPrompt('  /compact keep decisions'), true)
  assert.equal(isCompactPrompt('Please explain /compact mode'), false)
  assert.equal(classifyPromptActivity('/compact'), 'compacting')

  assert.equal(classifyToolActivity('invoke_subagent')?.activity, 'thinking')
  assert.equal(classifyToolActivity('run_workflow')?.activity, 'thinking')
  assert.equal(classifyToolActivity('send_message')?.activity, 'thinking')
  assert.equal(classifyToolActivity('task')?.activity, 'thinking')
  assert.equal(classifyToolActivity('custom_internal_tool')?.activity, 'thinking')

  for (const noise of ['update_steps', 'task_boundary', 'notify_user', 'manage_task']) {
    assert.equal(isNoiseTool(noise), true)
    assert.equal(classifyToolActivity(noise), null)
  }

  assert.equal(normalizeActivityKind('big-task'), 'proud')
  assert.equal(normalizeActivityKind('ELICITATION'), 'asking')

  const counter = new TurnToolCounter(8)
  for (let i = 1; i <= 7; i += 1) {
    assert.equal(counter.increment('alpha'), i)
  }
  assert.deepEqual(counter.consumeTurn('alpha'), { toolCount: 7, bigTask: false })
  assert.equal(counter.get('alpha'), 0)
  for (let i = 1; i <= 8; i += 1) {
    counter.increment('beta')
  }
  assert.deepEqual(counter.consumeTurn('beta'), { toolCount: 8, bigTask: true })
  assert.equal(counter.get('beta'), 0)
})

test('detects cross-bot handoffs from CLI commands and orchestration prompts with redaction and dedupe', () => {
  const fromCmd = detectInteractionFromCommand({
    command: `orca orchestration send --from bot:alpha --to bot:beta --type handoff --subject 'Transfer it'\\''s release check' --body '--to bot:gamma token=supersecret'`,
    senderBot: 'fallback'
  })
  assert.deepEqual(fromCmd, {
    fromBot: 'alpha',
    toBot: 'beta',
    kind: 'handoff',
    summary: "Transfer it's release check"
  })

  const replyCmd = detectInteractionFromTool({
    tool: 'run_command',
    input: { CommandLine: 'orca orchestration reply --to=bot:planner --subject="Need confirmation"' },
    senderBot: 'builder'
  })
  assert.deepEqual(replyCmd, {
    fromBot: 'builder',
    toBot: 'planner',
    kind: 'reply',
    summary: 'Need confirmation'
  })

  const dispatchCmd = detectInteractionFromCommand({
    command: 'orca orchestration worker-start --to bot:builder --spec "Run tests"',
    senderBot: 'planner'
  })
  assert.deepEqual(dispatchCmd, {
    fromBot: 'planner',
    toBot: 'builder',
    kind: 'dispatch'
  })

  // Non-terminal tool ignored
  assert.equal(
    detectInteractionFromTool({
      tool: 'read_file',
      input: { CommandLine: 'orca orchestration send --to bot:beta --type handoff' },
      senderBot: 'alpha'
    }),
    null
  )

  // Self-handoff, session IDs, unknown types, and secret summaries handled safely
  assert.equal(
    detectInteractionFromCommand({
      command: 'orca orchestration send --to bot:alpha --type handoff',
      senderBot: 'alpha'
    }),
    null
  )
  assert.equal(
    detectInteractionFromCommand({
      command: 'orca orchestration send --to orca_session_id:1234-5678 --type handoff',
      senderBot: 'alpha'
    }),
    null
  )
  assert.equal(
    detectInteractionFromCommand({
      command: 'orca orchestration send --to bot:beta --type status --subject "heartbeat"',
      senderBot: 'alpha'
    }),
    null
  )
  assert.equal(sanitizeInteractionSummary('token=abc12345'), undefined)
  assert.equal(sanitizeInteractionSummary('Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9'), undefined)
  assert.equal(sanitizeInteractionSummary('x'.repeat(90)), undefined)
  const truncated = sanitizeInteractionSummary(
    'Review release baseline check for module alpha and verify all offline unit tests pass today'
  )
  assert.ok(truncated && Array.from(truncated).length === 60)

  // Entry B: orchestration prompt headers
  const fromHeader = detectInteractionFromPrompt({
    inputKind: 'orchestration',
    recipientBot: 'beta',
    prompt: 'From: bot:alpha\nType: question\nSubject: Check API schema\n\nBody text here.'
  })
  assert.deepEqual(fromHeader, {
    fromBot: 'alpha',
    toBot: 'beta',
    kind: 'question',
    summary: 'Check API schema'
  })

  const fromRoleHeader = detectInteractionFromPrompt({
    inputKind: 'orchestration',
    recipientBot: 'builder',
    prompt: 'From: Planner (lead)\nSubject: Start task\n'
  })
  assert.deepEqual(fromRoleHeader, {
    fromBot: 'planner',
    toBot: 'builder',
    kind: 'handoff',
    summary: 'Start task'
  })

  const fromJsonPrompt = detectInteractionFromPrompt({
    inputKind: 'orchestration',
    recipientBot: 'builder',
    prompt: JSON.stringify({
      botRequest: {
        from: 'bot:planner',
        kind: 'dispatch',
        subject: 'Build module'
      }
    })
  })
  assert.deepEqual(fromJsonPrompt, {
    fromBot: 'planner',
    toBot: 'builder',
    kind: 'dispatch',
    summary: 'Build module'
  })

  // Non-orchestration, missing sender, or deep-body From: are NOT fabricated
  assert.equal(
    detectInteractionFromPrompt({
      inputKind: 'driving',
      recipientBot: 'beta',
      prompt: 'From: bot:alpha\nHello'
    }),
    null
  )
  assert.equal(
    detectInteractionFromPrompt({
      inputKind: 'orchestration',
      recipientBot: 'beta',
      prompt: 'No sender header in this prompt'
    }),
    null
  )
  assert.equal(
    detectInteractionFromPrompt({
      inputKind: 'orchestration',
      recipientBot: 'beta',
      prompt: 'From: orca_session_id:abcd-1234\nHello'
    }),
    null
  )
  assert.equal(
    detectInteractionFromPrompt({
      inputKind: 'orchestration',
      recipientBot: 'beta',
      prompt: `${'\n'.repeat(14)}From: bot:alpha\nLate line`
    }),
    null
  )

  // Deduper: 3s cooldown per (fromBot, toBot, kind)
  const deduper = new InteractionDeduper(3000)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 10_000), true)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 12_999), false)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'question' }, 12_999), true)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 13_000), true)
})

test('handles v0.4.0 hooks asynchronously, dedupes interactions, marks big_task on >=8 tools, and enforces safe config patch', async () => {
  let fakeNow = 6_000_000
  main.setClockForTesting(() => fakeNow)

  const calls = installStageFetchMock({ appearanceScope: 'all', snakeCaseConfig: true })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/home/dev/.orca/bots/alpha', branch: null, hostId: 'local' },
          { id: 'ws-beta', kind: 'folder', name: 'Beta', path: '/home/dev/.orca/bots/beta', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-alpha',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 'term-alpha', title: 'Alpha' }]
      },
      'agents.list': ({ workspaceId }: { workspaceId?: string }) => {
        if (workspaceId === 'ws-beta') {
          return {
            agents: [
              {
                terminalId: 'term-beta',
                title: 'Beta',
                agent: 'codex',
                state: 'working',
                stateStartedAt: fakeNow,
                sessionId: 'sess-beta-init'
              }
            ]
          }
        }
        return { agents: [] }
      }
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // GET /state snake_case v0.4.0 fields parsed properly
  const initial = await worker.request('stage.status')
  assert.equal(initial.edgePeekEnabled, true)
  assert.equal(initial.hideInFullscreen, true)
  assert.equal(initial.optionPassthroughEnabled, true)
  assert.equal(initial.askingSoundEnabled, true)
  assert.equal(initial.doneSoundEnabled, false)
  assert.equal(initial.interactionEffectsEnabled, true)
  assert.equal(initial.optionPassthrough, true)
  assert.equal(initial.fullscreenHidden, false)
  assert.equal(initial.activeInteractions?.length, 1)

  // Start a tracked session on alpha so done triggers properly
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    workspaceListId: 'ws-alpha',
    terminalId: 'term-alpha',
    paneKey: 'pane-alpha',
    sessionId: 'sess-alpha-1',
    state: 'working',
    receivedAt: fakeNow
  })

  // Noise tool is ignored and does not increment tool_count
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'update_steps',
    input: {}
  })

  // Async ask sets activity=asking, state=waiting, async_ask_ts
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'request_user_input_async',
    input: {}
  })
  // 6 more tools + 1 orchestration command = 8 counted tools total
  for (let i = 0; i < 6; i += 1) {
    await worker.hooks.fire('agent.tool.before', {
      agent: 'codex',
      workspaceId: 'ws-alpha',
      terminalId: 'term-alpha',
      tool: i % 2 === 0 ? 'read_file' : 'edit_file',
      input: {}
    })
  }
  const handoffDecision = await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'run_command',
    input: {
      CommandLine: "orca orchestration send --to bot:beta --type handoff --subject 'Pass review'"
    }
  })
  assert.equal(handoffDecision.kind, 'continue')

  // agent.tool.after and orchestration prompt within 3s must NOT emit duplicate /interaction or double-count tools
  await worker.hooks.fire('agent.tool.after', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'run_command',
    input: {
      CommandLine: "orca orchestration send --to bot:beta --type handoff --subject 'Pass review'"
    }
  })
  await worker.hooks.fire('agent.prompt.before', {
    agent: 'codex',
    terminalId: 'term-beta',
    prompt: 'From: bot:alpha\nType: handoff\nSubject: Pass review',
    inputKind: 'orchestration'
  })

  // After cooldown, terminal.send with orchestration inputKind maps term-beta -> beta and emits a new interaction
  fakeNow += 3100
  await worker.hooks.fire('terminal.send', {
    terminalId: 'term-beta',
    text: 'From: bot:alpha\nType: question\nSubject: Any blocker?',
    enter: true,
    inputKind: 'orchestration'
  })
  // Missing From: must NOT fabricate interaction
  await worker.hooks.fire('terminal.send', {
    terminalId: 'term-beta',
    text: 'Generic orchestration payload without sender',
    enter: true,
    inputKind: 'orchestration'
  })
  // /compact prompt reports compacting activity
  await worker.hooks.fire('agent.prompt.before', {
    agent: 'codex',
    terminalId: 'term-beta',
    prompt: '/compact',
    inputKind: 'driving'
  })

  await flushAsyncWork()

  const toolEvents = calls.filter((c) => c.path === '/event' && c.body?.bot === 'alpha' && typeof c.body?.tool === 'string')
  assert.equal(toolEvents.length, 8)
  assert.equal(toolEvents[0]?.body?.activity, 'asking')
  assert.equal(toolEvents[0]?.body?.state, 'waiting')
  assert.equal(typeof toolEvents[0]?.body?.async_ask_ts, 'number')
  assert.equal(toolEvents.at(-1)?.body?.tool_count, 8)

  const compactEvent = calls.find((c) => c.path === '/event' && c.body?.bot === 'beta' && c.body?.activity === 'compacting')
  assert.ok(compactEvent)

  const interactionCalls = calls.filter((c) => c.path === '/interaction')
  assert.equal(interactionCalls.length, 2)
  assert.equal(interactionCalls[0]?.body?.fromBot, 'alpha')
  assert.equal(interactionCalls[0]?.body?.toBot, 'beta')
  assert.equal(interactionCalls[0]?.body?.kind, 'handoff')
  assert.equal(interactionCalls[1]?.body?.kind, 'question')

  // Completing the turn emits big_task: true with tool_count: 8 and resets counter to 0
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    workspaceListId: 'ws-alpha',
    terminalId: 'term-alpha',
    paneKey: 'pane-alpha',
    sessionId: 'sess-alpha-1',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 95 }
  })
  const doneEvent = calls.filter((c) => c.path === '/event' && c.body?.bot === 'alpha' && c.body?.state === 'done').at(-1)
  assert.equal(doneEvent?.body?.tool_count, 8)
  assert.equal(doneEvent?.body?.big_task, true)

  // Next turn starts fresh at 1 tool -> big_task: false
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    workspaceListId: 'ws-alpha',
    terminalId: 'term-alpha',
    paneKey: 'pane-alpha',
    sessionId: 'sess-alpha-2',
    state: 'working',
    receivedAt: fakeNow + 200
  })
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'read_file',
    input: {}
  })
  await flushAsyncWork()
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    workspaceListId: 'ws-alpha',
    terminalId: 'term-alpha',
    paneKey: 'pane-alpha',
    sessionId: 'sess-alpha-2',
    state: 'done',
    receivedAt: fakeNow + 300,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 295 }
  })
  const secondDone = calls.filter((c) => c.path === '/event' && c.body?.bot === 'alpha' && c.body?.state === 'done').at(-1)
  assert.equal(secondDone?.body?.tool_count, 1)
  assert.equal(secondDone?.body?.big_task, false)

  // stage.setConfig forwards only allowlisted safe keys
  const cfgRes = await worker.request('stage.setConfig', {
    askingSoundEnabled: false,
    edgePeekEnabled: false,
    ...({ crosspetBridgeEnabled: true } as Record<string, unknown>)
  })
  assert.equal(cfgRes.ok, true)
  const lastCfg = calls.filter((c) => c.path === '/config').at(-1)
  assert.deepEqual(lastCfg?.body, {
    askingSoundEnabled: false,
    edgePeekEnabled: false
  })
  assert.equal(cfgRes.snapshot.askingSoundEnabled, false)
  assert.equal(cfgRes.snapshot.edgePeekEnabled, false)

  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('hook handlers return immediately even when Stage HTTP endpoints hang, and tool.after catches solo commands', async () => {
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/home/dev/.orca/bots/alpha', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-alpha',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 'term-alpha', title: 'Alpha' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  installStageFetchMock({ appearanceScope: 'all' })
  const worker = await mountWorker(main, { host })
  const hangingCalls = installStageFetchMock({ appearanceScope: 'all', hangEventPosts: true })

  const startedAt = performance.now()
  const decision = await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'edit_file',
    input: {}
  })
  const elapsedMs = performance.now() - startedAt
  assert.equal(decision.kind, 'continue')
  assert.ok(elapsedMs < 50, `Expected non-blocking hook return, got ${elapsedMs}ms`)

  // Observe-only agent.tool.after catches an orchestration command even when tool.before was not fired
  await worker.hooks.fire('agent.tool.after', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'bash',
    input: { command: 'orca orchestration send --to bot:beta --type reply --subject "All set"' }
  })
  await flushAsyncWork()
  assert.ok(hangingCalls.some((c) => c.path === '/event'))
  assert.ok(
    hangingCalls.some(
      (c) =>
        c.path === '/interaction' &&
        c.body?.fromBot === 'alpha' &&
        c.body?.toBot === 'beta' &&
        c.body?.kind === 'reply'
    )
  )

  await worker.deactivate()
})

test('handoff redaction catches prefixed keys, quoted values, Basic auth, AIza keys, and skips oversized JSON.parse', () => {
  const secretSummary =
    'handoff access_token="my super secret" client_secret=\'abc 123\' db_password=hunter2 Basic dXNlcjpwYXNz AIzaSyA12345678901234567890123456789012'
  const sanitized = sanitizeInteractionSummary(secretSummary, 120)
  assert.ok(
    sanitized === undefined ||
      (!sanitized.includes('my super secret') &&
        !sanitized.includes('abc 123') &&
        !sanitized.includes('hunter2') &&
        !sanitized.includes('dXNlcjpwYXNz') &&
        !sanitized.includes('AIzaSyA')),
    `expected redacted summary, got: ${String(sanitized)}`
  )

  // Oversized JSON prompt (>16KB) must skip JSON.parse cleanly without crashing or hanging
  const hugeJson = `{"from":"bot:alpha","type":"handoff","blob":"${'x'.repeat(20_000)}"}`
  const res = detectInteractionFromPrompt({
    prompt: hugeJson,
    inputKind: 'orchestration',
    recipientBot: 'beta'
  })
  assert.equal(res, null)
})

test('worker isolates turn tool counts per session so two parallel 4-tool sessions never trigger big_task', async () => {
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/home/dev/.orca/bots/alpha', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-alpha',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 't1', title: 'Alpha 1' }, { id: 't2', title: 'Alpha 2' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const calls = installStageFetchMock({ appearanceScope: 'all' })
  const worker = await mountWorker(main, { host })
  const baseMs = Date.now()
  main.setClockForTesting(() => baseMs + 5000)

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p1',
    terminalId: 't1',
    sessionId: 's1',
    state: 'working',
    receivedAt: baseMs + 5000
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p2',
    terminalId: 't2',
    sessionId: 's2',
    state: 'working',
    receivedAt: baseMs + 5000
  })

  for (let i = 0; i < 4; i += 1) {
    await worker.hooks.fire('agent.tool.before', {
      agent: 'codex',
      workspaceId: 'ws-alpha',
      terminalId: 't1',
      tool: 'read_file',
      input: {}
    })
    await worker.hooks.fire('agent.tool.before', {
      agent: 'codex',
      workspaceId: 'ws-alpha',
      terminalId: 't2',
      tool: 'edit_file',
      input: {}
    })
  }
  await flushAsyncWork()

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p1',
    terminalId: 't1',
    sessionId: 's1',
    state: 'done',
    receivedAt: baseMs + 6000,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: baseMs + 6000 }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p2',
    terminalId: 't2',
    sessionId: 's2',
    state: 'done',
    receivedAt: baseMs + 6100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: baseMs + 6100 }
  })
  await flushAsyncWork()

  const doneEvents = calls.filter((c) => c.path === '/event' && c.body?.state === 'done')
  assert.ok(doneEvents.length >= 1)
  assert.equal(doneEvents.every((c) => c.body?.big_task === false), true)
  assert.equal(doneEvents[0].body?.tool_count, 4)

  await worker.deactivate()
})
