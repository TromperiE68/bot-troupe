import { mkdtempSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, assert, beforeEach, mockHost, mountWorker, test } from 'orca/testing'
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
import type { ConnectionState, StageRuntimeState } from './protocol'

interface RecordedCall {
  path: string
  method: string
  headers: Record<string, string>
  rawBody: string | undefined
  body: Record<string, unknown> | null
  redirect: RequestRedirect | undefined
}

const V2_ALLOWED_KEYS = new Set([
  'v',
  'type',
  'source',
  'harness',
  'event_id',
  'occurred_at_ms',
  'state',
  'session_id',
  'turn_id',
  'seq',
  'activity',
  'cwd_basename',
  'host_bundle',
  'host_pid',
  'host_started_at',
  'connection_id',
  'call_id',
  'parent_session_id',
  'bot',
  'display_name',
  'outcome',
  'tool_count',
  'big_task',
  'summary'
])

const FORBIDDEN_SENSITIVE_AND_CONFIG_KEYS = new Set([
  'prompt',
  'message',
  'last_assistant_message',
  'last-assistant-message',
  'lastassistantmessage',
  'transcript',
  'tool',
  'tool_name',
  'tool_input',
  'toolinput',
  'tool_output',
  'tooloutput',
  'args',
  'arguments',
  'stdout',
  'stderr',
  'cwd',
  'full_path',
  'fullpath',
  'env',
  'command',
  'token',
  'authorization',
  'api_key',
  'apikey',
  'secret',
  'workspace_id',
  'async_ask_ts',
  'trusted',
  'verified',
  'authenticated',
  'hook_written_at_ms'
])

const originalFetch = globalThis.fetch
const originalHome = process.env.HOME
const originalStageUrl = process.env.ORCA_PET_STAGE_URL
const originalStagePort = process.env.ORCA_PET_STAGE_PORT
const originalTokenPath = process.env.ORCA_PET_STAGE_TOKEN_PATH

const tempDirs: string[] = []

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix))
  tempDirs.push(dir)
  return dir
}

beforeEach(() => {
  const isolatedHome = makeTempDir('orca-pet-test-home-')
  process.env.HOME = isolatedHome
  delete process.env.ORCA_PET_STAGE_TOKEN_PATH
  delete process.env.ORCA_PET_STAGE_URL
  delete process.env.ORCA_PET_STAGE_PORT
  main.resetAuthTokenCacheForTesting()
})

afterEach(() => {
  globalThis.fetch = originalFetch
  main.setClockForTesting(null)
  main.resetAuthTokenCacheForTesting()
  if (originalHome === undefined) delete process.env.HOME
  else process.env.HOME = originalHome
  if (originalStageUrl === undefined) delete process.env.ORCA_PET_STAGE_URL
  else process.env.ORCA_PET_STAGE_URL = originalStageUrl
  if (originalStagePort === undefined) delete process.env.ORCA_PET_STAGE_PORT
  else process.env.ORCA_PET_STAGE_PORT = originalStagePort
  if (originalTokenPath === undefined) delete process.env.ORCA_PET_STAGE_TOKEN_PATH
  else process.env.ORCA_PET_STAGE_TOKEN_PATH = originalTokenPath
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()
    if (dir) rmSync(dir, { recursive: true, force: true })
  }
})

function assertStrictV2Event(body: Record<string, unknown>): void {
  assert.equal(body.v, 2)
  assert.equal(body.type, 'agent.status')
  assert.equal(body.source, 'orca')
  assert.equal(body.harness, 'orca')
  assert.equal(typeof body.event_id, 'string')
  assert.ok((body.event_id as string).length > 0 && (body.event_id as string).length <= 128)
  assert.equal(typeof body.occurred_at_ms, 'number')
  assert.ok(Number.isInteger(body.occurred_at_ms) && (body.occurred_at_ms as number) > 0)
  for (const key of Object.keys(body)) {
    assert.ok(V2_ALLOWED_KEYS.has(key), `unexpected v2 key: ${key}`)
    assert.equal(FORBIDDEN_SENSITIVE_AND_CONFIG_KEYS.has(key.toLowerCase()), false, `forbidden key: ${key}`)
  }
  if ('host_bundle' in body) {
    assert.equal(body.host_bundle, 'com.stablyai.orca')
  }
  if ('session_id' in body) {
    const sid = body.session_id as string
    assert.equal(/[/\\\s]/.test(sid), false, `invalid session_id: ${sid}`)
  }
  if ('parent_session_id' in body) {
    assert.notEqual(body.parent_session_id, body.session_id)
  }
}

interface MockStageController {
  calls: RecordedCall[]
  setOrcaConnection: (state: ConnectionState, connectionId?: string | null) => void
  setRuntimeState: (runtimeState: StageRuntimeState) => void
  setCounts: (connected: number, active: number, asking?: boolean) => void
  setStateOverride: (fn: (() => Response) | null) => void
  setOpenSettingsOverride: (fn: (() => Response) | null) => void
}

function installStageFetchMock(initial?: {
  runtimeState?: StageRuntimeState
  language?: 'en' | 'zh'
  connectedHarnessCount?: number
  totalActiveSessions?: number
  hasAnyAsking?: boolean
  orcaSplitNamedBots?: boolean
  orcaConnectionState?: ConnectionState
  orcaConnectionId?: string | null
  useSlimConnectionShape?: boolean
  requiredToken?: string | null
  hangEventPosts?: boolean
  onPostEvent?: (call: RecordedCall) => Response | Promise<Response> | null
}): MockStageController {
  const calls: RecordedCall[] = []
  let runtimeState: StageRuntimeState = initial?.runtimeState ?? 'running'
  const language: 'en' | 'zh' = initial?.language ?? 'en'
  let connectedHarnessCount = initial?.connectedHarnessCount ?? 2
  let totalActiveSessions = initial?.totalActiveSessions ?? 1
  let hasAnyAsking = initial?.hasAnyAsking ?? false
  let orcaSplitNamedBots = initial?.orcaSplitNamedBots ?? true
  let orcaConnectionState: ConnectionState = initial?.orcaConnectionState ?? 'connected'
  let orcaConnectionId: string | null = initial?.orcaConnectionId ?? null
  let stateOverride: (() => Response) | null = null
  let openSettingsOverride: (() => Response) | null = null

  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    const method = (init?.method ?? 'GET').toUpperCase()
    const rawHeaders = (init?.headers ?? {}) as Record<string, string>
    const headers: Record<string, string> = {}
    for (const [k, v] of Object.entries(rawHeaders)) {
      headers[k.toLowerCase()] = v
    }
    const rawBody = typeof init?.body === 'string' ? init.body : undefined
    const body = rawBody !== undefined ? (JSON.parse(rawBody) as Record<string, unknown>) : null
    const path = new URL(url).pathname
    const recorded: RecordedCall = { path, method, headers, rawBody, body, redirect: init?.redirect }
    calls.push(recorded)

    if (initial?.requiredToken && headers.authorization !== `Bearer ${initial.requiredToken}`) {
      return new Response(JSON.stringify({ ok: false, error: 'unauthorized' }), {
        status: 401,
        headers: { 'Content-Type': 'application/json' }
      })
    }

    if (path === '/state') {
      if (stateOverride) return stateOverride()
      const conn = {
        state: orcaConnectionState,
        connection_id: orcaConnectionId,
        hook_written_at_ms: orcaConnectionId ? 100_000 : null,
        last_handshake_at_ms: orcaConnectionState === 'connected' ? 100_500 : null,
        last_event_at_ms: orcaConnectionState === 'connected' ? 101_000 : null
      }
      const payload = initial?.useSlimConnectionShape
        ? {
            ok: true,
            schema_version: 2,
            runtime_state: runtimeState,
            language,
            connected_harness_count: connectedHarnessCount,
            total_active_sessions: totalActiveSessions,
            has_any_asking: hasAnyAsking,
            orca_split_named_bots: orcaSplitNamedBots,
            orca_connection: conn
          }
        : {
            schema_version: 2,
            generated_at_ms: 1766179010123,
            runtime_state: runtimeState,
            visible: true,
            visibility_reason: 'ok',
            language,
            has_any_asking: hasAnyAsking,
            total_active_sessions: totalActiveSessions,
            total_badge_count: totalActiveSessions,
            connected_harness_count: connectedHarnessCount,
            orca_split_named_bots: orcaSplitNamedBots,
            first_run_onboarding_needed: connectedHarnessCount === 0,
            harnesses: [
              {
                harness: 'orca',
                connection: conn,
                sessions: [{ cwd_basename: 'should-never-leak' }]
              }
            ],
            diagnostics: {
              port: 19882,
              token_health: 'ok',
              config_path_display: '~/should-never-leak/config.json'
            }
          }
      return new Response(JSON.stringify(payload), {
        status: 200,
        headers: { 'Content-Type': 'application/json' }
      })
    }

    if (path === '/ui/open-settings' && method === 'POST') {
      if (openSettingsOverride) return openSettingsOverride()
      return new Response(null, { status: 204 })
    }

    if (path === '/orca/presentation' && method === 'POST') {
      if (typeof body?.orca_split_named_bots === 'boolean') {
        orcaSplitNamedBots = body.orca_split_named_bots
      }
      return new Response(JSON.stringify({ ok: true, orca_split_named_bots: orcaSplitNamedBots }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' }
      })
    }

    if ((path === '/event' || path === '/interaction') && initial?.hangEventPosts) {
      return new Promise<Response>(() => {
        // Intentionally never resolves to prove non-blocking delivery and timeout handling.
      })
    }

    if (path === '/event' && initial?.onPostEvent) {
      const custom = initial.onPostEvent(recorded)
      if (custom) return custom
    }

    return new Response(JSON.stringify({ ok: true }), {
      status: 200,
      headers: { 'Content-Type': 'application/json' }
    })
  }) as typeof fetch

  return {
    calls,
    setOrcaConnection(state, connectionId = null) {
      orcaConnectionState = state
      orcaConnectionId = connectionId
    },
    setRuntimeState(next) {
      runtimeState = next
    },
    setCounts(connected, active, asking = false) {
      connectedHarnessCount = connected
      totalActiveSessions = active
      hasAnyAsking = asking
    },
    setStateOverride(fn) {
      stateOverride = fn
    },
    setOpenSettingsOverride(fn) {
      openSettingsOverride = fn
    }
  }
}

async function flushAsyncWork(ms = 20): Promise<void> {
  await Promise.resolve()
  await new Promise((resolve) => setTimeout(resolve, ms))
}

test('manifest enforces minimal read-only permissions, four pass hooks, no old commands, and no auto-approval', () => {
  const manifestPath = new URL('../orca-plugin.json', import.meta.url)
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8')) as {
    version: string
    capabilities: Array<{ kind: string }>
    contributes: {
      hooks: Array<{ event: string; onError: string }>
      commands: Array<{ id: string }>
      statusBarItems: Array<{ id: string; command: string }>
      panels: Array<{ id: string }>
    }
    autoApprove?: unknown
  }

  assert.equal(manifest.version, '1.1.0')
  assert.deepEqual(
    manifest.capabilities.map((c) => c.kind),
    ['workspace:read', 'agent:read']
  )
  assert.deepEqual(manifest.contributes.hooks, [
    { event: 'agent.tool.before', onError: 'pass' },
    { event: 'agent.tool.after', onError: 'pass' },
    { event: 'agent.prompt.before', onError: 'pass' },
    { event: 'terminal.send', onError: 'pass' }
  ])
  assert.deepEqual(
    manifest.contributes.commands.map((c) => c.id),
    ['orca-pet-stage.openSettings']
  )
  assert.deepEqual(
    manifest.contributes.statusBarItems.map((s) => ({ id: s.id, command: s.command })),
    [{ id: 'pet-stage-status', command: 'orca-pet-stage.openSettings' }]
  )
  assert.equal(manifest.contributes.panels.length, 1)
  assert.equal('autoApprove' in manifest, false)
})

