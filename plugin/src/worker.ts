import { existsSync, readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import type { OrcaWorkerApi } from 'orca/worker'
import {
  classifyToolActivity,
  isCompactPrompt,
  normalizeActivityKind,
  TurnToolCounter
} from './activity-classifier'
import {
  detectInteractionFromPrompt,
  detectInteractionFromTool,
  InteractionDeduper,
  normalizeInteractionKind,
  type DetectedInteraction
} from './handoff-detector'
import type {
  AppearanceScope,
  BotActivityKind,
  DiscoveredBot,
  DiscoveredPet,
  DockEdge,
  HostMode,
  PeekEdge,
  ResolvedDockMode,
  StageActionResult,
  StageActiveBot,
  StageConfigPatch,
  StageErrorKind,
  StageInteractionSummary,
  StagePanelSnapshot
} from './protocol'

const HTTP_TIMEOUT_MS = 1000
const RECONCILE_POLL_MS = 10000
const STATUS_POLL_MS = 2000
const STARTUP_GRACE_MS = 3000
const STALE_DONE_THRESHOLD_MS = 60_000
const WORKSPACE_MISS_THROTTLE_MS = 5000
const TERMINAL_INFO_MAX_ENTRIES = 512
const TERMINAL_INFO_TTL_MS = 30 * 60_000
const DEFAULT_ENGAGED_WINDOW_SEC = 600
const DEFAULT_MAX_CONCURRENT_PETS = 3

const GENERIC_BOT_PATH_RE = /[\\/]\.orca[\\/]bots[\\/]([^\\/]+)(?:[\\/]|$)/i
const IGNORED_DONE_OUTCOMES = new Set(['cancellation', 'interruption', 'superseded', 'unconfirmed'])

let clockFn: () => number = () => Date.now()
let cachedAuthToken: string | null = null

export function setClockForTesting(fn: (() => number) | null): void {
  clockFn = fn ?? (() => Date.now())
}

export function resetAuthTokenCacheForTesting(): void {
  cachedAuthToken = null
}

function currentTimeMs(): number {
  return clockFn()
}

export function resolveStageBaseUrl(): string {
  if (process.env.ORCA_PET_STAGE_URL?.trim()) {
    return process.env.ORCA_PET_STAGE_URL.trim().replace(/\/+$/, '')
  }
  const port = (process.env.ORCA_PET_STAGE_PORT || '19882').trim() || '19882'
  return `http://127.0.0.1:${port}`
}

function resolveAuthTokenPath(): string {
  if (process.env.ORCA_PET_STAGE_TOKEN_PATH?.trim()) {
    return process.env.ORCA_PET_STAGE_TOKEN_PATH.trim()
  }
  return join(homedir(), '.local', 'share', 'orca-pet-stage', 'auth.token')
}

function readAuthToken(forceReload = false): string | null {
  if (!forceReload && cachedAuthToken !== null) {
    return cachedAuthToken || null
  }
  try {
    const tokenPath = resolveAuthTokenPath()
    if (!existsSync(tokenPath)) {
      cachedAuthToken = ''
      return null
    }
    const raw = readFileSync(tokenPath, 'utf8').trim()
    cachedAuthToken = raw
    return raw || null
  } catch {
    cachedAuthToken = ''
    return null
  }
}

export function normalizeAppearanceScope(raw: string | null | undefined): AppearanceScope {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'focused' || lower === 'focused_only' || lower === 'focused-only' || lower === 'current') {
    return 'focused'
  }
  if (lower === 'engaged' || lower === 'recent' || lower === 'recent_and_focused' || lower === 'recent-and-focused') {
    return 'engaged'
  }
  return 'all'
}

export function normalizeHostMode(raw: string | null | undefined): HostMode {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'orca' || lower === 'orca-only' || lower === 'orca_only') return 'orca'
  if (lower === 'standalone' || lower === 'desktop' || lower === 'always') return 'standalone'
  return 'hosts'
}

export function normalizeDockEdge(raw: string | null | undefined): DockEdge {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'bottom-left' || lower === 'bottom_left' || lower === 'left') return 'bottom-left'
  if (lower === 'bottom-right' || lower === 'bottom_right' || lower === 'right') return 'bottom-right'
  if (lower === 'above-composer' || lower === 'above_composer' || lower === 'composer') return 'above-composer'
  return 'auto'
}

function normalizeResolvedDockMode(raw: string | null | undefined): ResolvedDockMode {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'bottom-left') return 'bottom-left'
  if (lower === 'above-composer') return 'above-composer'
  return 'bottom-right'
}

function normalizePeekEdge(raw: string | null | undefined): PeekEdge {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'left') return 'left'
  if (lower === 'right') return 'right'
  return 'none'
}

function normalizeFacing(raw: string | null | undefined): 'left' | 'right' | undefined {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'left') return 'left'
  if (lower === 'right') return 'right'
  return undefined
}

const SAFE_CONFIG_KEYS: readonly (keyof StageConfigPatch)[] = [
  'edgePeekEnabled',
  'hideInFullscreen',
  'optionPassthroughEnabled',
  'askingSoundEnabled',
  'doneSoundEnabled',
  'interactionEffectsEnabled'
]

function pickSafeConfigPatch(input: unknown): StageConfigPatch {
  const patch: StageConfigPatch = {}
  if (typeof input !== 'object' || input === null || Array.isArray(input)) {
    return patch
  }
  const record = input as Record<string, unknown>
  for (const key of SAFE_CONFIG_KEYS) {
    if (typeof record[key] === 'boolean') {
      patch[key] = record[key]
    }
  }
  return patch
}

type EffectiveBotState = 'working' | 'waiting' | 'failed' | 'done' | 'idle'

interface Disposable {
  dispose(): void
}

interface WorkspaceBotIdentity {
  botId: string
  displayName: string
  isOrcaBot: boolean
}

interface TerminalBotEntry {
  workspaceId: string
  botId: string
  displayName: string
  updatedAt: number
}

interface SessionStateRecord {
  state: EffectiveBotState
  message?: string
  updatedAt: number
  emitted: boolean
}

interface FetchStageOutcome<T> {
  ok: boolean
  status: number
  data: T | null
  errorKind: StageErrorKind
}

interface StageStateResponse {
  ok?: boolean
  visible?: boolean
  visibility_reason?: string
  focused_bot?: string | null
  engaged_timestamps?: Record<string, number>
  discovered_pets_count?: number
  using_procedural_fallback?: boolean
  active_count?: number
  hidden_bots?: string[]
  tts_configured?: boolean
  tts_online?: boolean
  tts_speak_configured?: boolean
  tts_playing?: boolean
  tts_current?: {
    bot?: string
    is_playing?: boolean
  } | null
  appearance_scope?: string
  host_mode?: string
  hostMode?: string
  active_host?: string | null
  activeHost?: string | null
  active_host_name?: string | null
  activeHostName?: string | null
  dock_edge?: string
  resolved_dock_mode?: string
  engaged_window_sec?: number
  max_concurrent_pets?: number
  fullscreen_hidden?: boolean
  option_passthrough?: boolean
  active_interactions?: Array<{
    id?: string
    from_bot?: string
    fromBot?: string
    to_bot?: string
    toBot?: string
    kind?: string
    summary?: string | null
    started_at?: number
    startedAt?: number
    expires_at?: number
    expiresAt?: number
  }>
  config?: {
    enabled?: boolean
    duty_bot?: string | null
    dutyBot?: string | null
    sprite_scale?: number
    spriteScale?: number
    bubble_duration_sec?: number
    bubbleDurationSec?: number
    language?: string
    track_all_workspaces?: boolean
    trackAllWorkspaces?: boolean
    show_discovered_bots?: boolean
    showDiscoveredBots?: boolean
    appearance_scope?: string
    appearanceScope?: string
    host_mode?: string
    hostMode?: string
    dock_edge?: string
    dockEdge?: string
    engaged_window_sec?: number
    engagedWindowSec?: number
    max_concurrent_pets?: number
    maxConcurrentPets?: number
    tts_speak_enabled?: boolean
    ttsSpeakEnabled?: boolean
    edge_peek_enabled?: boolean
    edgePeekEnabled?: boolean
    hide_in_fullscreen?: boolean
    hideInFullscreen?: boolean
    option_passthrough_enabled?: boolean
    optionPassthroughEnabled?: boolean
    asking_sound_enabled?: boolean
    askingSoundEnabled?: boolean
    done_sound_enabled?: boolean
    doneSoundEnabled?: boolean
    interaction_effects_enabled?: boolean
    interactionEffectsEnabled?: boolean
  }
  discovered_bots?: Array<{
    id?: string
    displayName?: string
    display_name?: string
    accentColor?: string
    explicitPetId?: string | null
    assignedPetId?: string
    assignedPetName?: string
    isProcedural?: boolean
    hidden?: boolean
    anchored?: boolean
  }>
  discovered_pets?: Array<{
    id?: string
    displayName?: string
    display_name?: string
    directoryName?: string
  }>
  active_bots?: Array<{
    bot?: string
    displayName?: string
    display_name?: string
    accentColor?: string
    accent_color?: string
    pet_pack_id?: string | null
    phase?: string
    animation?: string
    anchored?: boolean
    simulated?: boolean
    bubble_text?: string | null
    bubble_kind?: string | null
    bubble_from_tts?: boolean
    activity?: string | null
    tool_count?: number
    toolCount?: number
    facing?: string | null
    peek_edge?: string | null
    peekEdge?: string | null
    host_app?: string | null
    hostApp?: string | null
  }>
}

