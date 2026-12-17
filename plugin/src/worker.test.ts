import { afterEach, assert, mockHost, mountWorker, test } from 'orca/testing'
import * as main from './worker'

interface RecordedCall {
  path: string
  method: string
  body: Record<string, unknown> | null
}

const originalFetch = globalThis.fetch

afterEach(() => {
  globalThis.fetch = originalFetch
})

function installStageFetchMock(): RecordedCall[] {
  const calls: RecordedCall[] = []
  let enabled = true
  let dutyBot: string | null = null
  let trackAllWorkspaces = false
  let showDiscoveredBots = false
  const botPets: Record<string, string> = {}
  let hiddenBots: string[] = ['nova']
  let activeBots: Array<Record<string, unknown>> = []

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
        tts_configured: false,
        tts_online: false,
        tts_speak_configured: false,
        focused_bot: 'atlas',
        config: {
          enabled,
          dutyBot,
          spriteScale: 1.0,
          bubbleDurationSec: 7.0,
          language: 'en',
          trackAllWorkspaces,
          showDiscoveredBots,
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
      'workspace.readContext': null,
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })

  // Non-bot workspace is ignored when trackAllWorkspaces is false
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-repo',
    workspaceListId: 'ws-repo',
    paneKey: 'pane-repo',
    sessionId: 'sess-repo',
    state: 'working',
    receivedAt: 900
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'my-web-app').length, 0)

  // Parallel sessions aggregation
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-a',
    sessionId: 'sess-a',
    state: 'working',
    receivedAt: 1000
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-b',
    sessionId: 'sess-b',
    state: 'working',
    receivedAt: 1010
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-a',
    sessionId: 'sess-a',
    state: 'done',
    receivedAt: 1020
  })
  assert.equal(calls.filter((c) => c.path === '/event' && c.body?.bot === 'atlas').at(-1)?.body?.state, 'working')

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-b',
    sessionId: 'sess-b',
    state: 'done',
    receivedAt: 1030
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

  const trackRes = await worker.request('stage.setTrackAllWorkspaces', { trackAllWorkspaces: true })
  assert.equal(trackRes.ok, true)
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-repo',
    workspaceListId: 'ws-repo',
    paneKey: 'pane-repo-2',
    sessionId: 'sess-repo-2',
    state: 'working',
    receivedAt: 1050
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