test('forwards full v2 session lifecycle without aggregation, preserves asking/parent/call_id, and never hits legacy write routes', async () => {
  let fakeNow = 200_000
  main.setClockForTesting(() => fakeNow)

  const stage = installStageFetchMock({
    orcaConnectionState: 'pending_handshake',
    orcaConnectionId: 'conn-orca-1'
  })

  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          {
            id: 'ws-atlas',
            kind: 'folder',
            name: 'Atlas',
            path: '/virtual/.orca/bots/atlas',
            branch: null,
            hostId: 'local'
          },
          {
            id: 'ws-beta',
            kind: 'folder',
            name: 'Beta',
            path: '/virtual/.orca/bots/beta',
            branch: null,
            hostId: 'local'
          },
          {
            id: 'ws-repo',
            kind: 'worktree',
            name: 'sample-repo',
            path: '/virtual/projects/sample-repo',
            branch: 'main',
            hostId: 'local'
          }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-atlas',
        branch: '',
        displayName: 'Atlas',
        terminals: [{ id: 'term-a', title: 'Atlas' }]
      },
      'agents.list': ({ workspaceId }: { workspaceId?: string }) => {
        if (workspaceId === 'ws-beta') {
          return {
            agents: [
              { terminalId: 'term-b1', title: 'B1', agent: 'codex', state: 'working', stateStartedAt: fakeNow, sessionId: 'sess-b1' },
              { terminalId: 'term-b2', title: 'B2', agent: 'codex', state: 'waiting', stateStartedAt: fakeNow, sessionId: 'sess-b2' }
            ]
          }
        }
        return { agents: [] }
      }
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  // Snapshot is strictly redacted (no paths, sessions, or connection_id leaked to panel).
  const snap = await worker.request('stage.status')
  assert.deepEqual(Object.keys(snap).sort(), [
    'connectedHarnessCount',
    'errorKind',
    'hasAnyAsking',
    'language',
    'orcaConnectionState',
    'orcaSplitNamedBots',
    'runtimeState',
    'stageOnline',
    'totalActiveSessions'
  ])
  assert.equal(JSON.stringify(snap).includes('conn-orca-1'), false)
  assert.equal(JSON.stringify(snap).includes('should-never-leak'), false)

  // Reconcile sync sends one entry per active session (no aggregation, no v: 2, no connection_id, no message).
  const syncCall = stage.calls.filter((c) => c.path === '/event' && c.body?.type === 'sync').at(-1)
  assert.ok(syncCall)
  assert.equal('v' in (syncCall.body ?? {}), false)
  assert.equal('connection_id' in (syncCall.body ?? {}), false)
  const syncBots = (syncCall.body?.bots as Array<Record<string, unknown>>) ?? []
  assert.equal(syncBots.length, 2)
  assert.deepEqual(
    syncBots.map((e) => ({ bot: e.bot, session_id: e.session_id, state: e.state })).sort((a, b) => String(a.session_id).localeCompare(String(b.session_id))),
    [
      { bot: 'beta', session_id: 'sess-b1', state: 'working' },
      { bot: 'beta', session_id: 'sess-b2', state: 'waiting' }
    ]
  )
  assert.equal(syncBots.every((e) => !('message' in e) && !('connection_id' in e)), true)

  // Non-bot code workspace is ignored completely.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-repo',
    workspaceListId: 'ws-repo',
    paneKey: 'pane-repo',
    sessionId: 'sess-repo',
    state: 'working',
    receivedAt: fakeNow
  })

  // Two parallel sessions on Atlas: sess-a waits, sess-b works, then sess-b finishes/fails.
  // Worker MUST forward EVERY event separately without suppressing sess-b or clobbering sess-a.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    terminalId: 'term-a',
    paneKey: 'pane-a',
    sessionId: 'sess-a',
    state: 'waiting',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    terminalId: 'term-a2',
    paneKey: 'pane-a2',
    sessionId: 'sess-b',
    state: 'working',
    receivedAt: fakeNow + 10
  })
  // Host API 1.10 payloads without parentSessionId must omit parent_session_id (never fabricate it).
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    terminalId: 'term-a3',
    paneKey: 'pane-a3',
    sessionId: 'sess-self',
    state: 'blocked',
    receivedAt: fakeNow + 15
  })

  // Hook forwards call_id + activity (drops raw tool name & input), carries connection_id & monotonic seq.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-atlas',
    terminalId: 'term-a2',
    tool: 'read_file',
    callId: 'call-xyz-1',
    input: { Path: '/Users/secret/file.ts' }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    terminalId: 'term-a2',
    paneKey: 'pane-a2',
    sessionId: 'sess-b',
    state: 'done',
    receivedAt: fakeNow + 40,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 35 }
  })

  // Cold-replayed done with no prior session MUST be dropped (no flash, no fake handshake).
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-cold',
    sessionId: 'sess-unseen',
    state: 'done',
    receivedAt: fakeNow + 50,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 45 }
  })

  // Cancelled and superseded sessions close cleanly as idle.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-c',
    sessionId: 'sess-cancel',
    state: 'working',
    receivedAt: fakeNow + 60
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-c',
    sessionId: 'sess-cancel',
    state: 'done',
    receivedAt: fakeNow + 70,
    mainAgent: { state: 'done', outcome: 'cancellation', stateStartedAt: fakeNow + 65 }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-s',
    sessionId: 'sess-sup',
    state: 'working',
    receivedAt: fakeNow + 80
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-s',
    sessionId: 'sess-sup',
    state: 'done',
    receivedAt: fakeNow + 90,
    mainAgent: { state: 'done', outcome: 'superseded', stateStartedAt: fakeNow + 85 }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-f',
    sessionId: 'sess-fail',
    state: 'working',
    receivedAt: fakeNow + 100
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-f',
    sessionId: 'sess-fail',
    state: 'done',
    receivedAt: fakeNow + 110,
    mainAgent: { state: 'done', outcome: 'failure', stateStartedAt: fakeNow + 105 }
  })

  await flushAsyncWork()

  const v2Events = stage.calls.filter((c) => c.path === '/event' && c.body?.v === 2)
  assert.ok(v2Events.length >= 10)
  for (const call of v2Events) {
    assertStrictV2Event(call.body!)
    assert.equal(call.body?.connection_id, 'conn-orca-1')
    assert.equal(call.rawBody?.includes('/Users/secret'), false)
    assert.equal(call.rawBody?.includes('/virtual/'), false)
    assert.equal(call.body?.bot === 'sample-repo', false)
  }

  // Note: orca/testing's worker.emit strips undeclared Host API 1.10 fields like parentSessionId,
  // so verify parent_session_id validation directly (strict rejection of slashes, spaces, bidi, self-ref).
  assert.equal(main.extractTrustedParentSessionId({ parentSessionId: 'sess-a' }, 'sess-b'), 'sess-a')
  assert.equal(main.extractTrustedParentSessionId({ parent_session_id: 'sess-parent/bad' }, 'sess-b'), null)
  assert.equal(main.extractTrustedParentSessionId({ parent_session_id: 'sess parent' }, 'sess-b'), null)
  assert.equal(main.extractTrustedParentSessionId({ parent_session_id: 'sess\u202ebad' }, 'sess-b'), null)
  assert.equal(main.extractTrustedParentSessionId({ parentSessionId: 'sess-self' }, 'sess-self'), null)
  assert.equal(main.extractTrustedParentSessionId({}, 'sess-b'), null)
  assert.equal(main.sanitizeSessionId('sess/bad'), null)
  assert.equal(main.sanitizeSessionId('default'), null)

  const sessBEvents = v2Events.filter((c) => c.body?.session_id === 'sess-b').map((c) => c.body!)
  assert.deepEqual(sessBEvents.map((e) => e.state), ['working', 'working', 'done'])
  assert.equal(sessBEvents[1].call_id, 'call-xyz-1')
  assert.equal(sessBEvents[1].activity, 'reading')
  assert.equal(sessBEvents[1].tool_count, 1)
  assert.equal(sessBEvents[2].outcome, 'success')
  assert.equal(sessBEvents[2].tool_count, 1)
  assert.equal(sessBEvents[2].big_task, false)
  assert.ok((sessBEvents[1].seq as number) > (sessBEvents[0].seq as number))
  assert.ok((sessBEvents[2].seq as number) > (sessBEvents[1].seq as number))
  assert.equal(sessBEvents[0].turn_id, sessBEvents[1].turn_id)
  assert.equal(sessBEvents[1].turn_id, sessBEvents[2].turn_id)

  const selfEvent = v2Events.find((c) => c.body?.session_id === 'sess-self')
  assert.equal(selfEvent?.body?.state, 'blocked')
  assert.equal(v2Events.every((c) => !('parent_session_id' in (c.body ?? {}))), true)

  assert.equal(v2Events.some((c) => c.body?.session_id === 'sess-unseen'), false)
  assert.equal(v2Events.filter((c) => c.body?.session_id === 'sess-cancel').at(-1)?.body?.state, 'idle')
  assert.equal(v2Events.filter((c) => c.body?.session_id === 'sess-cancel').at(-1)?.body?.outcome, 'cancellation')
  const supEnd = v2Events.filter((c) => c.body?.session_id === 'sess-sup').at(-1)?.body
  assert.equal(supEnd?.state, 'idle')
  assert.equal('outcome' in (supEnd ?? {}), false)
  const failEnd = v2Events.filter((c) => c.body?.session_id === 'sess-fail').at(-1)?.body
  assert.equal(failEnd?.state, 'failed')
  assert.equal(failEnd?.outcome, 'failure')

  // Slim endpoint contracts: empty POST /ui/open-settings and boolean-only POST /orca/presentation.
  const openRes = await worker.request('stage.openSettings')
  assert.equal(openRes.ok, true)
  const openCall = stage.calls.find((c) => c.path === '/ui/open-settings')
  assert.ok(openCall)
  assert.equal(openCall.rawBody, undefined)
  assert.equal(openCall.headers['content-type'], undefined)
  assert.equal(openCall.redirect, 'manual')

  const cmdMsg = await worker.command('orca-pet-stage.openSettings')
  assert.equal(cmdMsg, 'Opened pet settings')

  const splitRes = await worker.request('stage.setOrcaPresentation', { orcaSplitNamedBots: false })
  assert.equal(splitRes.ok, true)
  assert.equal(splitRes.snapshot.orcaSplitNamedBots, false)
  const presCall = stage.calls.find((c) => c.path === '/orca/presentation')
  assert.deepEqual(presCall?.body, { orca_split_named_bots: false })

  // Non-boolean input rejected locally without issuing HTTP request.
  const presBefore = stage.calls.filter((c) => c.path === '/orca/presentation').length
  const badRes = await worker.request('stage.setOrcaPresentation', {
    orcaSplitNamedBots: 'false' as unknown as boolean
  })
  assert.equal(badRes.ok, false)
  assert.equal(stage.calls.filter((c) => c.path === '/orca/presentation').length, presBefore)

  // Legacy write/config/simulate routes must NEVER be called.
  for (const forbidden of ['/config', '/reset-positions', '/pet/action', '/simulate', '/reload']) {
    assert.equal(stage.calls.some((c) => c.path === forbidden), false, `forbidden route called: ${forbidden}`)
  }

  // Disconnecting Orca clears cached connection_id immediately so subsequent events never send a stale ID.
  stage.setOrcaConnection('not_connected', 'stale-conn-should-clear')
  await worker.request('stage.status')
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-atlas',
    workspaceListId: 'ws-atlas',
    paneKey: 'pane-post-disc',
    sessionId: 'sess-post-disc',
    state: 'working',
    receivedAt: fakeNow + 200
  })
  await flushAsyncWork()
  const postDisc = stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-post-disc').at(-1)
  assert.ok(postDisc)
  assert.equal('connection_id' in (postDisc.body ?? {}), false)

  await worker.deactivate()
})