let activeDisposables: Disposable[] = []
let statusTimer: ReturnType<typeof setInterval> | null = null
let reconcileTimer: ReturnType<typeof setInterval> | null = null

export function normalizeBotId(raw: string | null | undefined): string | null {
  if (!raw) return null
  const trimmed = raw.trim().toLowerCase()
  if (!trimmed || trimmed === 'none' || trimmed === 'null' || trimmed === 'undefined' || trimmed === '__none__') {
    return null
  }
  const normalized = trimmed
    .replace(/[^a-z0-9_-]+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-+|-+$/g, '')
  return normalized || null
}

export function prettifyBotName(botId: string): string {
  return botId
    .split(/[-_\s]+/)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(' ')
}

export function makeSessionKey(input: {
  sessionId?: string | null
  terminalId?: string | null
  paneKey?: string | null
  workspaceId?: string | null
  title?: string | null
}): string {
  if (input.sessionId) return `s:${input.sessionId}`
  if (input.terminalId) return `t:${input.terminalId}`
  if (input.paneKey) return `p:${input.paneKey}`
  return `w:${input.workspaceId ?? 'unknown'}:${input.title ?? 'agent'}`
}

export function extractBotFromWorkspace(
  ws: { id?: string; name?: string | null; path?: string | null },
  trackAllWorkspaces: boolean
): WorkspaceBotIdentity | null {
  const pathStr = ws.path ?? ''
  const botMatch = GENERIC_BOT_PATH_RE.exec(pathStr)
  if (botMatch) {
    const botId = normalizeBotId(botMatch[1])
    if (!botId) return null
    if (botId.startsWith('group-')) return null
    const botRootDir = pathStr.slice(0, botMatch.index + botMatch[0].length).replace(/[\\/]+$/, '')
    if (botRootDir && existsSync(botRootDir) && !existsSync(join(botRootDir, 'bot.json'))) {
      return null
    }
    const rawName = (ws.name ?? '').trim()
    const displayName = rawName && rawName.toLowerCase() !== botId ? rawName : prettifyBotName(botId)
    return { botId, displayName, isOrcaBot: true }
  }

  if (trackAllWorkspaces) {
    const pathBase = pathStr.split(/[\\/]/).filter(Boolean).pop() ?? ''
    const candidate = (ws.name ?? '').trim() || pathBase || ws.id || ''
    const botId = normalizeBotId(candidate)
    if (!botId) return null
    const displayName = (ws.name ?? '').trim() || prettifyBotName(botId)
    return { botId, displayName, isOrcaBot: false }
  }

  return null
}

function statePriority(state: EffectiveBotState): number {
  switch (state) {
    case 'working':
      return 4
    case 'waiting':
      return 3
    case 'failed':
      return 2
    case 'done':
      return 1
    default:
      return 0
  }
}

export function aggregateBotSessions(sessions: Map<string, SessionStateRecord> | undefined): {
  state: EffectiveBotState
  message?: string
} {
  if (!sessions || sessions.size === 0) {
    return { state: 'idle' }
  }
  let best: SessionStateRecord | null = null
  for (const record of sessions.values()) {
    if (!best) {
      best = record
      continue
    }
    const pA = statePriority(record.state)
    const pB = statePriority(best.state)
    if (pA > pB || (pA === pB && record.updatedAt > best.updatedAt)) {
      best = record
    }
  }
  return best ? { state: best.state, message: best.message } : { state: 'idle' }
}

async function fetchStage<T>(
  path: string,
  options?: { method?: 'GET' | 'POST'; body?: unknown; timeoutMs?: number },
  allowAuthRetry = true
): Promise<FetchStageOutcome<T>> {
  const baseUrl = resolveStageBaseUrl()
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), options?.timeoutMs ?? HTTP_TIMEOUT_MS)
  try {
    const method = options?.method ?? 'GET'
    const headers: Record<string, string> = {}
    if (method === 'POST') {
      headers['Content-Type'] = 'application/json'
    }
    const token = readAuthToken(false)
    if (token) {
      headers.Authorization = `Bearer ${token}`
    }
    const bodyPayload =
      method === 'POST' ? JSON.stringify(options?.body !== undefined ? options.body : {}) : undefined

    const res = await fetch(`${baseUrl}${path}`, {
      method,
      headers: Object.keys(headers).length > 0 ? headers : undefined,
      body: bodyPayload,
      signal: controller.signal
    })

    // If token rotated on daemon restart, reload auth.token once and retry
    if (res.status === 401 && allowAuthRetry) {
      clearTimeout(timer)
      const prevToken = token
      const freshToken = readAuthToken(true)
      if (freshToken && freshToken !== prevToken) {
        return fetchStage<T>(path, options, false)
      }
      return { ok: false, status: 401, data: null, errorKind: 'auth_failed' }
    }

    if (res.status === 401 || res.status === 403) {
      return { ok: false, status: res.status, data: null, errorKind: 'auth_failed' }
    }

    const text = await res.text()
    if (!res.ok) {
      return {
        ok: false,
        status: res.status,
        data: null,
        errorKind: res.status === 404 ? 'port_conflict' : null
      }
    }
    if (!text) {
      return { ok: false, status: res.status, data: null, errorKind: 'port_conflict' }
    }

    try {
      const parsed = JSON.parse(text) as T
      return { ok: true, status: res.status, data: parsed, errorKind: null }
    } catch {
      return { ok: false, status: res.status, data: null, errorKind: 'port_conflict' }
    }
  } catch {
    return { ok: false, status: 0, data: null, errorKind: 'unreachable' }
  } finally {
    clearTimeout(timer)
  }
}

