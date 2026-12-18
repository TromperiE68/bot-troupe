import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, assert, mockHost, mountWorker, test } from 'orca/testing'
import * as main from './worker'
import type { AppearanceScope } from './protocol'

interface RecordedCall {
  path: string
  method: string
  body: Record<string, unknown> | null
}

const originalFetch = globalThis.fetch

afterEach(() => {
  globalThis.fetch = originalFetch
  main.setClockForTesting(null)
})

function installStageFetchMock(initial?: {
  appearanceScope?: AppearanceScope
  engagedWindowSec?: number
  maxConcurrentPets?: number
  ttsPlaying?: boolean
  ttsBot?: string | null
  initialActiveBots?: Array<Record<string, unknown>>
}): RecordedCall[] {
  const calls: RecordedCall[] = []
  let enabled = true
  let dutyBot: string | null = null
  let trackAllWorkspaces = false
  let showDiscoveredBots = false
  let appearanceScope: AppearanceScope = initial?.appearanceScope ?? 'engaged'
  let engagedWindowSec = initial?.engagedWindowSec ?? 600
  let maxConcurrentPets = initial?.maxConcurrentPets ?? 3
  const ttsPlaying = initial?.ttsPlaying ?? false
  const ttsBot = initial?.ttsBot ?? null
  const botPets: Record<string, string> = {}
  let hiddenBots: string[] = ['nova']
  let activeBots: Array<Record<string, unknown>> = initial?.initialActiveBots ? [...initial.initialActiveBots] : []

  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    const method = (init?.method ?? 'GET').toUpperCase()
    const body = typeof init?.body === 'string' ? (JSON.parse(init.body) as Record<string, unknown>) : null
    const path = new URL(url).pathname
    calls.push({ path, method, body })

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
        engaged_window_sec: engagedWindowSec,
        max_concurrent_pets: maxConcurrentPets,
        config: {
          enabled,
          dutyBot,
          spriteScale: 1.0,
          bubbleDurationSec: 7.0,
          language: 'en',
          trackAllWorkspaces,
          showDiscoveredBots,
          appearanceScope,
          engagedWindowSec,
          maxConcurrentPets,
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
      if (typeof body?.engagedWindowSec === 'number') engagedWindowSec = body.engagedWindowSec
      if (typeof body?.maxConcurrentPets === 'number') maxConcurrentPets = body.maxConcurrentPets
      if (body?.botPets && typeof body.botPets === 'object') {
        for (const [k, v] of Object.entries(body.botPets as Record<string, string | null>)) {
          if (v) botPets[k] = v
          else delete botPets[k]
        }
      }
      payload = { ok: true }
    } else if (path === '/reset-positions') {
      hiddenBots = []
      activeBots = [
        { bot: 'atlas', displayName: 'Atlas', phase: 'roaming', animation: 'idle', anchored: false },
        { bot: 'nova', displayName: 'Nova', phase: 'roaming', animation: 'idle', anchored: false }
      ]
      payload = { ok: true, active_count: 2, hidden_bots: [] }
    } else if (path === '/simulate') {
      if (body?.action === 'demo') {
        activeBots = [
          { bot: 'atlas', displayName: 'Atlas', phase: 'working', animation: 'running', anchored: false },
          {
            bot: 'nova',
            displayName: 'Nova',
            phase: 'reviewing',
            animation: 'review',
            anchored: false,
            bubble_from_tts: true,
            bubble_text: 'Build finished and tests are green.'
          }
        ]
      } else if (body?.action === 'clear') {
        activeBots = []
      }
      payload = { ok: true }
    } else if (path === '/event' || path === '/reload') {
      payload = { ok: true }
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

  // Reset positions unhides hidden bots and resets custom anchors
  const resetRes = await worker.request('stage.resetPositions')
  assert.equal(resetRes.ok, true)
  assert.deepEqual(resetRes.snapshot.hiddenBots, [])
  assert.equal(resetRes.snapshot.activeCount, 2)

  // Demo, botPet assignment, trackAllWorkspaces, and clear
  const demoRes = await worker.request('stage.demo')
  assert.equal(demoRes.ok, true)
  assert.equal(demoRes.snapshot.activeCount, 2)

  const petRes = await worker.request('stage.setBotPet', { botId: 'atlas', petId: 'owl-coder' })
  assert.equal(petRes.ok, true)
  assert.equal(petRes.snapshot.discoveredBots.find((b) => b.id === 'atlas')?.explicitPetId, 'owl-coder')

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
  assert.equal(clearRes.snapshot.activeCount, 0)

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