test('executes next(event) strictly before bounded async delivery and caps concurrent in-flight requests', async () => {
  const stage = installStageFetchMock({ useSlimConnectionShape: true, orcaConnectionId: 'conn-slim' })
  let activeInFlight = 0
  let maxObservedInFlight = 0
  let deliveredEvents = 0
  const releaseCallbacks: Array<() => void> = []
  const callOrder: string[] = []

  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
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

  const worker = await mountWorker(main, { host })

  const innerFetch = globalThis.fetch
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    if (new URL(url).pathname === '/event') {
      callOrder.push('fetch')
      deliveredEvents += 1
      activeInFlight += 1
      if (activeInFlight > maxObservedInFlight) {
        maxObservedInFlight = activeInFlight
      }
      return new Promise<Response>((resolve) => {
        const done = () => {
          activeInFlight = Math.max(0, activeInFlight - 1)
          resolve(new Response(JSON.stringify({ ok: true }), { status: 200 }))
        }
        releaseCallbacks.push(done)
        init?.signal?.addEventListener('abort', done, { once: true })
      })
    }
    return innerFetch(input, init)
  }) as typeof fetch

  // Fire 100 rapid normal tool events while /event stalls:
  // each hook MUST return immediately (`continue`) with next() executing before fetch,
  // in-flight <= 4, and queue bounded <= 64.
  const start = performance.now()
  const firstPending = worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'read_file',
    input: {}
  })
  // Synchronously after hook invocation, async fetch MUST NOT have started yet.
  callOrder.push('after_sync_call')
  assert.equal((await firstPending).kind, 'continue')
  for (let i = 1; i < 100; i += 1) {
    const decision = await worker.hooks.fire('agent.tool.before', {
      agent: 'codex',
      workspaceId: 'ws-alpha',
      terminalId: 'term-alpha',
      tool: 'read_file',
      input: {}
    })
    assert.equal(decision.kind, 'continue')
  }
  const elapsedMs = performance.now() - start
  assert.ok(elapsedMs < 250, `Expected non-blocking hook burst, got ${elapsedMs}ms`)
  assert.equal(callOrder[0], 'after_sync_call')
  assert.equal(callOrder[1], 'fetch')

  await flushAsyncWork(10)
  assert.ok(maxObservedInFlight <= 4, `Expected concurrency <= 4, got ${maxObservedInFlight}`)

  // High-priority asking event MUST evict a queued normal item instead of getting dropped.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-alpha',
    tool: 'ask_question',
    input: {}
  })
  await flushAsyncWork(10)

  // Deactivate aborts in-flight requests and drains queue cleanly.
  await worker.deactivate()
  await flushAsyncWork(10)
  assert.ok(deliveredEvents < 100, `Expected bounded drop under stall, got ${deliveredEvents}`)
  assert.ok(stage.calls.filter((c) => c.path === '/event' && c.body?.v === 2).length <= 1)
})

test('calls next(event) strictly before fetch, preserves high-priority asking under saturation, and aborts on HTTP timeout', async () => {
  const order: string[] = []
  let releaseGate!: () => void
  let gateOpen = false
  let deliveredAsking = false
  const deliveredBodies: Array<Record<string, unknown>> = []
  let stalledStateAborted = false

  const capturedHooks = new Map<string, (event: unknown, next?: (e?: unknown) => unknown) => unknown>()
  const fakeOrca = {
    api: { major: 1, minor: 10 },
    commands: { register: () => ({ dispose() {} }) },
    events: { on: () => ({ dispose() {} }) },
    hooks: {
      on: (name: string, handler: (event: unknown, next?: (e?: unknown) => unknown) => unknown) => {
        capturedHooks.set(name, handler)
        return { dispose() {} }
      }
    },
    host: {
      has: () => true,
      call: async (method: string) => {
        if (method === 'workspace.list') {
          return {
            workspaces: [
              { id: 'ws-a', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
            ],
            truncated: false
          }
        }
        if (method === 'workspace.readContext') {
          return { workspaceId: 'ws-a', branch: '', displayName: 'Alpha', terminals: [{ id: 't-1', title: 'Alpha' }] }
        }
        if (method === 'agents.list') {
          return { agents: [] }
        }
        return { ok: true }
      }
    },
    panels: {
      handle: () => ({ dispose() {} }),
      post: () => {}
    },
    storage: {},
    settings: {},
    secrets: {},
    grantedCapabilities: ['workspace:read', 'agent:read'],
    log: () => {}
  }

  installStageFetchMock({ orcaConnectionId: 'conn-order' })
  await main.default(fakeOrca as unknown as Parameters<typeof main.default>[0])

  const innerFetch = globalThis.fetch
  const gatePromise = new Promise<void>((resolve) => {
    releaseGate = () => {
      gateOpen = true
      resolve()
    }
  })

  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    const pathname = new URL(url).pathname
    if (pathname === '/event') {
      order.push('fetch')
      const body = typeof init?.body === 'string' ? (JSON.parse(init.body) as Record<string, unknown>) : {}
      deliveredBodies.push(body)
      if (body.state === 'asking') deliveredAsking = true
      if (!gateOpen) {
        await gatePromise
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200 })
    }
    if (pathname === '/state') {
      return new Promise<Response>((_, reject) => {
        init?.signal?.addEventListener(
          'abort',
          () => {
            stalledStateAborted = true
            reject(new DOMException('aborted', 'AbortError'))
          },
          { once: true }
        )
      })
    }
    return innerFetch(input, init)
  }) as typeof fetch

  // 1) Verify next(event) runs BEFORE fetch executes.
  const toolBefore = capturedHooks.get('agent.tool.before')
  assert.ok(toolBefore)
  const sentinel = { continued: true }
  const ret = toolBefore(
    { agent: 'codex', workspaceId: 'ws-a', terminalId: 't-1', tool: 'read_file', input: {} },
    () => {
      order.push('next')
      return sentinel
    }
  )
  assert.equal(ret, sentinel)
  assert.deepEqual(order, ['next'])

  // 2) Fill the 4 in-flight + 64 queued slots with normal working events, then enqueue asking.
  for (let i = 0; i < 80; i += 1) {
    toolBefore(
      { agent: 'codex', workspaceId: 'ws-a', terminalId: 't-1', tool: 'read_file', input: {} },
      () => sentinel
    )
  }
  toolBefore(
    { agent: 'codex', workspaceId: 'ws-a', terminalId: 't-1', tool: 'ask_question', input: {} },
    () => sentinel
  )
  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(40)
  assert.equal(order[0], 'next')
  assert.equal(order[1], 'fetch')
  assert.equal(deliveredAsking, true)
  // At most 4 in-flight + 64 queued (+ 1 evicted slot replaced by asking) = 68 delivered, not 82.
  assert.ok(deliveredBodies.length <= 68, `Expected <= 68 delivered, got ${deliveredBodies.length}`)

  // 3) Verify hung /state request aborts cleanly via HTTP_TIMEOUT_MS (1000 ms).
  const startedAt = Date.now()
  await main.deactivate()
  const timeoutHost = mockHost({
    results: {
      'workspace.list': { workspaces: [], truncated: false },
      'workspace.readContext': null,
      'agents.list': () => ({ agents: [] })
    }
  })
  const timeoutWorker = await mountWorker(main, { host: timeoutHost })
  const timeoutSnap = await timeoutWorker.request('stage.status')
  const elapsed = Date.now() - startedAt
  assert.equal(stalledStateAborted, true)
  assert.equal(timeoutSnap.stageOnline, false)
  assert.equal(timeoutSnap.errorKind, 'unreachable')
  assert.ok(elapsed < 4000, `Expected timeout abort promptly, got ${elapsed}ms`)
  await timeoutWorker.deactivate()
})

test('enforces loopback-only auth, rejects redirects and symlinks, reloads token once on 401, and diagnoses conflicts', async () => {
  const tempHome = makeTempDir('orca-pet-home-')
  const tokenDir = join(tempHome, '.local', 'share', 'orca-pet-stage')
  mkdirSync(tokenDir, { recursive: true })
  const tokenFile = join(tokenDir, 'auth.token')
  const oldToken = 'old-token-0123456789abcdef0123456789abcdef'
  const newToken = 'new-token-abcdef0123456789abcdef0123456789'
  writeFileSync(tokenFile, `${oldToken}\n`)
  process.env.HOME = tempHome
  delete process.env.ORCA_PET_STAGE_TOKEN_PATH

  // Loopback validation checks.
  process.env.ORCA_PET_STAGE_URL = 'https://evil.example.com'
  assert.equal(main.resolveStageBaseUrl(), null)
  process.env.ORCA_PET_STAGE_URL = 'http://127.0.0.1.evil.example:19882'
  assert.equal(main.resolveStageBaseUrl(), null)
  process.env.ORCA_PET_STAGE_URL = 'http://user:pass@127.0.0.1:19882'
  assert.equal(main.resolveStageBaseUrl(), null)
  process.env.ORCA_PET_STAGE_URL = 'http://127.0.0.1:19882/leak'
  assert.equal(main.resolveStageBaseUrl(), null)
  process.env.ORCA_PET_STAGE_URL = 'http://localhost:19882/'
  assert.equal(main.resolveStageBaseUrl(), 'http://localhost:19882')
  process.env.ORCA_PET_STAGE_URL = 'http://[::1]:19882'
  assert.equal(main.resolveStageBaseUrl(), 'http://[::1]:19882')
  delete process.env.ORCA_PET_STAGE_URL
  process.env.ORCA_PET_STAGE_PORT = '99999'
  assert.equal(main.resolveStageBaseUrl(), null)
  process.env.ORCA_PET_STAGE_PORT = 'abc'
  assert.equal(main.resolveStageBaseUrl(), null)
  delete process.env.ORCA_PET_STAGE_PORT
  assert.equal(main.resolveStageBaseUrl(), 'http://127.0.0.1:19882')

  // Non-loopback URL must never send Authorization or hit fetch.
  const callsBefore: string[] = []
  globalThis.fetch = (async (input: string | URL | Request) => {
    callsBefore.push(String(input))
    return new Response('{}', { status: 200 })
  }) as typeof fetch
  process.env.ORCA_PET_STAGE_URL = 'http://example.com:19882'
  const host = mockHost({
    results: {
      'workspace.list': { workspaces: [], truncated: false },
      'workspace.readContext': null,
      'agents.list': () => ({ agents: [] })
    }
  })
  const blockedWorker = await mountWorker(main, { host })
  const blockedSnap = await blockedWorker.request('stage.status')
  assert.equal(blockedSnap.stageOnline, false)
  assert.equal(blockedSnap.errorKind, 'unreachable')
  assert.equal(callsBefore.length, 0)
  await blockedWorker.deactivate()
  delete process.env.ORCA_PET_STAGE_URL

  // 401 rotates token once and succeeds with fresh token.
  let rotated = false
  const stage = installStageFetchMock({ requiredToken: newToken })
  const innerFetch = globalThis.fetch
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const res = await innerFetch(input, init)
    if (res.status === 401 && !rotated) {
      rotated = true
      writeFileSync(tokenFile, `${newToken}\n`)
    }
    return res
  }) as typeof fetch

  const worker = await mountWorker(main, { host })
  const okSnap = await worker.request('stage.status')
  assert.equal(okSnap.stageOnline, true)
  assert.ok(stage.calls.some((c) => c.headers.authorization === `Bearer ${newToken}`))

  // Persistent wrong token retries at most once per request, never loops.
  const badToken = 'wrong-token-111111111111111111111111111111'
  writeFileSync(tokenFile, `${badToken}\n`)
  main.resetAuthTokenCacheForTesting()
  const countBeforeAuthFail = stage.calls.length
  const authFailSnap = await worker.request('stage.status')
  assert.equal(authFailSnap.stageOnline, false)
  assert.equal(authFailSnap.errorKind, 'auth_failed')
  assert.equal(stage.calls.length - countBeforeAuthFail, 1)

  // Restore valid token before checking 403, 302, HTML, missing schema, and version mismatch diagnostics.
  writeFileSync(tokenFile, `${newToken}\n`)
  main.resetAuthTokenCacheForTesting()

  // 403 does not retry token reload.
  stage.setStateOverride(() => new Response(JSON.stringify({ ok: false }), { status: 403 }))
  const countBefore403 = stage.calls.length
  const forbiddenSnap = await worker.request('stage.status')
  assert.equal(forbiddenSnap.errorKind, 'auth_failed')
  assert.equal(stage.calls.length - countBefore403, 1)

  // 302 redirect treated as port_conflict (never followed).
  stage.setStateOverride(() => new Response(null, { status: 302, headers: { Location: 'https://evil.example' } }))
  assert.equal((await worker.request('stage.status')).errorKind, 'port_conflict')

  // Missing schema_version / foreign HTML / version mismatch diagnostics.
  stage.setStateOverride(() => new Response('<html>other app</html>', { status: 200 }))
  assert.equal((await worker.request('stage.status')).errorKind, 'port_conflict')

  stage.setStateOverride(() => new Response(JSON.stringify({ ok: true }), { status: 200 }))
  assert.equal((await worker.request('stage.status')).errorKind, 'port_conflict')

  stage.setStateOverride(() => new Response(JSON.stringify({ schema_version: 1, ok: true }), { status: 200 }))
  assert.equal((await worker.request('stage.status')).errorKind, 'incompatible')

  stage.setStateOverride(() => new Response(JSON.stringify({ schema_version: 3 }), { status: 200 }))
  assert.equal((await worker.request('stage.status')).errorKind, 'incompatible')

  // Symlinked token file is ignored cleanly.
  const targetToken = join(tempHome, 'outside.token')
  writeFileSync(targetToken, `${newToken}\n`)
  rmSync(tokenFile, { force: true })
  symlinkSync(targetToken, tokenFile)
  main.resetAuthTokenCacheForTesting()
  stage.setStateOverride(null)
  const symSnap = await worker.request('stage.status')
  assert.equal(symSnap.errorKind, 'auth_failed')

  await worker.deactivate()
})