export default async function activate(orca: OrcaWorkerApi): Promise<void> {
  cleanup()

  // Register disposal sentinel immediately before any `await` so fast reload/deactivate cleanly aborts init
  let disposed = false
  activeDisposables.push({
    dispose() {
      disposed = true
    }
  })

  const workspaceBotMap = new Map<string, WorkspaceBotIdentity>()
  const terminalInfoMap = new Map<string, TerminalBotEntry>()
  const terminalSessionKeyMap = new Map<string, string>()
  const botDisplayNames = new Map<string, string>()
  const botSessions = new Map<string, Map<string, SessionStateRecord>>()
  const deletedSessionTombstones = new Map<string, number>()
  const lastEngagedAt = new Map<string, number>()
  const emittedActiveBots = new Set<string>()
  const turnToolCounter = new TurnToolCounter()
  const interactionDeduper = new InteractionDeduper()
  const lastActivityByBot = new Map<string, BotActivityKind>()
  const activatedAt = currentTimeMs()
  let workspaceMapLoaded = false
  let lastWorkspaceMissRefreshAt = 0
  let trackAllWorkspaces = process.env.ORCA_PET_STAGE_TRACK_ALL === '1'
  let showDiscoveredBots = false
  let dutyBot: string | null = null
  let appearanceScope: AppearanceScope = 'all'
  let hostMode: HostMode = 'hosts'
  let activeHost: string | null = null
  let activeHostName: string | null = null
  let dockEdge: DockEdge = 'auto'
  let resolvedDockMode: ResolvedDockMode = 'bottom-right'
  let ttsSpeakEnabled = true
  let engagedWindowSec = DEFAULT_ENGAGED_WINDOW_SEC
  let maxConcurrentPets = DEFAULT_MAX_CONCURRENT_PETS
  let edgePeekEnabled = true
  let hideInFullscreen = true
  let optionPassthroughEnabled = true
  let askingSoundEnabled = true
  let doneSoundEnabled = false
  let interactionEffectsEnabled = true
  let focusedWorkspaceId: string | null = null
  let focusedBot: string | null = null
  let lastLanguage: 'en' | 'zh' = 'en'
  let wasStageOnline = false
  let lastSnapshot: StagePanelSnapshot = buildOfflineSnapshot(null, 'unreachable')
  let reconcileInFlight: Promise<void> | null = null
  let reconcileQueued = false

  function pruneTerminalInfoMap(nowMs: number = currentTimeMs()): void {
    for (const [termId, entry] of terminalInfoMap.entries()) {
      if (nowMs - entry.updatedAt > TERMINAL_INFO_TTL_MS) {
        terminalInfoMap.delete(termId)
        terminalSessionKeyMap.delete(termId)
      }
    }
    if (terminalInfoMap.size <= TERMINAL_INFO_MAX_ENTRIES) return
    const oldest = Array.from(terminalInfoMap.entries()).sort((a, b) => a[1].updatedAt - b[1].updatedAt)
    const removeCount = terminalInfoMap.size - TERMINAL_INFO_MAX_ENTRIES
    for (let i = 0; i < removeCount; i += 1) {
      const termId = oldest[i][0]
      terminalInfoMap.delete(termId)
      terminalSessionKeyMap.delete(termId)
    }
  }

  function recordTerminalBot(
    terminalId: string | null | undefined,
    workspaceId: string | null | undefined,
    identity: WorkspaceBotIdentity | null | undefined
  ): void {
    if (!terminalId || !workspaceId || !identity) return
    const nowMs = currentTimeMs()
    terminalInfoMap.set(terminalId, {
      workspaceId,
      botId: identity.botId,
      displayName: identity.displayName,
      updatedAt: nowMs
    })
    if (terminalInfoMap.size > TERMINAL_INFO_MAX_ENTRIES) {
      pruneTerminalInfoMap(nowMs)
    }
  }

  function toolCounterKey(botId: string, sessionKey: string | null | undefined, terminalId?: string | null): string {
    if (sessionKey) return `${botId}|${sessionKey}`
    if (terminalId) {
      const mappedSession = terminalSessionKeyMap.get(terminalId)
      return mappedSession ? `${botId}|${mappedSession}` : `${botId}|t:${terminalId}`
    }
    return `${botId}|default`
  }

  function recordWorkspaceTerminals(
    workspaceId: string | null | undefined,
    identity: WorkspaceBotIdentity | null | undefined,
    terminals: ReadonlyArray<{ id: string }> | null | undefined
  ): void {
    if (!workspaceId || !identity || !terminals) return
    for (const term of terminals) {
      recordTerminalBot(term.id, workspaceId, identity)
    }
  }

  function resolveBotForHookEvent(input: {
    workspaceId?: string | null
    terminalId?: string | null
  }): WorkspaceBotIdentity | null {
    if (input.workspaceId) {
      const wsIdentity = workspaceBotMap.get(input.workspaceId)
      if (wsIdentity) {
        recordTerminalBot(input.terminalId, input.workspaceId, wsIdentity)
        return wsIdentity
      }
    }
    if (input.terminalId) {
      const mapped = terminalInfoMap.get(input.terminalId)
      if (mapped) {
        mapped.updatedAt = currentTimeMs()
        return {
          botId: mapped.botId,
          displayName: botDisplayNames.get(mapped.botId) ?? mapped.displayName,
          isOrcaBot: workspaceBotMap.get(mapped.workspaceId)?.isOrcaBot ?? true
        }
      }
    }
    return null
  }

  function scheduleHookTask(fn: () => Promise<void>): void {
    queueMicrotask(() => {
      if (disposed) return
      void fn().catch(() => {
        // Hook network delivery is strictly fire-and-forget.
      })
    })
  }

  function emitInteractionFireAndForget(interaction: DetectedInteraction): void {
    const fromDisplayName = botDisplayNames.get(interaction.fromBot) ?? prettifyBotName(interaction.fromBot)
    const toDisplayName = botDisplayNames.get(interaction.toBot) ?? prettifyBotName(interaction.toBot)
    scheduleHookTask(async () => {
      await fetchStage('/interaction', {
        method: 'POST',
        body: {
          fromBot: interaction.fromBot,
          toBot: interaction.toBot,
          fromDisplayName,
          toDisplayName,
          kind: interaction.kind,
          ...(interaction.summary ? { summary: interaction.summary } : {}),
          source: 'orca',
          summon: true
        }
      })
    })
  }

  function emitCompactPromptFireAndForget(identity: WorkspaceBotIdentity, nowMs: number, terminalId?: string | null): void {
    lastActivityByBot.set(identity.botId, 'compacting')
    if (!isBotEligibleForScope(identity.botId, nowMs)) return
    const toolCount = turnToolCounter.get(toolCounterKey(identity.botId, null, terminalId))
    scheduleHookTask(async () => {
      const res = await fetchStage('/event', {
        method: 'POST',
        body: {
          type: 'agent.status',
          source: 'orca',
          bot: identity.botId,
          displayName: identity.displayName,
          state: 'working',
          activity: 'compacting',
          tool_count: toolCount,
          host_app: 'orca',
          timestamp: nowMs / 1000
        }
      })
      if (res.ok && !disposed) {
        emittedActiveBots.add(identity.botId)
      }
    })
  }

  function markBotEngaged(botId: string | null, nowMs: number = currentTimeMs()): void {
    if (!botId) return
    const prev = lastEngagedAt.get(botId) ?? 0
    if (nowMs > prev) {
      lastEngagedAt.set(botId, nowMs)
    }
  }

  function pruneExpiredEngagements(nowMs: number = currentTimeMs()): void {
    const windowMs = engagedWindowSec * 1000
    for (const [botId, engagedAt] of lastEngagedAt.entries()) {
      if (nowMs - engagedAt > windowMs) {
        lastEngagedAt.delete(botId)
      }
    }
    for (const [key, ts] of deletedSessionTombstones.entries()) {
      if (nowMs - ts > 15_000) {
        deletedSessionTombstones.delete(key)
      }
    }
  }

  function getActiveEngagedBotsSec(nowMs: number = currentTimeMs()): Record<string, number> {
    pruneExpiredEngagements(nowMs)
    const out: Record<string, number> = {}
    for (const [botId, engagedAt] of lastEngagedAt.entries()) {
      out[botId] = engagedAt / 1000
    }
    if (focusedBot && !(focusedBot in out)) {
      out[focusedBot] = nowMs / 1000
    }
    return out
  }

  function isBotEligibleForScope(botId: string, nowMs: number = currentTimeMs()): boolean {
    if (showDiscoveredBots) return true
    if (dutyBot && botId === dutyBot) return true
    if (appearanceScope === 'all') return true
    if (focusedBot && botId === focusedBot) return true
    if (appearanceScope === 'engaged') {
      const engagedAt = lastEngagedAt.get(botId)
      if (engagedAt !== undefined && nowMs - engagedAt <= engagedWindowSec * 1000) {
        return true
      }
    }
    return false
  }

  async function dismissIneligibleBots(nowMs: number = currentTimeMs()): Promise<void> {
    for (const botId of Array.from(emittedActiveBots)) {
      if (!isBotEligibleForScope(botId, nowMs)) {
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot: botId,
            displayName: botDisplayNames.get(botId) ?? prettifyBotName(botId),
            state: 'idle',
            timestamp: nowMs / 1000
          }
        })
        if (res.ok) {
          emittedActiveBots.delete(botId)
        }
      }
    }
  }

  function buildOfflineSnapshot(focused: string | null, errorKind: StageErrorKind): StagePanelSnapshot {
    const lang: 'en' | 'zh' = lastLanguage
    return {
      stageOnline: false,
      errorKind,
      visible: false,
      visibilityReason: errorKind === 'auth_failed' ? 'auth_failed' : errorKind === 'port_conflict' ? 'port_conflict' : 'stage_offline',
      enabled: true,
      dutyBot,
      spriteScale: 1.0,
      bubbleDurationSec: 7.0,
      language: lang,
      trackAllWorkspaces,
      showDiscoveredBots,
      appearanceScope,
      hostMode,
      activeHost: null,
      activeHostName: null,
      dockEdge,
      resolvedDockMode,
      engagedWindowSec,
      maxConcurrentPets,
      edgePeekEnabled,
      hideInFullscreen,
      optionPassthroughEnabled,
      askingSoundEnabled,
      doneSoundEnabled,
      interactionEffectsEnabled,
      fullscreenHidden: false,
      optionPassthrough: false,
      activeInteractions: [],
      discoveredPetsCount: 0,
      usingProceduralFallback: true,
      ttsConfigured: false,
      ttsOnline: false,
      ttsSpeakConfigured: false,
      ttsSpeakEnabled,
      focusedBot: focused,
      activeCount: 0,
      hiddenBots: [],
      activeBots: [],
      discoveredBots: [],
      discoveredPets: []
    }
  }

  function buildSnapshot(outcome: FetchStageOutcome<StageStateResponse>): StagePanelSnapshot {
    const stateJson = outcome.data
    if (!outcome.ok || !stateJson?.ok) {
      return buildOfflineSnapshot(focusedBot, outcome.errorKind ?? 'port_conflict')
    }

    const cfg = stateJson.config
    const enabled = cfg?.enabled ?? true
    dutyBot = normalizeBotId(cfg?.dutyBot ?? cfg?.duty_bot ?? null)
    showDiscoveredBots = Boolean(cfg?.showDiscoveredBots ?? cfg?.show_discovered_bots ?? showDiscoveredBots)
    appearanceScope = normalizeAppearanceScope(
      cfg?.appearanceScope ?? cfg?.appearance_scope ?? stateJson.appearance_scope ?? appearanceScope
    )
    hostMode = normalizeHostMode(
      cfg?.hostMode ?? cfg?.host_mode ?? stateJson.hostMode ?? stateJson.host_mode ?? hostMode
    )
    activeHost = (stateJson.activeHost ?? stateJson.active_host ?? null) || null
    activeHostName = (stateJson.activeHostName ?? stateJson.active_host_name ?? null) || null
    dockEdge = normalizeDockEdge(cfg?.dockEdge ?? cfg?.dock_edge ?? stateJson.dock_edge ?? dockEdge)
    resolvedDockMode = normalizeResolvedDockMode(stateJson.resolved_dock_mode)
    ttsSpeakEnabled = Boolean(cfg?.ttsSpeakEnabled ?? cfg?.tts_speak_enabled ?? ttsSpeakEnabled)
    engagedWindowSec = Number(
      cfg?.engagedWindowSec ?? cfg?.engaged_window_sec ?? stateJson.engaged_window_sec ?? engagedWindowSec
    )
    maxConcurrentPets = Number(
      cfg?.maxConcurrentPets ?? cfg?.max_concurrent_pets ?? stateJson.max_concurrent_pets ?? maxConcurrentPets
    )
    edgePeekEnabled = Boolean(cfg?.edgePeekEnabled ?? cfg?.edge_peek_enabled ?? edgePeekEnabled)
    hideInFullscreen = Boolean(cfg?.hideInFullscreen ?? cfg?.hide_in_fullscreen ?? hideInFullscreen)
    optionPassthroughEnabled = Boolean(
      cfg?.optionPassthroughEnabled ?? cfg?.option_passthrough_enabled ?? optionPassthroughEnabled
    )
    askingSoundEnabled = Boolean(cfg?.askingSoundEnabled ?? cfg?.asking_sound_enabled ?? askingSoundEnabled)
    doneSoundEnabled = Boolean(cfg?.doneSoundEnabled ?? cfg?.done_sound_enabled ?? doneSoundEnabled)
    interactionEffectsEnabled = Boolean(
      cfg?.interactionEffectsEnabled ?? cfg?.interaction_effects_enabled ?? interactionEffectsEnabled
    )
    const nextTrackAll = Boolean(cfg?.trackAllWorkspaces ?? cfg?.track_all_workspaces ?? trackAllWorkspaces)
    if (nextTrackAll !== trackAllWorkspaces) {
      trackAllWorkspaces = nextTrackAll
      workspaceMapLoaded = false
    }

    // Merge Swift-side drag/click engagement timestamps so local interaction renews TS engagement window
    if (stateJson.engaged_timestamps && typeof stateJson.engaged_timestamps === 'object') {
      for (const [rawId, sec] of Object.entries(stateJson.engaged_timestamps)) {
        const botId = normalizeBotId(rawId)
        if (botId && typeof sec === 'number' && Number.isFinite(sec)) {
          markBotEngaged(botId, sec * 1000)
        }
      }
    }

    const hiddenBots = (stateJson.hidden_bots ?? [])
      .map((id) => normalizeBotId(id))
      .filter((id): id is string => Boolean(id))

    const discoveredBots: DiscoveredBot[] = []
    for (const raw of stateJson.discovered_bots ?? []) {
      const id = normalizeBotId(raw.id)
      if (!id) continue
      const displayName = (raw.displayName ?? raw.display_name ?? '').trim() || botDisplayNames.get(id) || prettifyBotName(id)
      botDisplayNames.set(id, displayName)
      discoveredBots.push({
        id,
        displayName,
        accentColor: raw.accentColor || '#6C9BD2',
        explicitPetId: raw.explicitPetId ?? null,
        assignedPetId: raw.assignedPetId || 'procedural',
        assignedPetName: raw.assignedPetName || 'Built-in Pixel',
        isProcedural: Boolean(raw.isProcedural),
        hidden: Boolean(raw.hidden ?? hiddenBots.includes(id)),
        anchored: Boolean(raw.anchored)
      })
    }

    const knownBotIds = new Set(discoveredBots.map((b) => b.id))
    for (const identity of workspaceBotMap.values()) {
      if (!knownBotIds.has(identity.botId)) {
        knownBotIds.add(identity.botId)
        discoveredBots.push({
          id: identity.botId,
          displayName: identity.displayName,
          accentColor: '#6C9BD2',
          explicitPetId: null,
          assignedPetId: 'auto',
          assignedPetName: 'Auto',
          isProcedural: Boolean(stateJson.using_procedural_fallback),
          hidden: hiddenBots.includes(identity.botId),
          anchored: false
        })
      }
    }
    discoveredBots.sort((a, b) => a.id.localeCompare(b.id))

    const discoveredPets: DiscoveredPet[] = []
    for (const raw of stateJson.discovered_pets ?? []) {
      if (!raw.id) continue
      discoveredPets.push({
        id: raw.id,
        displayName: (raw.displayName ?? raw.display_name ?? raw.id).trim(),
        directoryName: raw.directoryName ?? raw.id
      })
    }

    const activeBots: StageActiveBot[] = []
    for (const raw of stateJson.active_bots ?? []) {
      const botId = normalizeBotId(raw.bot)
      if (!botId) continue
      const displayName =
        (raw.displayName ?? raw.display_name ?? '').trim() ||
        botDisplayNames.get(botId) ||
        prettifyBotName(botId)
      activeBots.push({
        bot: botId,
        displayName,
        accentColor: raw.accentColor ?? raw.accent_color ?? '#6C9BD2',
        petPackId: raw.pet_pack_id ?? null,
        phase: String(raw.phase ?? 'idle'),
        animation: String(raw.animation ?? 'idle'),
        anchored: Boolean(raw.anchored),
        simulated: Boolean(raw.simulated),
        bubbleText: raw.bubble_text ?? null,
        bubbleKind: raw.bubble_kind ?? null,
        bubbleFromTTS: Boolean(raw.bubble_from_tts),
        activity: normalizeActivityKind(raw.activity),
        toolCount: Number(raw.tool_count ?? raw.toolCount ?? 0),
        facing: normalizeFacing(raw.facing),
        peekEdge: normalizePeekEdge(raw.peek_edge ?? raw.peekEdge),
        hostApp: (raw.host_app ?? raw.hostApp ?? null) || null
      })
    }

    const activeInteractions: StageInteractionSummary[] = []
    for (const raw of stateJson.active_interactions ?? []) {
      const fromBot = normalizeBotId(raw.from_bot ?? raw.fromBot)
      const toBot = normalizeBotId(raw.to_bot ?? raw.toBot)
      if (!fromBot || !toBot) continue
      activeInteractions.push({
        id: String(raw.id ?? `${fromBot}-${toBot}-${raw.started_at ?? raw.startedAt ?? 0}`),
        fromBot,
        toBot,
        kind: normalizeInteractionKind(raw.kind, 'handoff') ?? 'handoff',
        summary: raw.summary ?? null,
        startedAt: Number(raw.started_at ?? raw.startedAt ?? 0),
        expiresAt: Number(raw.expires_at ?? raw.expiresAt ?? 0)
      })
    }

    const discoveredPetsCount = Number(stateJson.discovered_pets_count ?? discoveredPets.length)
    lastLanguage = cfg?.language === 'zh' ? 'zh' : 'en'
    return {
      stageOnline: true,
      errorKind: null,
      visible: Boolean(stateJson.visible),
      visibilityReason: String(stateJson.visibility_reason ?? 'ok'),
      enabled,
      dutyBot,
      spriteScale: Number(cfg?.spriteScale ?? cfg?.sprite_scale ?? 1.0),
      bubbleDurationSec: Number(cfg?.bubbleDurationSec ?? cfg?.bubble_duration_sec ?? 7.0),
      language: lastLanguage,
      trackAllWorkspaces,
      showDiscoveredBots,
      appearanceScope,
      hostMode,
      activeHost,
      activeHostName,
      dockEdge,
      resolvedDockMode,
      engagedWindowSec,
      maxConcurrentPets,
      edgePeekEnabled,
      hideInFullscreen,
      optionPassthroughEnabled,
      askingSoundEnabled,
      doneSoundEnabled,
      interactionEffectsEnabled,
      fullscreenHidden: Boolean(stateJson.fullscreen_hidden),
      optionPassthrough: Boolean(stateJson.option_passthrough),
      activeInteractions,
      discoveredPetsCount,
      usingProceduralFallback: Boolean(stateJson.using_procedural_fallback ?? discoveredPetsCount === 0),
      ttsConfigured: Boolean(stateJson.tts_configured),
      ttsOnline: Boolean(stateJson.tts_online),
      ttsSpeakConfigured: Boolean(stateJson.tts_speak_configured),
      ttsSpeakEnabled,
      focusedBot: focusedBot ?? normalizeBotId(stateJson.focused_bot),
      activeCount: Number(stateJson.active_count ?? activeBots.length),
      hiddenBots,
      activeBots,
      discoveredBots,
      discoveredPets
    }
  }

  async function updateStatusBar(snap: StagePanelSnapshot): Promise<void> {
    if (disposed) return
    const zh = snap.language === 'zh'
    const baseUrl = resolveStageBaseUrl()
    let text = zh ? '桌宠' : 'Pets'
    let tone: 'neutral' | 'accent' | 'warning' | 'danger' | 'success' = 'neutral'
    let tooltip = zh ? '点击开关桌宠' : 'Click to toggle pixel pets'

    if (!snap.stageOnline) {
      if (snap.errorKind === 'auth_failed') {
        text = zh ? '桌宠鉴权失败' : 'Pets Auth Error'
        tone = 'danger'
        tooltip = zh ? '本地认证令牌校验失败，请刷新或重装桌宠服务' : 'Local auth token mismatch — reload or reinstall OrcaPetStage'
      } else if (snap.errorKind === 'port_conflict') {
        text = zh ? '端口冲突' : 'Pets Port Conflict'
        tone = 'warning'
        tooltip = zh ? `端口 ${baseUrl} 被其他程序占用` : `Another service is responding on ${baseUrl}`
      } else {
        text = zh ? '桌宠未连' : 'Pets Offline'
        tone = 'warning'
        tooltip = zh ? `桌宠服务未响应 (${baseUrl})` : `OrcaPetStage (${baseUrl}) is offline`
      }
    } else if (!snap.enabled) {
      text = zh ? '桌宠已关' : 'Pets Off'
      tone = 'neutral'
      tooltip = zh ? '桌宠已关闭，点击重新打开' : 'Pets hidden — click to show'
    } else if (snap.activeCount > 0) {
      text = zh ? `桌宠 · ${snap.activeCount}` : `Pets · ${snap.activeCount}`
      tone = 'accent'
      tooltip = zh ? `当前显示 ${snap.activeCount} 只，点击关闭` : `${snap.activeCount} pet(s) active — click to hide`
    } else {
      text = zh ? '桌宠' : 'Pets'
      tone = 'neutral'
      tooltip = zh ? '桌宠待命中，点击关闭' : 'Pets standing by — click to hide'
    }

    try {
      await orca.host.call('statusBar.update', {
        id: 'pet-stage-toggle',
        text,
        tone,
        tooltip
      })
    } catch {
      // statusBar.update may be unavailable in non-desktop hosts.
    }
  }

  function pushSnapshotToPanels(snap: StagePanelSnapshot): void {
    if (disposed) return
    try {
      orca.panels.post('state.changed', snap)
    } catch {
      // Ignore if no panel is open.
    }
  }

  async function syncFocusToStage(): Promise<void> {
    if (disposed) return
    const displayName = focusedBot ? (botDisplayNames.get(focusedBot) ?? prettifyBotName(focusedBot)) : null
    await fetchStage('/event', {
      method: 'POST',
      body: {
        type: 'workspace.changed',
        source: 'orca',
        bot: focusedBot,
        displayName,
        workspace_id: focusedWorkspaceId
      }
    })
  }

  async function refreshSnapshot(pushToPanels = false, triggerReconnectSync = true): Promise<StagePanelSnapshot> {
    const outcome = await fetchStage<StageStateResponse>('/state')
    const snap = buildSnapshot(outcome)
    const transitionedOnline = !wasStageOnline && snap.stageOnline
    wasStageOnline = snap.stageOnline

    const changed = JSON.stringify(snap) !== JSON.stringify(lastSnapshot)
    lastSnapshot = snap
    await updateStatusBar(snap)
    if (pushToPanels || changed) {
      pushSnapshotToPanels(snap)
    }

    // Offline -> online edge: immediately push current workspace focus and reconcile active agents
    if (transitionedOnline && triggerReconnectSync && !disposed) {
      void syncFocusToStage().then(() => scheduleReconcileAllBots())
    }
    return snap
  }

  async function refreshWorkspaceMap(): Promise<void> {
    try {
      const res = await orca.host.call('workspace.list')
      workspaceBotMap.clear()
      for (const ws of res.workspaces) {
        const identity = extractBotFromWorkspace(ws, trackAllWorkspaces)
        if (identity) {
          workspaceBotMap.set(ws.id, identity)
          botDisplayNames.set(identity.botId, identity.displayName)
        }
      }
      const nowMs = currentTimeMs()
      for (const [termId, entry] of terminalInfoMap.entries()) {
        const wsIdentity = workspaceBotMap.get(entry.workspaceId)
        if (!wsIdentity || nowMs - entry.updatedAt > TERMINAL_INFO_TTL_MS) {
          terminalInfoMap.delete(termId)
          terminalSessionKeyMap.delete(termId)
        } else {
          entry.botId = wsIdentity.botId
          entry.displayName = wsIdentity.displayName
        }
      }
      pruneTerminalInfoMap(nowMs)
      workspaceMapLoaded = true
    } catch {
      // Ignore host errors.
    }
  }

  async function resolveIdentityForWorkspaceId(
    workspaceId: string | null | undefined
  ): Promise<WorkspaceBotIdentity | null> {
    if (!workspaceId) return null
    if (!workspaceMapLoaded) {
      await refreshWorkspaceMap()
    }
    const mapped = workspaceBotMap.get(workspaceId)
    if (mapped) return mapped

    // Throttle fallback workspace.list queries on unknown workspace IDs
    const nowMs = currentTimeMs()
    if (nowMs - lastWorkspaceMissRefreshAt >= WORKSPACE_MISS_THROTTLE_MS) {
      lastWorkspaceMissRefreshAt = nowMs
      await refreshWorkspaceMap()
    }
    return workspaceBotMap.get(workspaceId) ?? null
  }

  function getOrCreateSessions(botId: string): Map<string, SessionStateRecord> {
    let map = botSessions.get(botId)
    if (!map) {
      map = new Map()
      botSessions.set(botId, map)
    }
    return map
  }

  async function scheduleReconcileAllBots(): Promise<void> {
    if (disposed) return
    if (reconcileInFlight) {
      reconcileQueued = true
      await reconcileInFlight
      return
    }
    reconcileInFlight = (async () => {
      try {
        await runReconcileAllBotsOnce()
      } finally {
        reconcileInFlight = null
        if (reconcileQueued && !disposed) {
          reconcileQueued = false
          await scheduleReconcileAllBots()
        }
      }
    })()
    await reconcileInFlight
  }

  async function runReconcileAllBotsOnce(): Promise<void> {
    if (disposed) return
    if (!workspaceMapLoaded) {
      await refreshWorkspaceMap()
    }
    if (disposed) return

    const syncEntries: Array<{ bot: string; displayName: string; state: EffectiveBotState; message?: string }> = []
    const groupedWorkspaces = new Map<string, { displayName: string; wsIds: string[] }>()
    for (const [wsId, identity] of workspaceBotMap.entries()) {
      const existing = groupedWorkspaces.get(identity.botId)
      if (existing) {
        existing.wsIds.push(wsId)
      } else {
        groupedWorkspaces.set(identity.botId, { displayName: identity.displayName, wsIds: [wsId] })
      }
    }

    const startedAt = currentTimeMs()
    for (const [botId, group] of groupedWorkspaces.entries()) {
      if (disposed) return
      const eligible = isBotEligibleForScope(botId, startedAt)
      const queriedSessions = new Map<string, SessionStateRecord>()
      let hadQueryError = false
      for (const wsId of group.wsIds) {
        try {
          const res = await orca.host.call('agents.list', { workspaceId: wsId })
          for (const agent of res.agents ?? []) {
            if (agent.terminalId) {
              recordTerminalBot(agent.terminalId, wsId, {
                botId,
                displayName: group.displayName,
                isOrcaBot: workspaceBotMap.get(wsId)?.isOrcaBot ?? true
              })
            }
            const key = makeSessionKey({
              sessionId: agent.sessionId,
              terminalId: agent.terminalId,
              workspaceId: wsId,
              title: agent.title
            })
            const normalized: EffectiveBotState =
              agent.state === 'working'
                ? 'working'
                : agent.state === 'waiting' || agent.state === 'blocked'
                  ? 'waiting'
                  : 'idle'
            if (normalized !== 'idle') {
              const tombKey = `${botId}|${key}`
              const tombAt = deletedSessionTombstones.get(tombKey)
              // Skip sessions explicitly terminated by live events while `agents.list` was in flight
              if (tombAt !== undefined && tombAt >= startedAt) {
                continue
              }
              const prevEmitted = botSessions.get(botId)?.get(key)?.emitted ?? false
              queriedSessions.set(key, {
                state: normalized,
                updatedAt: agent.stateStartedAt || startedAt,
                emitted: eligible || prevEmitted
              })
            }
          }
        } catch {
          hadQueryError = true
        }
      }

      // Re-read current live map AFTER await and merge newer live events safely
      const currentLive = botSessions.get(botId)
      const effectiveSessions = hadQueryError ? new Map(currentLive ?? queriedSessions) : queriedSessions
      if (!hadQueryError && currentLive) {
        for (const [key, rec] of currentLive.entries()) {
          const existing = effectiveSessions.get(key)
          if (rec.updatedAt >= startedAt && (!existing || rec.updatedAt >= existing.updatedAt)) {
            effectiveSessions.set(key, rec)
          }
        }
      }

      botSessions.set(botId, effectiveSessions)
      const agg = aggregateBotSessions(effectiveSessions)
      if (agg.state !== 'idle' && eligible) {
        for (const rec of effectiveSessions.values()) {
          rec.emitted = true
        }
        syncEntries.push({
          bot: botId,
          displayName: group.displayName,
          state: agg.state,
          message: agg.message
        })
      } else if (!eligible && emittedActiveBots.has(botId)) {
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot: botId,
            displayName: group.displayName,
            state: 'idle',
            timestamp: currentTimeMs() / 1000
          }
        })
        if (res.ok) {
          emittedActiveBots.delete(botId)
        }
      } else if (agg.state === 'idle') {
        emittedActiveBots.delete(botId)
      }
    }

    await dismissIneligibleBots(currentTimeMs())

    const syncRes = await fetchStage('/event', {
      method: 'POST',
      body: {
        type: 'sync',
        source: 'orca',
        focused_bot: focusedBot,
        engaged_bots: getActiveEngagedBotsSec(currentTimeMs()),
        bots: syncEntries
      }
    })
    if (syncRes.ok) {
      for (const entry of syncEntries) {
        emittedActiveBots.add(entry.bot)
      }
    }
  }

  function errorMessageForOutcome(errorKind: StageErrorKind, zh: boolean): string {
    if (errorKind === 'auth_failed') {
      return zh ? '认证令牌失效，请刷新或重装桌宠服务' : 'Auth token rejected — reload or reinstall OrcaPetStage'
    }
    if (errorKind === 'port_conflict') {
      return zh ? `端口被其他服务占用 (${resolveStageBaseUrl()})` : `Port conflict on ${resolveStageBaseUrl()}`
    }
    return zh ? '桌宠服务未运行' : `Local OrcaPetStage service (${resolveStageBaseUrl()}) is offline`
  }

  async function toggleStage(explicitEnabled?: boolean): Promise<StageActionResult> {
    const current = await refreshSnapshot(false, false)
    const zh = current.language === 'zh'
    if (!current.stageOnline) {
      return {
        ok: false,
        message: errorMessageForOutcome(current.errorKind, zh),
        snapshot: current
      }
    }
    const nextEnabled = explicitEnabled === undefined ? !current.enabled : Boolean(explicitEnabled)
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { enabled: nextEnabled }
    })
    const snapshot = await refreshSnapshot(true, false)
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok
        ? nextEnabled
          ? (zh ? '已打开桌宠' : 'Pets shown')
          : (zh ? '已关闭桌宠' : 'Pets hidden')
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function resetPositions(): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/reset-positions', {
      method: 'POST',
      body: {}
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok
        ? (zh ? '已重置到安全停靠位' : 'Reset to safe dock position')
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setDutyBot(nextDuty: string | null): Promise<StageActionResult> {
    const normalized = normalizeBotId(nextDuty)
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { dutyBot: normalized }
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    const label = normalized
      ? (botDisplayNames.get(normalized) ?? prettifyBotName(normalized))
      : (zh ? '无' : 'None')
    return {
      ok,
      message: ok ? (zh ? `已设为 ${label}` : `Duty bot: ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setBotPet(botId: string, petId: string | null): Promise<StageActionResult> {
    const normalized = normalizeBotId(botId)
    const zh = lastSnapshot.language === 'zh'
    if (!normalized) {
      return { ok: false, message: zh ? '无效角色 ID' : 'Invalid bot ID', snapshot: lastSnapshot }
    }
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: {
        botPets: {
          [normalized]: petId ?? null
        }
      }
    })
    const snapshot = await refreshSnapshot(true, false)
    const ok = res.ok && Boolean(res.data?.ok)
    const botLabel = botDisplayNames.get(normalized) ?? prettifyBotName(normalized)
    return {
      ok,
      message: ok
        ? petId
          ? (zh ? `已更新 ${botLabel}` : `Updated ${botLabel}`)
          : (zh ? `${botLabel} 已恢复自动匹配` : `Reset ${botLabel} to Auto`)
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setTrackAllWorkspaces(nextVal: boolean): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { trackAllWorkspaces: nextVal }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      trackAllWorkspaces = nextVal
      workspaceMapLoaded = false
      await refreshWorkspaceMap()
      await scheduleReconcileAllBots()
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    return {
      ok,
      message: ok
        ? nextVal
          ? (zh ? '已包含代码工作区' : 'Tracking all workspaces')
          : (zh ? '仅跟踪 Bot 工作区' : 'Tracking bot workspaces only')
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setShowDiscoveredBots(nextVal: boolean): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { showDiscoveredBots: nextVal }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      showDiscoveredBots = nextVal
      if (!nextVal) {
        await dismissIneligibleBots()
      }
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    return {
      ok,
      message: ok
        ? nextVal
          ? (zh ? '已开启全员常驻' : 'Keep all on stage enabled')
          : (zh ? '已改为按需出场' : 'On-demand appearance enabled')
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setAppearanceScope(nextScopeRaw: AppearanceScope): Promise<StageActionResult> {
    const nextScope = normalizeAppearanceScope(nextScopeRaw)
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { appearanceScope: nextScope }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      appearanceScope = nextScope
      await dismissIneligibleBots()
      await scheduleReconcileAllBots()
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const label =
      nextScope === 'engaged'
        ? (zh ? '近期互动' : 'Recent')
        : nextScope === 'focused'
          ? (zh ? '仅当前窗口' : 'Focused Only')
          : (zh ? '全部工作' : 'All Activity')
    return {
      ok,
      message: ok ? (zh ? `触发：${label}` : `Trigger: ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setHostMode(nextModeRaw: HostMode): Promise<StageActionResult> {
    const nextMode = normalizeHostMode(nextModeRaw)
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { hostMode: nextMode }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      hostMode = nextMode
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const label =
      nextMode === 'orca'
        ? (zh ? '仅 Orca' : 'Orca Only')
        : nextMode === 'standalone'
          ? (zh ? '独立停靠' : 'Standalone')
          : (zh ? '主流桌面端' : 'Desktop Agents')
    return {
      ok,
      message: ok ? (zh ? `宿主模式：${label}` : `Host Mode: ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setDockEdge(nextEdgeRaw: DockEdge): Promise<StageActionResult> {
    const nextEdge = normalizeDockEdge(nextEdgeRaw)
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { dockEdge: nextEdge }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      dockEdge = nextEdge
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const label =
      nextEdge === 'auto'
        ? (zh ? '自动贴边' : 'Auto Edge')
        : nextEdge === 'bottom-left'
          ? (zh ? '左下角' : 'Bottom Left')
          : nextEdge === 'bottom-right'
            ? (zh ? '右下角' : 'Bottom Right')
            : (zh ? '输入框上方' : 'Above Composer')
    return {
      ok,
      message: ok ? (zh ? `停靠位置：${label}` : `Dock: ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setClickVoice(nextVal: boolean): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { ttsSpeakEnabled: nextVal }
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      ttsSpeakEnabled = nextVal
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    return {
      ok,
      message: ok
        ? nextVal
          ? (zh ? '已开启点击发声' : 'Click voice enabled')
          : (zh ? '已关闭点击发声' : 'Click voice muted')
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function setConfigPatch(input: StageConfigPatch): Promise<StageActionResult> {
    const patch = pickSafeConfigPatch(input)
    if (Object.keys(patch).length === 0) {
      const snapshot = await refreshSnapshot(false, false)
      const zh = snapshot.language === 'zh'
      return { ok: false, message: zh ? '无有效配置项' : 'No valid settings', snapshot }
    }
    const res = await fetchStage<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: patch
    })
    const ok = res.ok && Boolean(res.data?.ok)
    if (ok) {
      if (patch.edgePeekEnabled !== undefined) edgePeekEnabled = patch.edgePeekEnabled
      if (patch.hideInFullscreen !== undefined) hideInFullscreen = patch.hideInFullscreen
      if (patch.optionPassthroughEnabled !== undefined) optionPassthroughEnabled = patch.optionPassthroughEnabled
      if (patch.askingSoundEnabled !== undefined) askingSoundEnabled = patch.askingSoundEnabled
      if (patch.doneSoundEnabled !== undefined) doneSoundEnabled = patch.doneSoundEnabled
      if (patch.interactionEffectsEnabled !== undefined) interactionEffectsEnabled = patch.interactionEffectsEnabled
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    return {
      ok,
      message: ok ? (zh ? '已更新' : 'Updated') : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function unhideBot(botId: string): Promise<StageActionResult> {
    const normalized = normalizeBotId(botId)
    const zh = lastSnapshot.language === 'zh'
    if (!normalized) {
      return { ok: false, message: zh ? '无效角色 ID' : 'Invalid bot ID', snapshot: lastSnapshot }
    }
    const res = await fetchStage<{ ok?: boolean }>('/pet/action', {
      method: 'POST',
      body: { action: 'show', bot: normalized }
    })
    const snapshot = await refreshSnapshot(true, false)
    const ok = res.ok && Boolean(res.data?.ok)
    const label = botDisplayNames.get(normalized) ?? prettifyBotName(normalized)
    return {
      ok,
      message: ok ? (zh ? `已恢复显示 ${label}` : `Shown ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function showAllHidden(): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/pet/action', {
      method: 'POST',
      body: { action: 'show-all' }
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok ? (zh ? '已恢复全部隐藏角色' : 'All hidden pets restored') : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function unpinBot(botId: string): Promise<StageActionResult> {
    const normalized = normalizeBotId(botId)
    const zh = lastSnapshot.language === 'zh'
    if (!normalized) {
      return { ok: false, message: zh ? '无效角色 ID' : 'Invalid bot ID', snapshot: lastSnapshot }
    }
    const res = await fetchStage<{ ok?: boolean }>('/pet/action', {
      method: 'POST',
      body: { action: 'free-roam', bot: normalized }
    })
    const snapshot = await refreshSnapshot(true, false)
    const ok = res.ok && Boolean(res.data?.ok)
    const label = botDisplayNames.get(normalized) ?? prettifyBotName(normalized)
    return {
      ok,
      message: ok ? (zh ? `${label} 已取消固定` : `Unpinned ${label}`) : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function runDemo(): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/simulate', {
      method: 'POST',
      body: { action: 'demo' }
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok ? (zh ? '已触发演示' : 'Demo started') : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function clearBubbles(): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/simulate', {
      method: 'POST',
      body: { action: 'clear-bubbles' }
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok ? (zh ? '已清空气泡' : 'Bubbles cleared') : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  async function reloadStageAssets(): Promise<StageActionResult> {
    const res = await fetchStage<{ ok?: boolean }>('/reload', { method: 'POST', body: {} })
    if (res.ok) {
      await refreshWorkspaceMap()
      await scheduleReconcileAllBots()
    }
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && Boolean(res.data?.ok)
    return {
      ok,
      message: ok
        ? (zh ? `已刷新 ${snapshot.discoveredBots.length} 个角色、${snapshot.discoveredPetsCount} 套皮肤` : `Reloaded ${snapshot.discoveredBots.length} bot(s), ${snapshot.discoveredPetsCount} skin(s)`)
        : errorMessageForOutcome(res.errorKind, zh),
      snapshot
    }
  }

  // Commands
  orca.commands.register('orca-pet-stage.toggle', async () => {
    const res = await toggleStage()
    return res.message
  })

  orca.commands.register('orca-pet-stage.resetPositions', async () => {
    const res = await resetPositions()
    return res.message
  })

  orca.commands.register('orca-pet-stage.demo', async () => {
    const res = await runDemo()
    return res.message
  })

  orca.commands.register('orca-pet-stage.clear', async () => {
    const res = await clearBubbles()
    return res.message
  })

  // Panel RPC handlers
  orca.panels.handle('stage.status', async () => refreshSnapshot(false))
  orca.panels.handle('stage.toggle', async (input) => toggleStage(input?.enabled))
  orca.panels.handle('stage.resetPositions', async () => resetPositions())
  orca.panels.handle('stage.setDutyBot', async (input) => setDutyBot(input?.dutyBot ?? null))
  orca.panels.handle('stage.setBotPet', async (input) => setBotPet(input.botId, input.petId))
  orca.panels.handle('stage.setTrackAllWorkspaces', async (input) => setTrackAllWorkspaces(Boolean(input.trackAllWorkspaces)))
  orca.panels.handle('stage.setShowDiscoveredBots', async (input) => setShowDiscoveredBots(Boolean(input.showDiscoveredBots)))
  orca.panels.handle('stage.setAppearanceScope', async (input) => setAppearanceScope(input.appearanceScope))
  orca.panels.handle('stage.setHostMode', async (input) => setHostMode(input.hostMode))
  orca.panels.handle('stage.setDockEdge', async (input) => setDockEdge(input.dockEdge))
  orca.panels.handle('stage.setClickVoice', async (input) => setClickVoice(Boolean(input.ttsSpeakEnabled)))
  orca.panels.handle('stage.setConfig', async (input) => setConfigPatch(input))
  orca.panels.handle('stage.unhideBot', async (input) => unhideBot(input.botId))
  orca.panels.handle('stage.showAllHidden', async () => showAllHidden())
  orca.panels.handle('stage.unpinBot', async (input) => unpinBot(input.botId))
  orca.panels.handle('stage.demo', async () => runDemo())
  orca.panels.handle('stage.clear', async () => clearBubbles())
  orca.panels.handle('stage.reload', async () => reloadStageAssets())

  // Initial state hydration BEFORE subscribing to live host events
  const initialSnap = await refreshSnapshot(false, false)
  if (disposed) return
  for (const active of initialSnap.activeBots) {
    emittedActiveBots.add(active.bot)
  }
  await refreshWorkspaceMap()
  if (disposed) return
  try {
    const ctx = await orca.host.call('workspace.readContext')
    if (disposed) return
    focusedWorkspaceId = ctx?.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(focusedWorkspaceId)
    if (disposed) return
    recordWorkspaceTerminals(focusedWorkspaceId, identity, ctx?.terminals)
    focusedBot = identity?.botId ?? null
    const initNow = currentTimeMs()
    if (focusedBot) {
      markBotEngaged(focusedBot, initNow)
    }
    await syncFocusToStage()
  } catch {
    // Ignore.
  }

  if (disposed) return

  // Events
  const subWorkspace = orca.events.on('workspace.changed', async ({ context }) => {
    if (disposed) return
    const nowMs = currentTimeMs()
    const nextWorkspaceId = context?.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(nextWorkspaceId)
    if (disposed) return
    recordWorkspaceTerminals(nextWorkspaceId, identity, context?.terminals)
    const nextBot = identity?.botId ?? null

    if (nextWorkspaceId === focusedWorkspaceId && nextBot === focusedBot) {
      return
    }

    const prevFocused = focusedBot
    if (prevFocused && prevFocused !== nextBot) {
      markBotEngaged(prevFocused, nowMs)
    }
    focusedWorkspaceId = nextWorkspaceId
    focusedBot = nextBot
    if (focusedBot) {
      markBotEngaged(focusedBot, nowMs)
    }
    await syncFocusToStage()
    if (appearanceScope === 'focused') {
      await dismissIneligibleBots(nowMs)
    }
    if (focusedBot) {
      const focusedSessions = botSessions.get(focusedBot)
      const agg = aggregateBotSessions(focusedSessions)
      if (agg.state === 'working' || agg.state === 'waiting') {
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot: focusedBot,
            displayName: identity?.displayName ?? botDisplayNames.get(focusedBot) ?? prettifyBotName(focusedBot),
            state: agg.state,
            timestamp: nowMs / 1000
          }
        })
        if (res.ok) {
          if (focusedSessions) {
            for (const rec of focusedSessions.values()) {
              rec.emitted = true
            }
          }
          emittedActiveBots.add(focusedBot)
        }
      }
    }
    await refreshSnapshot(true)
  })
  activeDisposables.push(subWorkspace)

  const subCreated = orca.events.on('workspace.created', async () => {
    if (disposed) return
    await refreshWorkspaceMap()
  })
  activeDisposables.push(subCreated)

  const subRemoved = orca.events.on('workspace.removed', async () => {
    if (disposed) return
    await refreshWorkspaceMap()
  })
  activeDisposables.push(subRemoved)

  const subAgent = orca.events.on('agent.status.changed', async (payload) => {
    if (disposed) return
    const wsId = payload.workspaceListId ?? payload.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(wsId)
    if (disposed || !identity) return
    recordTerminalBot(payload.terminalId, wsId, identity)

    const bot = identity.botId
    const displayName = identity.displayName
    const sessionKey = makeSessionKey({
      sessionId: payload.sessionId,
      terminalId: payload.terminalId,
      paneKey: payload.paneKey,
      workspaceId: wsId
    })
    if (payload.terminalId) {
      terminalSessionKeyMap.set(payload.terminalId, sessionKey)
    }
    const perSessionCounterKey = toolCounterKey(bot, sessionKey, payload.terminalId)
    const sessions = getOrCreateSessions(bot)
    const wallNow = currentTimeMs()
    const eventNow = payload.receivedAt || wallNow
    const outcome = payload.mainAgent?.outcome
    const stateStartedAt = payload.mainAgent?.stateStartedAt
    const inStartupGrace = wallNow - activatedAt < STARTUP_GRACE_MS
    const isStaleDone =
      typeof stateStartedAt === 'number' &&
      Number.isFinite(stateStartedAt) &&
      eventNow - stateStartedAt > STALE_DONE_THRESHOLD_MS

    const eligible = isBotEligibleForScope(bot, wallNow)
    const prevRecord = sessions.get(sessionKey)
    const hadSession = prevRecord !== undefined
    const wasSessionEmitted = prevRecord?.emitted === true

    if (payload.state === 'working' || payload.state === 'waiting' || payload.state === 'blocked') {
      const incoming: EffectiveBotState = payload.state === 'working' ? 'working' : 'waiting'
      deletedSessionTombstones.delete(`${bot}|${sessionKey}`)
      sessions.set(sessionKey, {
        state: incoming,
        updatedAt: eventNow,
        emitted: eligible || wasSessionEmitted
      })
      if (eligible) {
        const agg = aggregateBotSessions(sessions)
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        if (res.ok) {
          emittedActiveBots.add(bot)
        }
        await refreshSnapshot(true)
      }
      return
    }

    // Terminal / non-active transitions
    sessions.delete(sessionKey)
    deletedSessionTombstones.set(`${bot}|${sessionKey}`, wallNow)
    const agg = aggregateBotSessions(sessions)

    if (outcome === 'failure') {
      const allowFailed =
        hadSession && wasSessionEmitted && !inStartupGrace && !isStaleDone && (eligible || emittedActiveBots.has(bot))
      if (allowFailed) {
        // Preserve parallel `working` OR `waiting` sessions instead of clobbering them with `failed`
        const stateToEmit = agg.state === 'working' ? 'working' : agg.state === 'waiting' ? 'waiting' : 'failed'
        const turn = turnToolCounter.consumeTurn(perSessionCounterKey)
        if (stateToEmit === 'failed') {
          lastActivityByBot.delete(bot)
        }
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: stateToEmit,
            outcome: stateToEmit === 'failed' ? 'failure' : undefined,
            ...(stateToEmit === 'failed' ? { tool_count: turn.toolCount, big_task: turn.bigTask } : {}),
            timestamp: eventNow / 1000
          }
        })
        if (res.ok && stateToEmit === 'failed') {
          emittedActiveBots.delete(bot)
        }
        await refreshSnapshot(true)
      } else if (hadSession && emittedActiveBots.has(bot)) {
        turnToolCounter.reset(perSessionCounterKey)
        if (agg.state === 'idle') {
          lastActivityByBot.delete(bot)
        }
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        if (res.ok && agg.state === 'idle') {
          emittedActiveBots.delete(bot)
        }
        await refreshSnapshot(true)
      } else {
        turnToolCounter.reset(perSessionCounterKey)
        if (agg.state === 'idle') {
          lastActivityByBot.delete(bot)
        }
      }
      return
    }

    if (outcome && IGNORED_DONE_OUTCOMES.has(outcome)) {
      turnToolCounter.reset(perSessionCounterKey)
      if (agg.state === 'idle') {
        lastActivityByBot.delete(bot)
      }
      if (hadSession && emittedActiveBots.has(bot)) {
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        if (res.ok && agg.state === 'idle') {
          emittedActiveBots.delete(bot)
        }
        await refreshSnapshot(true)
      }
      return
    }

    const allowDone =
      hadSession &&
      wasSessionEmitted &&
      !inStartupGrace &&
      !isStaleDone &&
      (eligible || emittedActiveBots.has(bot))

    if (agg.state === 'idle') {
      if (allowDone) {
        const turn = turnToolCounter.consumeTurn(perSessionCounterKey)
        lastActivityByBot.delete(bot)
        const res = await fetchStage('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            source: 'orca',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: 'done',
            outcome: outcome ?? 'success',
            tool_count: turn.toolCount,
            big_task: turn.bigTask,
            timestamp: eventNow / 1000
          }
        })
        if (res.ok) {
          emittedActiveBots.delete(bot)
        }
        await refreshSnapshot(true)
      } else {
        turnToolCounter.reset(perSessionCounterKey)
        lastActivityByBot.delete(bot)
        if (hadSession && emittedActiveBots.has(bot)) {
          const res = await fetchStage('/event', {
            method: 'POST',
            body: {
              type: 'agent.status',
              source: 'orca',
              bot,
              displayName,
              session_id: payload.sessionId ?? null,
              state: 'idle',
              timestamp: eventNow / 1000
            }
          })
          if (res.ok) {
            emittedActiveBots.delete(bot)
          }
          await refreshSnapshot(true)
        }
      }
    } else if (hadSession && wasSessionEmitted && (eligible || emittedActiveBots.has(bot))) {
      turnToolCounter.reset(perSessionCounterKey)
      await fetchStage('/event', {
        method: 'POST',
        body: {
          type: 'agent.status',
          source: 'orca',
          bot,
          displayName,
          session_id: payload.sessionId ?? null,
          state: agg.state,
          timestamp: eventNow / 1000
        }
      })
      await refreshSnapshot(true)
    }
  })
  activeDisposables.push(subAgent)

  // Hooks: strictly synchronous immediate return; all HTTP delivery is microtask fire-and-forget.
  const hookToolBefore = orca.hooks.on('agent.tool.before', (event, next) => {
    try {
      if (!disposed) {
        const identity = resolveBotForHookEvent({
          workspaceId: event.workspaceId,
          terminalId: event.terminalId
        })
        if (identity) {
          const wallNow = currentTimeMs()
          const classified = classifyToolActivity(event.tool, event.input)
          if (classified) {
            const toolCount = turnToolCounter.increment(toolCounterKey(identity.botId, null, event.terminalId))
            lastActivityByBot.set(identity.botId, classified.activity)
            if (isBotEligibleForScope(identity.botId, wallNow)) {
              const eventBody: Record<string, unknown> = {
                type: 'agent.status',
                source: 'orca',
                bot: identity.botId,
                displayName: identity.displayName,
                state: classified.activity === 'asking' ? 'waiting' : 'working',
                activity: classified.activity,
                tool: classified.tool,
                tool_count: toolCount,
                host_app: 'orca',
                timestamp: wallNow / 1000
              }
              if (classified.isAsyncAsk) {
                eventBody.async_ask_ts = wallNow / 1000
              }
              scheduleHookTask(async () => {
                const res = await fetchStage('/event', {
                  method: 'POST',
                  body: eventBody
                })
                if (res.ok && !disposed) {
                  emittedActiveBots.add(identity.botId)
                }
              })
            }
          }

          const interaction = detectInteractionFromTool({
            tool: event.tool,
            input: event.input,
            senderBot: identity.botId
          })
          if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
            emitInteractionFireAndForget(interaction)
          }
        }
      }
    } catch {
      // Never block or throw inside a host hook.
    }
    return next(event)
  })
  activeDisposables.push(hookToolBefore)

  const hookToolAfter = orca.hooks.on('agent.tool.after', (event) => {
    try {
      if (disposed) return
      const identity = resolveBotForHookEvent({
        workspaceId: event.workspaceId,
        terminalId: event.terminalId
      })
      if (!identity) return
      const wallNow = currentTimeMs()
      const interaction = detectInteractionFromTool({
        tool: event.tool,
        input: event.input,
        senderBot: identity.botId
      })
      if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
        emitInteractionFireAndForget(interaction)
      }
    } catch {
      // Observe-only hook; swallow errors.
    }
  })
  activeDisposables.push(hookToolAfter)

  const hookPromptBefore = orca.hooks.on('agent.prompt.before', (event, next) => {
    try {
      if (!disposed) {
        const identity = resolveBotForHookEvent({ terminalId: event.terminalId })
        if (identity) {
          const wallNow = currentTimeMs()
          if (isCompactPrompt(event.prompt)) {
            emitCompactPromptFireAndForget(identity, wallNow, event.terminalId)
          }
          if (event.inputKind === 'orchestration') {
            const interaction = detectInteractionFromPrompt({
              prompt: event.prompt,
              inputKind: event.inputKind,
              recipientBot: identity.botId
            })
            if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
              emitInteractionFireAndForget(interaction)
            }
          }
        }
      }
    } catch {
      // Never block or throw inside a host hook.
    }
    return next(event)
  })
  activeDisposables.push(hookPromptBefore)

  const hookTerminalSend = orca.hooks.on('terminal.send', (event, next) => {
    try {
      if (!disposed) {
        const identity = resolveBotForHookEvent({ terminalId: event.terminalId })
        if (identity) {
          const wallNow = currentTimeMs()
          if (event.inputKind === 'orchestration') {
            const interaction = detectInteractionFromPrompt({
              prompt: event.text,
              inputKind: event.inputKind,
              recipientBot: identity.botId
            })
            if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
              emitInteractionFireAndForget(interaction)
            }
          } else if (isCompactPrompt(event.text)) {
            emitCompactPromptFireAndForget(identity, wallNow, event.terminalId)
          }
        }
      }
    } catch {
      // Never block or throw inside a host hook.
    }
    return next(event)
  })
  activeDisposables.push(hookTerminalSend)

  await scheduleReconcileAllBots()
  await refreshSnapshot(true, false)

  statusTimer = setInterval(() => {
    if (disposed) return
    void refreshSnapshot(false)
  }, STATUS_POLL_MS)
  if (typeof statusTimer === 'object' && statusTimer !== null && 'unref' in statusTimer) {
    statusTimer.unref()
  }

  reconcileTimer = setInterval(() => {
    if (disposed) return
    void scheduleReconcileAllBots().then(() => refreshSnapshot(false))
  }, RECONCILE_POLL_MS)
  if (typeof reconcileTimer === 'object' && reconcileTimer !== null && 'unref' in reconcileTimer) {
    reconcileTimer.unref()
  }
}

function cleanup(): void {
  if (statusTimer) {
    clearInterval(statusTimer)
    statusTimer = null
  }
  if (reconcileTimer) {
    clearInterval(reconcileTimer)
    reconcileTimer = null
  }
  for (const item of activeDisposables) {
    try {
      item.dispose()
    } catch {
      // Ignore dispose errors.
    }
  }
  activeDisposables = []
}

export function deactivate(): void {
  cleanup()
}