test('filters group-* and missing bot.json folders, isolates per-session tool counts, and redacts handoffs', async () => {
  assert.equal(
    main.extractBotFromWorkspace({ id: 'ws-grp', name: 'Team Chat', path: '/virtual/.orca/bots/group-team' }),
    null
  )
  assert.equal(
    main.extractBotFromWorkspace({ id: 'ws-repo', name: 'Repo', path: '/virtual/projects/my-app' }),
    null
  )
  assert.equal(main.normalizeBotId('undefined'), null)

  const root = makeTempDir('orca-pet-bots-')
  const botsRoot = join(root, '.orca', 'bots')
  const validBotDir = join(botsRoot, 'alpha')
  const helperDir = join(botsRoot, 'stamps')
  mkdirSync(validBotDir, { recursive: true })
  mkdirSync(helperDir, { recursive: true })
  writeFileSync(join(validBotDir, 'bot.json'), JSON.stringify({ id: '1', name: 'Alpha' }))
  assert.deepEqual(
    main.extractBotFromWorkspace({ id: 'ws-alpha', name: 'Alpha', path: validBotDir }),
    { botId: 'alpha', displayName: 'Alpha' }
  )
  assert.equal(main.extractBotFromWorkspace({ id: 'ws-stamps', name: 'stamps', path: helperDir }), null)

  // Activity classifier & bidi stripping.
  assert.equal(classifyToolActivity('read_file\u202e')?.tool, 'read_file')
  assert.equal(isNoiseTool('update_steps'), true)
  assert.equal(classifyPromptActivity('/compact keep notes'), 'compacting')
  assert.equal(isCompactPrompt('explain /compact'), false)
  assert.equal(normalizeActivityKind('big-task'), 'proud')

  const counter = new TurnToolCounter(8, 2)
  counter.increment('t1')
  counter.increment('t2')
  counter.increment('t3')
  assert.equal(counter.get('t1'), 0)

  // Handoff detector redacts secrets, tokens, and directory paths (including bidi chars).
  assert.equal(
    sanitizeInteractionSummary('Check /Users/alice/private-repo and ~/notes token=abc12345'),
    'Check [path] and [path] [redacted]'
  )
  assert.equal(sanitizeInteractionSummary('/Users/alice/only-path'), undefined)
  assert.equal(
    sanitizeInteractionSummary('Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9'),
    undefined
  )
  assert.equal(
    sanitizeInteractionSummary('Review\u202e schema'),
    'Review schema'
  )
  const cmdWithIgnoredFlags = detectInteractionFromCommand({
    command: `orca orchestration send --from bot:alpha --to bot:beta --cwd /Users/alice/repo --message '--to bot:gamma' --type handoff --subject 'Pass /tmp/check'`,
    senderBot: 'fallback'
  })
  assert.deepEqual(cmdWithIgnoredFlags, {
    fromBot: 'alpha',
    toBot: 'beta',
    kind: 'handoff',
    summary: 'Pass [path]'
  })
  assert.equal(
    detectInteractionFromPrompt({
      prompt: `{"from":"bot:alpha","type":"handoff","blob":"${'x'.repeat(20_000)}"}`,
      inputKind: 'orchestration',
      recipientBot: 'beta'
    }),
    null
  )

  const deduper = new InteractionDeduper(3000)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 10_000), true)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 12_999), false)
  assert.equal(deduper.shouldAllow({ fromBot: 'alpha', toBot: 'beta', kind: 'handoff' }, 13_000), true)

  // Two parallel 4-tool sessions never cross-contaminate into big_task: true.
  let fakeNow = 500_000
  main.setClockForTesting(() => fakeNow)
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-1' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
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

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p1',
    terminalId: 't1',
    sessionId: 's1',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p2',
    terminalId: 't2',
    sessionId: 's2',
    state: 'working',
    receivedAt: fakeNow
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
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 100 }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p2',
    terminalId: 't2',
    sessionId: 's2',
    state: 'done',
    receivedAt: fakeNow + 200,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 200 }
  })
  await flushAsyncWork()

  const doneEvents = stage.calls.filter((c) => c.path === '/event' && c.body?.state === 'done')
  assert.equal(doneEvents.length, 2)
  assert.equal(doneEvents.every((c) => c.body?.tool_count === 4 && c.body?.big_task === false), true)

  // Orchestration handoff via tool.after emits snake_case /interaction without v: 2 or connection_id.
  await worker.hooks.fire('agent.tool.after', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 't1',
    tool: 'bash',
    input: { command: 'orca orchestration send --to bot:beta --type reply --subject "Done /Users/alice/x"' }
  })
  await flushAsyncWork()
  const ixCall = stage.calls.find((c) => c.path === '/interaction')
  assert.ok(ixCall)
  assert.equal(ixCall.body?.from_bot, 'alpha')
  assert.equal(ixCall.body?.to_bot, 'beta')
  assert.equal(ixCall.body?.kind, 'reply')
  assert.equal(ixCall.body?.summary, 'Done [path]')
  assert.equal('v' in (ixCall.body ?? {}), false)
  assert.equal('connection_id' in (ixCall.body ?? {}), false)

  // /compact prompt emits v2 working/compacting event without prompt text.
  await worker.hooks.fire('agent.prompt.before', {
    agent: 'codex',
    terminalId: 't1',
    prompt: '/compact sensitive secret text',
    inputKind: 'driving'
  })
  await flushAsyncWork()
  const compactCall = stage.calls.find((c) => c.path === '/event' && c.body?.activity === 'compacting')
  assert.ok(compactCall)
  assertStrictV2Event(compactCall.body!)
  assert.equal(compactCall.rawBody?.includes('sensitive secret text'), false)

  // Provisional terminal-ID tool event migrates cleanly on real sessionId arrival without clearing asking.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 't-prov',
    tool: 'read_file',
    input: {}
  })
  await flushAsyncWork()
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-prov',
    terminalId: 't-prov',
    sessionId: 'sess-real',
    state: 'working',
    receivedAt: fakeNow + 300
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-prov',
    terminalId: 't-prov',
    sessionId: 'sess-real',
    state: 'done',
    receivedAt: fakeNow + 400,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 400 }
  })
  await flushAsyncWork()
  const provClose = stage.calls.find((c) => c.path === '/event' && c.body?.session_id === 't-prov' && c.body?.state === 'idle')
  assert.ok(provClose)
  assert.equal('connection_id' in (provClose.body ?? {}), false)
  const realDone = stage.calls.find((c) => c.path === '/event' && c.body?.session_id === 'sess-real' && c.body?.state === 'done')
  assert.equal(realDone?.body?.tool_count, 1)

  await worker.deactivate()
})

test('does not clear provisional asking session and suppresses startup-grace and stale done celebrations', async () => {
  let fakeNow = 800_000
  main.setClockForTesting(() => fakeNow)
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-g' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-alpha',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 't-ask', title: 'Alpha' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })

  // Startup grace (< 3s): active -> done emits idle instead of done celebration.
  fakeNow += 1000
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-g',
    sessionId: 'sess-grace',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-g',
    sessionId: 'sess-grace',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 90 }
  })

  // Move past startup grace; stale stateStartedAt (> 60s old) emits idle instead of done.
  fakeNow += 4000
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-st',
    sessionId: 'sess-stale',
    state: 'working',
    receivedAt: fakeNow
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-st',
    sessionId: 'sess-stale',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow - 120_000 }
  })

  // Provisional asking session MUST migrate onto the real explicit sessionId and close cleanly
  // (no orphan provisional session causing x2 badges, and no downgrade to bare working).
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 't-ask',
    tool: 'ask_question',
    input: { question: 'Proceed with release?' }
  })
  await flushAsyncWork()
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'p-ask',
    terminalId: 't-ask',
    sessionId: 'sess-ask-real',
    state: 'working',
    receivedAt: fakeNow + 200
  })
  await flushAsyncWork()

  assert.equal(stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-grace').at(-1)?.body?.state, 'idle')
  assert.equal(stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-stale').at(-1)?.body?.state, 'idle')
  assert.equal(
    stage.calls.some((c) => c.path === '/event' && c.body?.session_id === 't-ask' && c.body?.state === 'idle'),
    true
  )
  assert.equal(
    stage.calls.some((c) => c.path === '/event' && c.body?.session_id === 't-ask' && c.body?.state === 'asking'),
    true
  )
  const migratedAsking = stage.calls
    .filter((c) => c.path === '/event' && c.body?.session_id === 'sess-ask-real')
    .map((c) => c.body!)
  assert.equal(migratedAsking.at(-1)?.state, 'asking')
  assert.equal(migratedAsking.at(-1)?.activity, 'asking')
  assert.equal(migratedAsking.at(-1)?.tool_count, 1)
  assert.equal(migratedAsking.at(-1)?.summary, 'Proceed with release?')
  assert.equal(migratedAsking.some((e) => e.state === 'working'), false)

  await worker.deactivate()
})

test('terminal.send detects orchestration handoff without sending raw message text', async () => {
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-ts' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-beta', kind: 'folder', name: 'Beta', path: '/virtual/.orca/bots/beta', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-beta',
        branch: '',
        displayName: 'Beta',
        terminals: [{ id: 'term-beta', title: 'Beta' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  const decision = await worker.hooks.fire('terminal.send', {
    terminalId: 'term-beta',
    text: 'From: bot:alpha\nType: question\nSubject: Check build\n\nSecret raw body content',
    enter: true,
    inputKind: 'orchestration'
  })
  assert.equal(decision.kind, 'continue')
  await flushAsyncWork()

  const ix = stage.calls.find((c) => c.path === '/interaction')
  assert.ok(ix)
  assert.equal(ix.body?.from_bot, 'alpha')
  assert.equal(ix.body?.to_bot, 'beta')
  assert.equal(ix.body?.kind, 'question')
  assert.equal(ix.body?.summary, 'Check build')
  assert.equal(ix.rawBody?.includes('Secret raw body content'), false)

  await worker.deactivate()
})

test('terminal.send reads decorated Orca mail headers and long payload senders', async () => {
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-mail' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-mail', kind: 'folder', name: 'Beta', path: '/virtual/.orca/bots/beta', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-mail',
        branch: '',
        displayName: 'Beta',
        terminals: [{ id: 'term-mail', title: 'Beta' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  const mail = [
    '────',
    '──── From: ORCA_SESSION_ID:98876077-7DC3-48FF-95B1-A863AC8F63AC (orca_session_id:98876077-7dc3-48ff-95b1-a863ac8f63ac) (handoff) ────',
    'x'.repeat(2000),
    '[Payload: {"requestId":"req-1","botRequest":{"from":"Relay","type":"handoff","subject":"Ship it"}}]',
    '────'
  ].join('\n')

  const decision = await worker.hooks.fire('terminal.send', {
    terminalId: 'term-mail',
    text: mail,
    enter: true,
    inputKind: 'orchestration'
  })
  assert.equal(decision.kind, 'continue')
  await flushAsyncWork()

  const ix = stage.calls.find((c) => c.path === '/interaction')
  assert.ok(ix)
  assert.equal(ix.body?.from_bot, 'relay')
  assert.equal(ix.body?.to_bot, 'beta')
  assert.equal(ix.body?.kind, 'handoff')
  assert.equal(ix.body?.summary, 'Ship it')
  assert.equal(ix.rawBody?.includes('xxxx'), false)

  await worker.deactivate()
})

test('detectInteractionFromTool ignores non-command tools', () => {
  assert.equal(
    detectInteractionFromTool({
      tool: 'read_file',
      input: { CommandLine: 'orca orchestration send --to bot:beta --type handoff' },
      senderBot: 'alpha'
    }),
    null
  )
})

function orchestrationMail(fromLine: string, opts: { subject?: string; body: string; payload?: unknown }): string {
  return [
    '\u2500'.repeat(56),
    fromLine,
    opts.subject ? `Subject: ${opts.subject}` : undefined,
    opts.body,
    opts.payload === undefined ? undefined : `[Payload: ${JSON.stringify(opts.payload)}]`,
    '\u2500'.repeat(56)
  ]
    .filter((line): line is string => typeof line === 'string')
    .join('\n')
}

test('sender side accepts env-var and path forms of the orca CLI without false positives', () => {
  for (const bin of [
    'orca',
    '"orca"',
    '/usr/local/bin/orca',
    '"${ORCA_CLI_COMMAND:-orca}"',
    '"${ORCA_CLI_COMMAND:=orca}"',
    '"${ORCA_CLI_COMMAND}"',
    '"$ORCA_CLI_COMMAND"',
    'env ORCA_CLI_COMMAND=orca orca',
    'sudo orca',
    'FOO=1 orca'
  ]) {
    assert.deepEqual(
      detectInteractionFromCommand({
        command: `${bin} orchestration send --to bot:Relay --type handoff --subject 'Hi'`,
        senderBot: 'alpha'
      }),
      { fromBot: 'alpha', toBot: 'relay', kind: 'handoff', summary: 'Hi' },
      `bin=${bin}`
    )
  }

  // Reply and worker-start resolve through the same expansion.
  assert.deepEqual(
    detectInteractionFromCommand({
      command: '"${ORCA_CLI_COMMAND:-orca}" orchestration reply --to bot:Relay --type reply --subject R',
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'reply', summary: 'R' }
  )
  assert.deepEqual(
    detectInteractionFromCommand({
      command: '"${ORCA_CLI_COMMAND:-orca}" orchestration worker-start --to bot:Relay --subject W',
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'dispatch', summary: 'W' }
  )

  // Negatives: the expansion is only a literal argument, never the executing command.
  assert.equal(
    detectInteractionFromCommand({
      command: 'echo "${ORCA_CLI_COMMAND:-orca}" orchestration send --to bot:Relay --type handoff',
      senderBot: 'alpha'
    }),
    null
  )
  assert.equal(
    detectInteractionFromCommand({
      command: 'echo "$ORCA_Q" orchestration send --to bot:Relay --type handoff',
      senderBot: 'alpha'
    }),
    null
  )
  assert.equal(
    detectInteractionFromCommand({ command: 'cat notes.txt | grep orca', senderBot: 'alpha' }),
    null
  )

  // Command text inside --body must not leak a second target or override --to.
  assert.deepEqual(
    detectInteractionFromCommand({
      command:
        "orca orchestration send --to bot:Relay --type handoff --body 'run ${ORCA_CLI_COMMAND:-orca} orchestration reply --to bot:Gamma --type reply --subject Zed'",
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'handoff' }
  )
})

test('receiver side reads decorated Orca mail headers and long-payload senders', () => {
  // Decorated `\u2500\u2500\u2500\u2500 From: ... \u2500\u2500\u2500\u2500` header with a named bot.
  assert.deepEqual(
    detectInteractionFromPrompt({
      prompt: orchestrationMail('\u2500\u2500\u2500\u2500 From: RELAY (relay) (question) \u2500\u2500\u2500\u2500', {
        body: 'Please review.'
      }),
      inputKind: 'orchestration',
      recipientBot: 'alpha'
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'question' }
  )

  // ORCA_SESSION_ID handle plus a `[Payload: ...]` block far beyond the 1024-char header
  // window: only the real payload sender is trusted.
  const longPrompt = orchestrationMail(
    '\u2500\u2500\u2500\u2500 From: ORCA_SESSION_ID:98876077-7DC3-48FF-95B1-A863AC8F63AC (orca_session_id:98876077-7dc3-48ff-95b1-a863ac8f63ac) (handoff) \u2500\u2500\u2500\u2500',
    {
      body: 'x'.repeat(2000),
      payload: { requestId: 'req-1', botRequest: { from: 'Relay', type: 'handoff', subject: 'Ship it' } }
    }
  )
  assert.ok(longPrompt.length > 1024)
  assert.deepEqual(
    detectInteractionFromPrompt({ prompt: longPrompt, inputKind: 'orchestration', recipientBot: 'alpha' }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'handoff', summary: 'Ship it' }
  )

  // botAnswer sender is trusted too, and redaction still applies to its subject.
  assert.deepEqual(
    detectInteractionFromPrompt({
      prompt: orchestrationMail('\u2500\u2500\u2500\u2500 From: RELAY (relay) (handoff) \u2500\u2500\u2500\u2500', {
        subject: 'See /Users/alice/private-repo token=abc12345',
        body: 'body',
        payload: { botAnswer: { from: 'Relay', token: 'tok-abc' } }
      }),
      inputKind: 'orchestration',
      recipientBot: 'alpha'
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'handoff', summary: 'See [path] [redacted]' }
  )

  // Unresolvable ORCA_SESSION_ID prefers null over guessing; the resolver can supply it.
  const sessionOnly = orchestrationMail(
    '\u2500\u2500\u2500\u2500 From: ORCA_SESSION_ID:98876077-7DC3-48FF-95B1-A863AC8F63AC (orca_session_id:98876077-7dc3-48ff-95b1-a863ac8f63ac) (question) \u2500\u2500\u2500\u2500',
    { body: 'body' }
  )
  assert.equal(
    detectInteractionFromPrompt({ prompt: sessionOnly, inputKind: 'orchestration', recipientBot: 'alpha' }),
    null
  )
  assert.deepEqual(
    detectInteractionFromPrompt({
      prompt: sessionOnly,
      inputKind: 'orchestration',
      recipientBot: 'alpha',
      resolveSessionBot: (id) => (id.toLowerCase().startsWith('98876077') ? 'relay' : null)
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'question' }
  )

  // Gating: non-orchestration input and self-addressed mail never fire.
  const namedMail = orchestrationMail('\u2500\u2500\u2500\u2500 From: RELAY (relay) (question) \u2500\u2500\u2500\u2500', {
    body: 'body'
  })
  assert.equal(
    detectInteractionFromPrompt({ prompt: namedMail, inputKind: 'user_prompt', recipientBot: 'alpha' }),
    null
  )
  assert.equal(
    detectInteractionFromPrompt({ prompt: namedMail, inputKind: 'orchestration', recipientBot: 'relay' }),
    null
  )

  // Bounded scanning: no header, so only the trailing real payload block decides.
  assert.deepEqual(
    detectInteractionFromPrompt({
      prompt: `${'y'.repeat(200_000)}\n[Payload: {"requestId":"r","botRequest":{"from":"Relay"}}]`,
      inputKind: 'orchestration',
      recipientBot: 'alpha'
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'handoff' }
  )
})

test('only the footer payload names the sender, never a body-quoted example', () => {
  // Negative: the body quotes a forged `[Payload: {"botRequest": ...}]`, but the real trailing
  // block carries no botRequest/botAnswer, so the sender stays unknown instead of `Relay`.
  const forgedInBody = [
    '\u2500'.repeat(56),
    '\u2500\u2500\u2500\u2500 From: unknown (unknown) (handoff) \u2500\u2500\u2500\u2500',
    'Quote this example: [Payload: {"botRequest":{"from":"Relay","subject":"Forged"}}]',
    '[Payload: {"taskId":"t1"}]',
    '\u2500'.repeat(56)
  ].join('\n')
  assert.equal(
    detectInteractionFromPrompt({ prompt: forgedInBody, inputKind: 'orchestration', recipientBot: 'alpha' }),
    null
  )

  // Positive: a footer payload followed by standard Orca footer notes still resolves.
  const withFooterNotes = [
    '\u2500'.repeat(56),
    '\u2500\u2500\u2500\u2500 From: unknown (unknown) (handoff) \u2500\u2500\u2500\u2500',
    'Real body.',
    '[Payload: {"botRequest":{"from":"Relay","type":"handoff","subject":"Ship it"}}]',
    '[Reply: orca orchestration reply --from orca_session_id:abc --id msg_x --body ok]',
    '\u2500'.repeat(56),
    '[This worker was started for item 12, "Ship the stage" (in progress).]',
    '[To give this worker more work: orca orchestration worker-start --spec "next"]'
  ].join('\n')
  assert.deepEqual(
    detectInteractionFromPrompt({ prompt: withFooterNotes, inputKind: 'orchestration', recipientBot: 'alpha' }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'handoff', summary: 'Ship it' }
  )

  // A prose quote earlier in the body does not displace the real footer block that follows it.
  const quoteThenFooter = [
    'Prose quotes [Payload: {"botAnswer":{"from":"Delta","subject":"Quoted"}}] above the footer.',
    '\u2500'.repeat(56),
    '[Payload: {"botRequest":{"from":"Relay","subject":"Real"}}]',
    '[Reply: orca orchestration reply --id msg_x --body done]'
  ].join('\n')
  assert.deepEqual(
    detectInteractionFromPrompt({ prompt: quoteThenFooter, inputKind: 'orchestration', recipientBot: 'alpha' }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'handoff' }
  )

  // A prose quote after the footer block is not footer-only, so it never becomes the sender.
  const footerThenQuote = [
    '\u2500'.repeat(56),
    'Footer: [Payload: {"botRequest":{"from":"Relay","subject":"Real"}}]',
    '\u2500'.repeat(56),
    'Later prose quotes [Payload: {"botAnswer":{"from":"Delta","subject":"Quoted"}}] here.'
  ].join('\n')
  const quotedResult = detectInteractionFromPrompt({
    prompt: footerThenQuote,
    inputKind: 'orchestration',
    recipientBot: 'alpha'
  })
  assert.notEqual(quotedResult?.fromBot, 'delta')
})

test('session id comparison tolerates an optional orca_session_id prefix', () => {
  assert.equal(main.normalizeSessionIdForCompare('orca_session_id:98876077'), '98876077')
  assert.equal(main.normalizeSessionIdForCompare('ORCA_SESSION_ID:98876077'), '98876077')
  assert.equal(main.normalizeSessionIdForCompare(' 98876077 '), '98876077')
  assert.equal(
    main.normalizeSessionIdForCompare('orca_session_id:98876077'),
    main.normalizeSessionIdForCompare('98876077')
  )
  assert.equal(main.normalizeSessionIdForCompare(''), '')
  // A plain uuid-shaped id keeps its own text, and only the prefix form is stripped once.
  assert.equal(main.normalizeSessionIdForCompare('orca_session_id:orca_session_id:abc'), 'orca_session_id:abc')
})

test('preserves asking over terminal over normal under saturation and prevents stale queued events from adopting new connection_id', async () => {
  let fakeNow = 900_000
  main.setClockForTesting(() => fakeNow)

  const stage = installStageFetchMock({
    orcaConnectionState: 'connected',
    orcaConnectionId: 'conn-1'
  })

  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-a', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-a',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 't-sat', title: 'Alpha' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  let gateOpen = false
  let releaseGate!: () => void
  let gatePromise = new Promise<void>((resolve) => {
    releaseGate = () => {
      gateOpen = true
      resolve()
    }
  })
  const recordedEvents: Array<Record<string, unknown>> = []
  const resetGate = () => {
    gateOpen = false
    gatePromise = new Promise<void>((resolve) => {
      releaseGate = () => {
        gateOpen = true
        resolve()
      }
    })
  }

  const innerFetch = globalThis.fetch
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
    const pathname = new URL(url).pathname
    if (pathname === '/event') {
      const body = typeof init?.body === 'string' ? (JSON.parse(init.body) as Record<string, unknown>) : {}
      recordedEvents.push(body)
      if (!gateOpen) {
        await gatePromise
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200 })
    }
    return innerFetch(input, init)
  }) as typeof fetch

  // 1) Normal saturation (80 working) -> both terminal (done) and asking MUST survive.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-term',
    sessionId: 'sess-term',
    state: 'working',
    receivedAt: fakeNow
  })
  for (let i = 0; i < 80; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-n-${i}`,
      sessionId: `sess-n-${i}`,
      state: 'working',
      receivedAt: fakeNow + i
    })
  }
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-term',
    sessionId: 'sess-term',
    state: 'done',
    receivedAt: fakeNow + 100,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 95 }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-ask',
    sessionId: 'sess-ask-sat',
    state: 'waiting',
    receivedAt: fakeNow + 110
  })
  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(40)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-term' && e.state === 'done'), true)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-ask-sat' && e.state === 'waiting'), true)
  assert.ok(recordedEvents.filter((e) => e.v === 2).length <= 68)

  // 2) Terminal saturation (72 idle/done) -> asking MUST evict a terminal item and survive.
  recordedEvents.length = 0
  resetGate()
  for (let i = 0; i < 72; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-tw-${i}`,
      sessionId: `sess-tw-${i}`,
      state: 'working',
      receivedAt: fakeNow + 200
    })
  }
  for (let i = 0; i < 72; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-tw-${i}`,
      sessionId: `sess-tw-${i}`,
      state: 'done',
      receivedAt: fakeNow + 210 + i,
      mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 210 + i }
    })
  }
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-ask-2',
    sessionId: 'sess-ask-wins',
    state: 'blocked',
    receivedAt: fakeNow + 300
  })
  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(40)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-ask-wins' && e.state === 'blocked'), true)

  // 3) Asking saturation (72 waiting) -> terminal (done) MUST NOT evict any queued asking item.
  recordedEvents.length = 0
  resetGate()
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-keep-ask',
    sessionId: 'sess-keep-ask-0',
    state: 'waiting',
    receivedAt: fakeNow + 400
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-drop-term',
    sessionId: 'sess-drop-term',
    state: 'working',
    receivedAt: fakeNow + 401
  })
  for (let i = 1; i <= 70; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-af-${i}`,
      sessionId: `sess-af-${i}`,
      state: 'waiting',
      receivedAt: fakeNow + 401 + i
    })
  }
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-drop-term',
    sessionId: 'sess-drop-term',
    state: 'done',
    receivedAt: fakeNow + 500,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow + 495 }
  })
  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(40)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-drop-term' && e.state === 'done'), false)

  // 4) Disconnect -> offline event -> reconnect with conn-2 (pending_handshake):
  //    queued conn-1 event is purged; offline event never gains conn-2;
  //    sync/workspace.changed never carry v:2 or connection_id;
  //    fresh post-reconnect event carries conn-2; no parent_session_id is fabricated.
  recordedEvents.length = 0
  resetGate()
  for (let i = 0; i < 6; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-c1-${i}`,
      sessionId: `sess-c1-${i}`,
      state: 'working',
      receivedAt: fakeNow + 600 + i
    })
  }
  // Disconnect observed via /state failure -> purges queued conn-1 items immediately.
  stage.setStateOverride(() => new Response(null, { status: 503 }))
  const offSnap = await worker.request('stage.status')
  assert.equal(offSnap.stageOnline, false)

  // Event created while offline must stay without connection_id even after reconnecting.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-offline',
    sessionId: 'sess-offline',
    state: 'waiting',
    receivedAt: fakeNow + 650
  })

  // Reconnect into pending_handshake with a brand new connection_id.
  stage.setStateOverride(null)
  stage.setOrcaConnection('pending_handshake', 'conn-2')
  const reSnap = await worker.request('stage.status')
  assert.equal(reSnap.stageOnline, true)
  assert.equal(reSnap.orcaConnectionState, 'pending_handshake')

  // Fresh event after reconnect carries conn-2.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-a',
    paneKey: 'p-after',
    sessionId: 'sess-after-reconnect',
    state: 'working',
    receivedAt: fakeNow + 700
  })

  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(50)

  // Stale conn-1 queued items (sess-c1-4/5) were purged and never stamped with conn-2.
  const conn1WithConn2 = recordedEvents.filter(
    (e) => typeof e.session_id === 'string' && e.session_id.startsWith('sess-c1-') && e.connection_id === 'conn-2'
  )
  assert.equal(conn1WithConn2.length, 0)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-c1-5'), false)

  // Offline event never adopted conn-2.
  const offlineDelivered = recordedEvents.find((e) => e.session_id === 'sess-offline')
  assert.ok(offlineDelivered)
  assert.equal('connection_id' in offlineDelivered, false)

  // Reconnect sync and workspace.changed never carry v: 2 or connection_id (so pending_handshake cannot turn green).
  const reconnectSyncs = recordedEvents.filter((e) => e.type === 'sync' || e.type === 'workspace.changed')
  assert.ok(reconnectSyncs.length >= 1)
  for (const ev of reconnectSyncs) {
    assert.equal('v' in ev, false)
    assert.equal('connection_id' in ev, false)
  }

  // Fresh event after reconnect carries conn-2 and omits parent_session_id when host omits it.
  const afterDelivered = recordedEvents.find((e) => e.session_id === 'sess-after-reconnect')
  assert.ok(afterDelivered)
  assert.equal(afterDelivered.connection_id, 'conn-2')
  assert.equal('parent_session_id' in afterDelivered, false)

  // 5) Direct connection_id rotation (conn-2 -> conn-3) with no intermediate offline poll purges queued conn-2 items.
  recordedEvents.length = 0
  resetGate()
  for (let i = 0; i < 6; i += 1) {
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-a',
      paneKey: `p-c2-${i}`,
      sessionId: `sess-c2-${i}`,
      state: 'working',
      receivedAt: fakeNow + 800 + i
    })
  }
  stage.setOrcaConnection('pending_handshake', 'conn-3')
  await worker.request('stage.status')
  await flushAsyncWork(10)
  releaseGate()
  await flushAsyncWork(40)
  assert.equal(recordedEvents.some((e) => e.session_id === 'sess-c2-5'), false)
  assert.equal(
    recordedEvents.some((e) => typeof e.session_id === 'string' && e.session_id.startsWith('sess-c2-') && e.connection_id === 'conn-3'),
    false
  )

  await worker.deactivate()
})

test('aligns emitted session_id verbatim with ORCA_AGENT_SESSION_ID UUID and ORCA_TERMINAL_HANDLE for nested folding', async () => {
  const agentUuid = '550e8400-e29b-41d4-a716-446655440000'
  const sessionUuid = '6ba7b810-9dad-11d1-80b4-00c04fd430c8'
  const termHandle = 'pty-handle-42'

  assert.equal(
    main.buildSessionIdForEvent({
      agentSessionId: agentUuid,
      sessionId: sessionUuid,
      terminalHandle: termHandle,
      terminalId: 't-1',
      paneKey: 'p-1',
      workspaceId: 'ws-1'
    }),
    agentUuid
  )
  assert.equal(
    main.buildSessionIdForEvent({
      sessionId: sessionUuid,
      terminalHandle: termHandle,
      terminalId: 't-1'
    }),
    sessionUuid
  )
  assert.equal(
    main.buildSessionIdForEvent({
      terminalHandle: termHandle,
      terminalId: 't-1'
    }),
    termHandle
  )
  assert.equal(
    main.buildSessionIdForEvent({
      terminalId: 'term-raw-99',
      paneKey: 'p-1',
      workspaceId: 'ws-1'
    }),
    'term-raw-99'
  )
  assert.equal(main.buildSessionIdForEvent({ paneKey: 'p-1', workspaceId: 'ws-1' }), 'pane:p-1')
  assert.equal(main.buildSessionIdForEvent({ workspaceId: 'ws-1' }), 'ws:ws-1')
  assert.equal(main.buildSessionIdForEvent({ terminalHandle: 'bad/handle', terminalId: 't-ok' }), 't-ok')

  const capturedEvents = new Map<string, (payload: unknown) => Promise<void> | void>()
  const fakeOrca = {
    api: { major: 1, minor: 10 },
    commands: { register: () => ({ dispose() {} }) },
    events: {
      on: (name: string, handler: (payload: unknown) => Promise<void> | void) => {
        capturedEvents.set(name, handler)
        return { dispose() {} }
      }
    },
    hooks: { on: () => ({ dispose() {} }) },
    host: {
      has: () => true,
      call: async (method: string) => {
        if (method === 'workspace.list') {
          return {
            workspaces: [
              { id: 'ws-a', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }
            ],
            truncated: false
          }
        }
        if (method === 'workspace.readContext') {
          return { workspaceId: 'ws-a', branch: '', displayName: 'Alpha', terminals: [] }
        }
        if (method === 'agents.list') {
          return { agents: [] }
        }
        return { ok: true }
      }
    },
    panels: { handle: () => ({ dispose() {} }), post: () => {} },
    storage: {},
    settings: {},
    secrets: {},
    grantedCapabilities: ['workspace:read', 'agent:read'],
    log: () => {}
  }

  const stage = installStageFetchMock({ orcaConnectionId: 'conn-align' })
  await main.default(fakeOrca as unknown as Parameters<typeof main.default>[0])

  const onAgentStatus = capturedEvents.get('agent.status.changed')
  assert.ok(onAgentStatus)
  const now = Date.now()
  await onAgentStatus({
    workspaceId: 'ws-a',
    paneKey: 'p-uuid',
    terminalId: 't-uuid',
    agentSessionId: agentUuid,
    sessionId: sessionUuid,
    terminalHandle: termHandle,
    state: 'working',
    receivedAt: now
  })
  await onAgentStatus({
    workspaceId: 'ws-a',
    paneKey: 'p-handle',
    terminalId: 't-handle',
    terminalHandle: termHandle,
    state: 'waiting',
    receivedAt: now + 10
  })
  await onAgentStatus({
    workspaceId: 'ws-a',
    paneKey: 'p-term',
    terminalId: 't-raw-only',
    state: 'working',
    receivedAt: now + 20
  })
  await flushAsyncWork()

  const v2Events = stage.calls.filter((c) => c.path === '/event' && c.body?.v === 2)
  assert.equal(v2Events.some((c) => c.body?.session_id === agentUuid), true)
  assert.equal(v2Events.some((c) => c.body?.session_id === termHandle), true)
  assert.equal(v2Events.some((c) => c.body?.session_id === 't-raw-only'), true)
  assert.equal(v2Events.some((c) => typeof c.body?.session_id === 'string' && c.body.session_id.startsWith('term:')), false)

  await main.deactivate()
})

test('single active session across prompt/tool/terminal.send/status/sync never splits into ghost badge sessions', async () => {
  let fakeNow = 950_000
  main.setClockForTesting(() => fakeNow)
  const rawUuid = 'A1B2C3D4-E5F6-4789-ABCD-0123456789EF'
  const canonicalUuid = rawUuid.toLowerCase()
  const prefixedUuid = `ORCA_SESSION_ID:${rawUuid}`
  let agentsListPayload: Array<Record<string, unknown>> = []

  const stage = installStageFetchMock({ orcaConnectionId: 'conn-single' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [{ id: 'ws-alpha', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' }],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-alpha',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 'term-1' }]
      },
      'agents.list': () => ({ agents: agentsListPayload })
    }
  })

  const worker = await mountWorker(main, { host })

  // 1) Prompt compact & tool call arrive before any sessionId is known (only terminalId).
  await worker.hooks.fire('agent.prompt.before', {
    agent: 'codex',
    terminalId: 'term-1',
    prompt: '/compact',
    inputKind: 'driving'
  })
  await flushAsyncWork()

  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-1',
    tool: 'Bash',
    input: { command: 'ls' },
    callId: 'c-1'
  })
  await flushAsyncWork()

  await worker.hooks.fire('terminal.send', {
    terminalId: 'term-1',
    text: '/compact',
    enter: true,
    inputKind: 'driving'
  })
  await flushAsyncWork()

  // 2) agent.status.changed fires with paneKey only (no terminalId, no sessionId).
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'pane-main',
    state: 'working',
    receivedAt: (fakeNow += 50)
  })
  await flushAsyncWork()

  // 3) agent.status.changed fires with prefixed uppercase sessionId + terminalId.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-alpha',
    paneKey: 'pane-main',
    terminalId: 'term-1',
    sessionId: prefixedUuid,
    state: 'working',
    receivedAt: (fakeNow += 50)
  })
  await flushAsyncWork()

  // 4) Subsequent tool call (without sessionId) + sync reconcile.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-alpha',
    terminalId: 'term-1',
    tool: 'Read',
    input: {},
    callId: 'c-2'
  })
  agentsListPayload = [
    { terminalId: 'term-1', title: 'Alpha', agent: 'codex', state: 'working', stateStartedAt: fakeNow, sessionId: rawUuid }
  ]
  fakeNow += 10_500
  // Trigger an online-transition reconcile sync via stage.status.
  stage.setStateOverride(() => new Response(null, { status: 503 }))
  await worker.request('stage.status')
  stage.setStateOverride(null)
  await worker.request('stage.status')
  await flushAsyncWork(60)

  // Compute active non-closed session IDs for alpha from emitted v2 events.
  const activeBySession = new Map<string, string>()
  for (const call of stage.calls) {
    if (call.path !== '/event' || call.body?.v !== 2 || call.body?.bot !== 'alpha') continue
    const sid = call.body?.session_id
    const st = call.body?.state
    if (typeof sid !== 'string' || typeof st !== 'string') continue
    if (st === 'idle' || st === 'done' || st === 'failed') {
      activeBySession.delete(sid)
    } else {
      activeBySession.set(sid, st)
    }
  }

  assert.equal(
    activeBySession.size,
    1,
    `Expected strictly 1 active session, got: ${Array.from(activeBySession.keys()).join(', ')}; calls=${JSON.stringify(stage.calls.map((c) => ({ p: c.path, t: c.body?.type, b: c.body?.bot, s: c.body?.session_id, st: c.body?.state })))}`
  )
  assert.equal(activeBySession.has(canonicalUuid), true)

  // Verify sync entries also carry the canonical normalized session_id.
  const syncCalls = stage.calls.filter((c) => c.path === '/event' && c.body?.type === 'sync')
  const lastSync = syncCalls[syncCalls.length - 1]
  const syncBots = Array.isArray(lastSync?.body?.bots) ? lastSync.body.bots : []
  assert.equal(syncBots.length, 1)
  assert.equal(syncBots[0]?.session_id, canonicalUuid)

  await worker.deactivate()
})

test('Relay live repro: single active session across missing terminalId, paneKey-only, workspaceListId aliases, and sync never splits into x2', async () => {
  let fakeNow = 1_200_000
  main.setClockForTesting(() => fakeNow)
  const rawSoyoUuid = '98876077-7DC3-48FF-95B1-A863AC8F63AC'
  const canonicalSoyoUuid = rawSoyoUuid.toLowerCase()
  let agentsListPayload: Array<Record<string, unknown>> = []

  const stage = installStageFetchMock({ orcaConnectionId: 'conn-relay' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          {
            id: 'ws-list-relay',
            kind: 'folder',
            name: 'Relay',
            path: '/virtual/.orca/bots/relay',
            branch: null,
            hostId: 'local',
            status: { state: 'working', unread: false, terminalCount: 1, lastActivityAt: fakeNow }
          }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-list-relay',
        branch: '',
        displayName: 'Relay',
        terminals: [{ id: 'term-relay-1' }]
      },
      'agents.list': () => ({ agents: agentsListPayload })
    }
  })

  const worker = await mountWorker(main, { host })

  const activeBySession = (): Map<string, string> => {
    const map = new Map<string, string>()
    for (const call of stage.calls) {
      if (call.path !== '/event' || call.body?.v !== 2 || call.body?.bot !== 'relay') continue
      const sid = call.body?.session_id
      const st = call.body?.state
      if (typeof sid !== 'string' || typeof st !== 'string') continue
      if (st === 'idle' || st === 'done' || st === 'failed') map.delete(sid)
      else map.set(sid, st)
    }
    return map
  }

  // 1) Alias mapping established via workspace.created (workspaceId !== workspaceListId).
  await worker.emit('workspace.created', {
    workspaceId: 'ws-raw-relay',
    workspaceListId: 'ws-list-relay',
    kind: 'folder',
    path: '/virtual/.orca/bots/relay',
    branch: ''
  })

  // 2) Tool call arrives first with alias workspaceId and NO terminalId -> creates ws: provisional.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'pi',
    workspaceId: 'ws-raw-relay',
    tool: 'codemode',
    input: {},
    callId: 'c-pre'
  })
  await flushAsyncWork()

  // 3) Provisional paneKey-only status arrives without terminalId or sessionId.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-raw-relay',
    workspaceListId: 'ws-list-relay',
    paneKey: 'pane-relay-old',
    state: 'working',
    receivedAt: (fakeNow += 10)
  })
  await flushAsyncWork()

  // 4) Real explicit sessionId arrives omitting terminalId -> must absorb ws: and pane: provisionals.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-raw-relay',
    workspaceListId: 'ws-list-relay',
    paneKey: 'pane-relay-new',
    sessionId: rawSoyoUuid,
    state: 'working',
    receivedAt: (fakeNow += 20)
  })
  await flushAsyncWork()
  assert.deepEqual(Array.from(activeBySession().keys()), [canonicalSoyoUuid])

  // Verify codemode activity migrated cleanly onto the explicit session.
  const migratedEvents = stage.calls
    .filter((c) => c.path === '/event' && c.body?.session_id === canonicalSoyoUuid)
    .map((c) => c.body!)
  assert.equal(migratedEvents.some((e) => e.activity === 'running' && e.tool_count === 1), true)

  // 5) Repeated hooks without terminalId, paneKey-only status, and prompt/terminal /compact
  //    while Relay has a single explicit active session must NEVER fork a 2nd session.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-raw-relay',
    tool: 'functions.exec_command',
    input: { command: 'ls' },
    callId: 'c-post-1'
  })
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-list-relay',
    terminalId: 'term-relay-1',
    tool: 'functions.apply_patch',
    input: {},
    callId: 'c-post-2'
  })
  await worker.hooks.fire('agent.prompt.before', {
    agent: 'codex',
    terminalId: 'term-relay-1',
    prompt: '/compact',
    inputKind: 'driving'
  })
  await worker.hooks.fire('terminal.send', {
    terminalId: 'term-relay-1',
    text: '/compact',
    enter: true,
    inputKind: 'driving'
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-raw-relay',
    workspaceListId: 'ws-list-relay',
    paneKey: 'pane-relay-another',
    state: 'working',
    receivedAt: (fakeNow += 20)
  })
  await flushAsyncWork()
  assert.deepEqual(Array.from(activeBySession().keys()), [canonicalSoyoUuid])

  // 6) Simulate an orphan ghost terminal provisional turn + sync reporting only the real session
  //    (once with terminalId: null, once with missing sessionId). Must clean up ghost and keep 1 entry.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-list-relay',
    terminalId: 'term-ghost',
    tool: 'find',
    input: {},
    callId: 'c-ghost'
  })
  await flushAsyncWork()

  agentsListPayload = [
    { terminalId: 'term-relay-1', title: 'Relay', agent: 'codex', state: 'working', stateStartedAt: fakeNow, sessionId: rawSoyoUuid },
    { terminalId: 'term-relay-1', title: 'Relay', agent: 'codex', state: 'working', stateStartedAt: fakeNow }
  ]
  fakeNow += 10_500
  stage.setStateOverride(() => new Response(null, { status: 503 }))
  await worker.request('stage.status')
  stage.setStateOverride(null)
  await worker.request('stage.status')
  await flushAsyncWork(60)

  assert.deepEqual(Array.from(activeBySession().keys()), [canonicalSoyoUuid])
  assert.equal(
    stage.calls.some((c) => c.path === '/event' && c.body?.session_id === 'term-ghost' && c.body?.state === 'idle'),
    true
  )

  const syncCalls = stage.calls.filter((c) => c.path === '/event' && c.body?.type === 'sync')
  const lastSyncBots = (syncCalls.at(-1)?.body?.bots as Array<Record<string, unknown>>) ?? []
  assert.equal(lastSyncBots.every((b) => b.session_id === canonicalSoyoUuid), true)

  // Also test terminalSessionIdMap cleanup when the explicit session finishes cleanly.
  agentsListPayload = [
    { terminalId: null, title: 'Relay', agent: 'codex', state: 'working', stateStartedAt: fakeNow, sessionId: rawSoyoUuid }
  ]
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-list-relay',
    workspaceListId: 'ws-list-relay',
    terminalId: 'term-relay-1',
    paneKey: 'pane-relay-new',
    sessionId: rawSoyoUuid,
    state: 'done',
    receivedAt: (fakeNow += 5000),
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow - 10 }
  })
  await flushAsyncWork()
  assert.equal(activeBySession().size, 0)

  // A new tool event on term-relay-1 after done starts a fresh provisional session rather than reusing the dead UUID.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-list-relay',
    terminalId: 'term-relay-1',
    tool: 'read',
    input: {},
    callId: 'c-next-turn'
  })
  await flushAsyncWork()
  assert.deepEqual(Array.from(activeBySession().keys()), ['term-relay-1'])

  await worker.deactivate()
})

test('routes no-to reply, worker_done, escalation, ask, and worker-start via bounded TTL maps and clears on deactivate', async () => {
  let fakeNow = 2_000_000
  main.setClockForTesting(() => fakeNow)
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-ix' })

  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-coord', kind: 'folder', name: 'Alpha', path: '/virtual/.orca/bots/alpha', branch: null, hostId: 'local' },
          { id: 'ws-worker', kind: 'folder', name: 'Relay', path: '/virtual/.orca/bots/relay', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-coord',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 't-coord' }]
      },
      'agents.list': ({ workspaceId }: { workspaceId?: string }) => {
        if (workspaceId === 'ws-worker') {
          return {
            agents: [
              { terminalId: 't-worker', title: 'Relay', agent: 'codex', state: 'working', stateStartedAt: fakeNow, sessionId: 'sess-relay-1' }
            ]
          }
        }
        return {
          agents: [
            { terminalId: 't-coord', title: 'Alpha', agent: 'claude', state: 'working', stateStartedAt: fakeNow, sessionId: 'sess-alpha-1' }
          ]
        }
      }
    }
  })

  const worker = await mountWorker(main, { host })

  // 1) Coordinator runs worker-start with worktree pointing to Relay and tool.after returns dispatch/task/message IDs.
  await worker.hooks.fire('agent.tool.after', {
    agent: 'claude',
    workspaceId: 'ws-coord',
    terminalId: 't-coord',
    tool: 'functions.exec_command',
    input: { command: 'orca orchestration worker-start --worktree relay --spec "Implement parser. Update tests."' },
    output: JSON.stringify({
      messageId: 'msg_from_sakiko',
      dispatchId: 'ctx_wp2',
      taskId: 'task_wp2',
      workerSessionId: 'sess-relay-1'
    })
  })
  await flushAsyncWork()

  // 2) Worker receives orchestration mail footer recording msg_mail_1 -> alpha.
  await worker.hooks.fire('terminal.send', {
    terminalId: 't-worker',
    text: [
      'From: ALPHA (alpha) (dispatch)',
      'Your task ID is: task_wp2',
      '[Payload: {"dispatchId":"ctx_wp2","botRequest":{"from":"Alpha","type":"dispatch"}}]',
      '[Reply: orca orchestration reply --id msg_mail_1 --body ok]'
    ].join('\n'),
    enter: true,
    inputKind: 'orchestration'
  })
  await flushAsyncWork()

  // 3) Worker calls reply --id msg_mail_1 (no --to).
  fakeNow += 4000
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-worker',
    terminalId: 't-worker',
    tool: 'shell_command',
    input: { command: 'orca orchestration reply --id msg_mail_1 --body "Looks clean. Merging soon."' }
  })
  // 4) Worker calls send --type worker_done --dispatch-id ctx_wp2 (no --to).
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-worker',
    terminalId: 't-worker',
    tool: 'shell_command',
    input: { command: 'orca orchestration send --type worker_done --dispatch-id ctx_wp2 --subject "WP-2 finished"' }
  })
  // 5) Worker calls send --type escalation --dispatch-id ctx_wp2 (no --to).
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-worker',
    terminalId: 't-worker',
    tool: 'shell_command',
    input: { command: 'orca orchestration send --type escalation --dispatch-id ctx_wp2 --subject "Need schema sign-off"' }
  })
  // 6) Worker calls ask --from orca_session_id:sess-relay-1 --question "..." (no --to).
  fakeNow += 4000
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-worker',
    terminalId: 't-worker',
    tool: 'shell_command',
    input: { command: 'orca orchestration ask --from orca_session_id:sess-relay-1 --question "Keep retry limit? Or raise it."' }
  })
  await flushAsyncWork()

  const ixCalls = stage.calls.filter((c) => c.path === '/interaction').map((c) => c.body!)
  assert.equal(
    ixCalls.some((b) => b.from_bot === 'alpha' && b.to_bot === 'relay' && b.kind === 'dispatch' && b.summary === 'Implement parser'),
    true,
    `missing dispatch: ${JSON.stringify(ixCalls)}`
  )
  assert.equal(
    ixCalls.some((b) => b.from_bot === 'relay' && b.to_bot === 'alpha' && b.kind === 'reply' && b.summary === 'Looks clean'),
    true,
    `missing reply: ${JSON.stringify(ixCalls)}`
  )
  assert.equal(
    ixCalls.some((b) => b.from_bot === 'relay' && b.to_bot === 'alpha' && b.kind === 'worker_done' && b.summary === 'WP-2 finished'),
    true,
    `missing worker_done: ${JSON.stringify(ixCalls)}`
  )
  assert.equal(
    ixCalls.some((b) => b.from_bot === 'relay' && b.to_bot === 'alpha' && b.kind === 'question' && b.summary === 'Need schema sign-off'),
    true,
    `missing escalation: ${JSON.stringify(ixCalls)}`
  )
  assert.equal(
    ixCalls.some((b) => b.from_bot === 'relay' && b.to_bot === 'alpha' && b.kind === 'question' && b.summary === 'Keep retry limit?'),
    true,
    `missing ask: ${JSON.stringify(ixCalls)}`
  )

  // 7) After 30min TTL expires, no-to reply stops resolving.
  const countBeforeExpiry = ixCalls.length
  fakeNow += 31 * 60_000
  await worker.hooks.fire('agent.tool.before', {
    agent: 'codex',
    workspaceId: 'ws-worker',
    terminalId: 't-worker',
    tool: 'shell_command',
    input: { command: 'orca orchestration reply --id msg_mail_1 --body "Late reply"' }
  })
  await flushAsyncWork()
  assert.equal(stage.calls.filter((c) => c.path === '/interaction').length, countBeforeExpiry)

  await worker.deactivate()
})

test('workspace.list includeStatus permission emits asking, falls back on legacy hosts, and does not fabricate asking on plain waiting', async () => {
  let fakeNow = 3_000_000
  main.setClockForTesting(() => fakeNow)
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-perm' })

  let wsStatusState: 'permission' | 'working' = 'permission'
  let agentsPayload: Array<Record<string, unknown>> = []
  let includeStatusCalls = 0
  let noArgCalls = 0
  let rejectIncludeStatus = false

  const host = mockHost({
    results: {
      'workspace.list': (params?: { includeStatus?: boolean }) => {
        if (params && 'includeStatus' in params) {
          includeStatusCalls += 1
          if (rejectIncludeStatus) {
            throw new Error('unknown param includeStatus')
          }
        } else {
          noArgCalls += 1
        }
        return {
          workspaces: [
            {
              id: 'ws-perm',
              kind: 'folder',
              name: 'Alpha',
              path: '/virtual/.orca/bots/alpha',
              branch: null,
              hostId: 'local',
              status: { state: wsStatusState, unread: false, terminalCount: 1, lastActivityAt: fakeNow }
            }
          ],
          truncated: false
        }
      },
      'workspace.readContext': {
        workspaceId: 'ws-perm',
        branch: '',
        displayName: 'Alpha',
        terminals: [{ id: 't-perm' }]
      },
      'agents.list': () => ({ agents: agentsPayload })
    }
  })

  const worker = await mountWorker(main, { host })
  await flushAsyncWork()

  assert.ok(includeStatusCalls >= 1)
  const permAsking = stage.calls.filter((c) => c.path === '/event' && c.body?.state === 'asking' && c.body?.activity === 'asking')
  assert.equal(permAsking.length, 1)
  assert.equal(permAsking[0].body?.session_id, 'ws:ws-perm')

  // When permission clears, synthetic ws:ws-perm turn closes cleanly as idle.
  wsStatusState = 'working'
  agentsPayload = [
    { terminalId: 't-perm', title: 'Alpha', agent: 'codex', state: 'waiting', stateStartedAt: fakeNow, sessionId: 'sess-wait', task: { title: 'Run release checklist' } }
  ]
  fakeNow += 5000
  stage.setStateOverride(() => new Response(null, { status: 503 }))
  await worker.request('stage.status')
  stage.setStateOverride(null)
  await worker.request('stage.status')
  await flushAsyncWork(60)
  assert.equal(
    stage.calls.some((c) => c.path === '/event' && c.body?.session_id === 'ws:ws-perm' && c.body?.state === 'idle'),
    true
  )

  // Plain waiting/blocked status event does NOT fabricate activity: 'asking'.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-perm',
    paneKey: 'p-wait',
    terminalId: 't-perm',
    sessionId: 'sess-wait',
    state: 'waiting',
    receivedAt: (fakeNow += 100)
  })
  await flushAsyncWork()
  const waitEv = stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-wait' && c.body?.state === 'waiting').at(-1)
  assert.ok(waitEv)
  assert.equal('activity' in (waitEv.body ?? {}), false)

  // Clean non-generic title flows to done summary; generic title or path is dropped.
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-perm',
    paneKey: 'p-wait',
    terminalId: 't-perm',
    sessionId: 'sess-wait',
    state: 'done',
    title: 'Alpha',
    receivedAt: (fakeNow += 500),
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow - 10 }
  })
  await flushAsyncWork()
  const doneEv = stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-wait' && c.body?.state === 'done').at(-1)
  assert.equal(doneEv?.body?.summary, 'Run release checklist')

  // Host rejecting includeStatus falls back cleanly to no-arg workspace.list().
  rejectIncludeStatus = true
  await worker.emit('workspace.created', {
    workspaceId: 'ws-perm',
    kind: 'folder',
    path: '/virtual/.orca/bots/alpha',
    branch: ''
  })
  assert.ok(noArgCalls >= 1)

  // notify_user emits asking with sanitized short summary and drops paths/secrets; bare working preserves asking.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'antigravity',
    workspaceId: 'ws-perm',
    terminalId: 't-perm',
    tool: 'notify_user',
    input: { message: '请确认是否发布新版本？' }
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-perm',
    paneKey: 'p-nu',
    terminalId: 't-perm',
    sessionId: 'sess-nu',
    state: 'working',
    receivedAt: (fakeNow += 5000)
  })
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-perm',
    paneKey: 'p-nu',
    terminalId: 't-perm',
    sessionId: 'sess-nu',
    state: 'working',
    receivedAt: (fakeNow += 100)
  })
  await flushAsyncWork()
  const nuEvents = stage.calls.filter((c) => c.path === '/event' && c.body?.session_id === 'sess-nu').map((c) => c.body!)
  assert.equal(nuEvents.every((e) => e.state === 'asking' && e.activity === 'asking'), true)
  assert.equal(nuEvents[0]?.summary, '请确认是否发布新版本？')

  await worker.deactivate()
})

test('done is emitted only on terminal agent.status.changed, never between tool end and streamed answer completion', async () => {
  let fakeNow = 600_000
  main.setClockForTesting(() => fakeNow)
  const stage = installStageFetchMock({ orcaConnectionId: 'conn-stream' })
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'ws-stream', kind: 'folder', name: 'DeepSeek', path: '/virtual/.orca/bots/deepseek', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.readContext': {
        workspaceId: 'ws-stream',
        branch: '',
        displayName: 'DeepSeek',
        terminals: [{ id: 't-ds', title: 'DeepSeek' }]
      },
      'agents.list': () => ({ agents: [] })
    }
  })

  const worker = await mountWorker(main, { host })
  fakeNow += 4000

  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-stream',
    paneKey: 'p-ds',
    terminalId: 't-ds',
    sessionId: 'sess-stream',
    state: 'working',
    receivedAt: fakeNow
  })
  // Last tool finishes right before the agent starts streaming its final answer.
  await worker.hooks.fire('agent.tool.before', {
    agent: 'deepseek-harness',
    workspaceId: 'ws-stream',
    terminalId: 't-ds',
    tool: 'edit_file',
    input: {}
  })
  await worker.hooks.fire('agent.tool.after', {
    agent: 'deepseek-harness',
    workspaceId: 'ws-stream',
    terminalId: 't-ds',
    tool: 'edit_file',
    input: {},
    output: {}
  })
  await flushAsyncWork()
  for (let i = 0; i < 3; i += 1) {
    fakeNow += 5000
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-stream',
      paneKey: 'p-ds',
      terminalId: 't-ds',
      sessionId: 'sess-stream',
      state: 'working',
      receivedAt: fakeNow
    })
  }
  await flushAsyncWork()
  const streamEvents = stage.calls
    .filter((c) => c.path === '/event' && c.body?.session_id === 'sess-stream')
    .map((c) => c.body!)
  assert.ok(streamEvents.length > 0)
  assert.equal(streamEvents.some((e) => e.state === 'done' || e.state === 'idle'), false)

  // Only the true terminal transition emits done (never prematurely while streaming).
  fakeNow += 5000
  await worker.emit('agent.status.changed', {
    workspaceId: 'ws-stream',
    paneKey: 'p-ds',
    terminalId: 't-ds',
    sessionId: 'sess-stream',
    state: 'done',
    receivedAt: fakeNow,
    mainAgent: { state: 'done', outcome: 'success', stateStartedAt: fakeNow }
  })
  await flushAsyncWork()
  const doneEvents = stage.calls.filter(
    (c) => c.path === '/event' && c.body?.session_id === 'sess-stream' && c.body?.state === 'done'
  )
  assert.equal(doneEvents.length, 1)
  await worker.deactivate()
})
