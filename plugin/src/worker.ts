import { existsSync } from 'node:fs'
import { join } from 'node:path'
import type { OrcaWorkerApi } from 'orca/worker'
import type {
  AppearanceScope,
  DiscoveredBot,
  DiscoveredPet,
  StageActionResult,
  StageActiveBot,
  StagePanelSnapshot
} from './protocol'

const STAGE_BASE_URL = (process.env.ORCA_PET_STAGE_URL || 'http://127.0.0.1:19882').replace(/\/+$/, '')
const HTTP_TIMEOUT_MS = 1000
const RECONCILE_POLL_MS = 10000
const STATUS_POLL_MS = 2000
const STARTUP_GRACE_MS = 3000
const STALE_DONE_THRESHOLD_MS = 60_000
const DEFAULT_ENGAGED_WINDOW_SEC = 600
const DEFAULT_MAX_CONCURRENT_PETS = 3

const GENERIC_BOT_PATH_RE = /[\\/]\.orca[\\/]bots[\\/]([^\\/]+)(?:[\\/]|$)/i
const IGNORED_DONE_OUTCOMES = new Set(['cancellation', 'interruption', 'superseded', 'unconfirmed'])

let clockFn: () => number = () => Date.now()

export function setClockForTesting(fn: (() => number) | null): void {
  clockFn = fn ?? (() => Date.now())
}

function currentTimeMs(): number {
  return clockFn()
}

export function normalizeAppearanceScope(raw: string | null | undefined): AppearanceScope {
  const lower = (raw ?? '').trim().toLowerCase()
  if (lower === 'focused' || lower === 'focused_only' || lower === 'focused-only') {
    return 'focused'
  }
  if (lower === 'all' || lower === 'all_activity' || lower === 'all-activity') {
    return 'all'
  }
  return 'engaged'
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

interface SessionStateRecord {
  state: EffectiveBotState
  message?: string
  updatedAt: number
  emitted: boolean
}

interface StageStateResponse {
  ok?: boolean
  visible?: boolean
  visibility_reason?: string
  focused_bot?: string | null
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
  engaged_window_sec?: number
  max_concurrent_pets?: number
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
    engaged_window_sec?: number
    engagedWindowSec?: number
    max_concurrent_pets?: number
    maxConcurrentPets?: number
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
    bubble_text?: string | null
    bubble_kind?: string | null
    bubble_from_tts?: boolean
  }>
}

let activeDisposables: Disposable[] = []
let statusTimer: ReturnType<typeof setInterval> | null = null
let reconcileTimer: ReturnType<typeof setInterval> | null = null

export function normalizeBotId(raw: string | null | undefined): string | null {
  if (!raw) return null
  const trimmed = raw.trim().toLowerCase()
  if (!trimmed || trimmed === 'none' || trimmed === 'null' || trimmed === '__none__') {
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

export function extractBotFromWorkspace(
  ws: { id?: string; name?: string | null; path?: string | null },
  trackAllWorkspaces: boolean
): WorkspaceBotIdentity | null {
  const pathStr = ws.path ?? ''
  const botMatch = GENERIC_BOT_PATH_RE.exec(pathStr)
  if (botMatch) {
    const botId = normalizeBotId(botMatch[1])
    if (!botId) return null
    // Exclude Orca bot-group directories (e.g. ~/.orca/bots/group-*) which are not individual bots.
    if (botId.startsWith('group-')) return null
    // When the matched directory exists locally, require a valid bot.json so helper/asset folders are skipped.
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

async function fetchStageJson<T>(
  path: string,
  options?: { method?: 'GET' | 'POST'; body?: unknown; timeoutMs?: number }
): Promise<T | null> {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), options?.timeoutMs ?? HTTP_TIMEOUT_MS)
  try {
    const method = options?.method ?? 'GET'
    const res = await fetch(`${STAGE_BASE_URL}${path}`, {
      method,
      headers: options?.body !== undefined ? { 'Content-Type': 'application/json' } : undefined,
      body: options?.body !== undefined ? JSON.stringify(options.body) : undefined,
      signal: controller.signal
    })
    const text = await res.text()
    if (!text) return null
    return JSON.parse(text) as T
  } catch {
    return null
  } finally {
    clearTimeout(timer)
  }
}

export default async function activate(orca: OrcaWorkerApi): Promise<void> {
  cleanup()

  const workspaceBotMap = new Map<string, WorkspaceBotIdentity>()
  const botDisplayNames = new Map<string, string>()
  const botSessions = new Map<string, Map<string, SessionStateRecord>>()
  const lastEngagedAt = new Map<string, number>()
  const emittedActiveBots = new Set<string>()
  const activatedAt = currentTimeMs()
  let workspaceMapLoaded = false
  let trackAllWorkspaces = process.env.ORCA_PET_STAGE_TRACK_ALL === '1'
  let showDiscoveredBots = false
  let dutyBot: string | null = null
  let appearanceScope: AppearanceScope = 'engaged'
  let engagedWindowSec = DEFAULT_ENGAGED_WINDOW_SEC
  let maxConcurrentPets = DEFAULT_MAX_CONCURRENT_PETS
  let focusedWorkspaceId: string | null = null
  let focusedBot: string | null = null
  let lastSnapshot: StagePanelSnapshot = buildOfflineSnapshot(null)
  let disposed = false

  function markBotEngaged(botId: string | null, nowMs: number = currentTimeMs()): void {
    if (!botId) return
    lastEngagedAt.set(botId, nowMs)
  }

  function pruneExpiredEngagements(nowMs: number = currentTimeMs()): void {
    const windowMs = engagedWindowSec * 1000
    for (const [botId, engagedAt] of lastEngagedAt.entries()) {
      if (nowMs - engagedAt > windowMs) {
        lastEngagedAt.delete(botId)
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
        emittedActiveBots.delete(botId)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot: botId,
            displayName: botDisplayNames.get(botId) ?? prettifyBotName(botId),
            state: 'idle',
            timestamp: nowMs / 1000
          }
        })
      }
    }
  }

  function buildOfflineSnapshot(focused: string | null): StagePanelSnapshot {
    return {
      stageOnline: false,
      visible: false,
      visibilityReason: 'stage_offline',
      enabled: true,
      dutyBot,
      spriteScale: 1.0,
      bubbleDurationSec: 7.0,
      language: 'en',
      trackAllWorkspaces,
      showDiscoveredBots,
      appearanceScope,
      engagedWindowSec,
      maxConcurrentPets,
      discoveredPetsCount: 0,
      usingProceduralFallback: true,
      ttsConfigured: false,
      ttsOnline: false,
      ttsSpeakConfigured: false,
      focusedBot: focused,
      activeCount: 0,
      hiddenBots: [],
      activeBots: [],
      discoveredBots: [],
      discoveredPets: []
    }
  }

  function buildSnapshot(stateJson: StageStateResponse | null): StagePanelSnapshot {
    if (!stateJson?.ok) {
      return buildOfflineSnapshot(focusedBot)
    }

    const cfg = stateJson.config
    const enabled = cfg?.enabled ?? true
    dutyBot = normalizeBotId(cfg?.dutyBot ?? cfg?.duty_bot ?? null)
    showDiscoveredBots = Boolean(cfg?.showDiscoveredBots ?? cfg?.show_discovered_bots ?? showDiscoveredBots)
    appearanceScope = normalizeAppearanceScope(
      cfg?.appearanceScope ?? cfg?.appearance_scope ?? stateJson.appearance_scope ?? appearanceScope
    )
    engagedWindowSec = Number(
      cfg?.engagedWindowSec ?? cfg?.engaged_window_sec ?? stateJson.engaged_window_sec ?? engagedWindowSec
    )
    maxConcurrentPets = Number(
      cfg?.maxConcurrentPets ?? cfg?.max_concurrent_pets ?? stateJson.max_concurrent_pets ?? maxConcurrentPets
    )
    const nextTrackAll = Boolean(cfg?.trackAllWorkspaces ?? cfg?.track_all_workspaces ?? trackAllWorkspaces)
    if (nextTrackAll !== trackAllWorkspaces) {
      trackAllWorkspaces = nextTrackAll
      workspaceMapLoaded = false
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
        bubbleText: raw.bubble_text ?? null,
        bubbleKind: raw.bubble_kind ?? null,
        bubbleFromTTS: Boolean(raw.bubble_from_tts)
      })
    }

    const discoveredPetsCount = Number(stateJson.discovered_pets_count ?? discoveredPets.length)
    return {
      stageOnline: true,
      visible: Boolean(stateJson.visible),
      visibilityReason: String(stateJson.visibility_reason ?? 'ok'),
      enabled,
      dutyBot,
      spriteScale: Number(cfg?.spriteScale ?? cfg?.sprite_scale ?? 1.0),
      bubbleDurationSec: Number(cfg?.bubbleDurationSec ?? cfg?.bubble_duration_sec ?? 7.0),
      language: cfg?.language === 'zh' ? 'zh' : 'en',
      trackAllWorkspaces,
      showDiscoveredBots,
      appearanceScope,
      engagedWindowSec,
      maxConcurrentPets,
      discoveredPetsCount,
      usingProceduralFallback: Boolean(stateJson.using_procedural_fallback ?? discoveredPetsCount === 0),
      ttsConfigured: Boolean(stateJson.tts_configured),
      ttsOnline: Boolean(stateJson.tts_online),
      ttsSpeakConfigured: Boolean(stateJson.tts_speak_configured),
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
    let text = zh ? '桌宠' : 'Pets'
    let tone: 'neutral' | 'accent' | 'warning' | 'danger' | 'success' = 'neutral'
    let tooltip = zh ? '点击开关桌宠' : 'Click to toggle pixel pets'

    if (!snap.stageOnline) {
      text = zh ? '桌宠未连' : 'Pets Offline'
      tone = 'warning'
      tooltip = zh ? `桌宠服务未响应 (${STAGE_BASE_URL})` : `OrcaPetStage (${STAGE_BASE_URL}) is offline`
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

  async function refreshSnapshot(pushToPanels = false): Promise<StagePanelSnapshot> {
    const stateJson = await fetchStageJson<StageStateResponse>('/state')
    const snap = buildSnapshot(stateJson)
    const changed = JSON.stringify(snap) !== JSON.stringify(lastSnapshot)

    lastSnapshot = snap
    await updateStatusBar(snap)
    if (pushToPanels || changed) {
      pushSnapshotToPanels(snap)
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
    await refreshWorkspaceMap()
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

  async function reconcileAllBots(): Promise<void> {
    if (disposed) return
    if (!workspaceMapLoaded) {
      await refreshWorkspaceMap()
    }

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

    const now = currentTimeMs()
    for (const [botId, group] of groupedWorkspaces.entries()) {
      const prevSessions = botSessions.get(botId)
      const eligible = isBotEligibleForScope(botId, now)
      const sessions = new Map<string, SessionStateRecord>()
      let hadQueryError = false
      for (const wsId of group.wsIds) {
        try {
          const res = await orca.host.call('agents.list', { workspaceId: wsId })
          for (const agent of res.agents ?? []) {
            const key = agent.sessionId || agent.terminalId || `${wsId}:${agent.title ?? 'agent'}`
            const normalized: EffectiveBotState =
              agent.state === 'working'
                ? 'working'
                : agent.state === 'waiting' || agent.state === 'blocked'
                  ? 'waiting'
                  : 'idle'
            if (normalized !== 'idle') {
              const prevEmitted = prevSessions?.get(key)?.emitted ?? false
              sessions.set(key, {
                state: normalized,
                updatedAt: agent.stateStartedAt || now,
                emitted: eligible || prevEmitted
              })
            }
          }
        } catch {
          hadQueryError = true
        }
      }
      // Preserve previously known active sessions if agents.list transiently failed,
      // and preserve any newer live events that arrived while agents.list was in flight.
      const effectiveSessions = hadQueryError ? new Map(prevSessions ?? sessions) : sessions
      if (!hadQueryError && prevSessions) {
        for (const [key, rec] of prevSessions.entries()) {
          if (rec.updatedAt >= now && !effectiveSessions.has(key)) {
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
        emittedActiveBots.add(botId)
        syncEntries.push({
          bot: botId,
          displayName: group.displayName,
          state: agg.state,
          message: agg.message
        })
      } else if (!eligible && emittedActiveBots.has(botId)) {
        emittedActiveBots.delete(botId)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot: botId,
            displayName: group.displayName,
            state: 'idle',
            timestamp: now / 1000
          }
        })
      } else if (agg.state === 'idle') {
        emittedActiveBots.delete(botId)
      }
    }

    // Dismiss any previously emitted bots whose workspace is no longer tracked (e.g. trackAllWorkspaces toggled off)
    await dismissIneligibleBots(now)

    await fetchStageJson('/event', {
      method: 'POST',
      body: {
        type: 'sync',
        focused_bot: focusedBot,
        engaged_bots: getActiveEngagedBotsSec(now),
        bots: syncEntries
      }
    })
  }

  async function toggleStage(explicitEnabled?: boolean): Promise<StageActionResult> {
    const current = await refreshSnapshot(false)
    const zh = current.language === 'zh'
    if (!current.stageOnline) {
      return {
        ok: false,
        message: zh ? '桌宠服务未运行' : `Local OrcaPetStage service (${STAGE_BASE_URL}) is offline`,
        snapshot: current
      }
    }
    const nextEnabled = explicitEnabled === undefined ? !current.enabled : Boolean(explicitEnabled)
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { enabled: nextEnabled }
    })
    const snapshot = await refreshSnapshot(true)
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok
        ? nextEnabled
          ? (zh ? '已打开桌宠' : 'Pets shown')
          : (zh ? '已关闭桌宠' : 'Pets hidden')
        : (zh ? '切换失败' : 'Failed to update visibility'),
      snapshot
    }
  }

  async function resetPositions(): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/reset-positions', {
      method: 'POST',
      body: {}
    })
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok
        ? (zh ? '已重置位置并显示全部' : 'Positions reset and all pets shown')
        : (zh ? '重置失败' : 'Failed to reset positions'),
      snapshot
    }
  }

  async function setDutyBot(dutyBot: string | null): Promise<StageActionResult> {
    const normalized = normalizeBotId(dutyBot)
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { dutyBot: normalized }
    })
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    const label = normalized
      ? (botDisplayNames.get(normalized) ?? prettifyBotName(normalized))
      : (zh ? '无' : 'None')
    return {
      ok,
      message: ok ? (zh ? `已设为 ${label}` : `Duty bot: ${label}`) : (zh ? '更新失败' : 'Update failed'),
      snapshot
    }
  }

  async function setBotPet(botId: string, petId: string | null): Promise<StageActionResult> {
    const normalized = normalizeBotId(botId)
    if (!normalized) {
      return { ok: false, message: 'Invalid bot ID', snapshot: lastSnapshot }
    }
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: {
        botPets: {
          [normalized]: petId ?? null
        }
      }
    })
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    const botLabel = botDisplayNames.get(normalized) ?? prettifyBotName(normalized)
    return {
      ok,
      message: ok
        ? petId
          ? (zh ? `已更新 ${botLabel}` : `Updated ${botLabel}`)
          : (zh ? `${botLabel} 已恢复自动匹配` : `Reset ${botLabel} to Auto`)
        : (zh ? '更新失败' : 'Failed to update pet'),
      snapshot
    }
  }

  async function setTrackAllWorkspaces(nextVal: boolean): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { trackAllWorkspaces: nextVal }
    })
    trackAllWorkspaces = nextVal
    workspaceMapLoaded = false
    await refreshWorkspaceMap()
    await reconcileAllBots()
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok
        ? nextVal
          ? (zh ? '已包含代码工作区' : 'Tracking all workspaces')
          : (zh ? '仅跟踪 Bot 工作区' : 'Tracking bot workspaces only')
        : (zh ? '更新失败' : 'Update failed'),
      snapshot
    }
  }

  async function setShowDiscoveredBots(nextVal: boolean): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { showDiscoveredBots: nextVal }
    })
    showDiscoveredBots = nextVal
    if (!nextVal) {
      await dismissIneligibleBots()
    }
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok
        ? nextVal
          ? (zh ? '已开启全员常驻' : 'Keep all on stage enabled')
          : (zh ? '已改为按需出场' : 'On-demand appearance enabled')
        : (zh ? '更新失败' : 'Update failed'),
      snapshot
    }
  }

  async function setAppearanceScope(nextScopeRaw: AppearanceScope): Promise<StageActionResult> {
    const nextScope = normalizeAppearanceScope(nextScopeRaw)
    const res = await fetchStageJson<{ ok?: boolean }>('/config', {
      method: 'POST',
      body: { appearanceScope: nextScope }
    })
    appearanceScope = nextScope
    await dismissIneligibleBots()
    await reconcileAllBots()
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    const label =
      nextScope === 'engaged'
        ? (zh ? '仅最近互动' : 'Recent & Focused')
        : nextScope === 'focused'
          ? (zh ? '仅当前窗口' : 'Focused Only')
          : (zh ? '全部后台' : 'All Activity')
    return {
      ok,
      message: ok ? (zh ? `出场范围：${label}` : `Scope: ${label}`) : (zh ? '更新失败' : 'Update failed'),
      snapshot
    }
  }

  async function runDemo(): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/simulate', {
      method: 'POST',
      body: { action: 'demo' }
    })
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok ? (zh ? '已触发演示' : 'Demo started') : (zh ? '桌宠服务未连接' : 'Stage offline'),
      snapshot
    }
  }

  async function clearStage(): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/simulate', {
      method: 'POST',
      body: { action: 'clear' }
    })
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok ? (zh ? '已清空' : 'Cleared') : (zh ? '桌宠服务未连接' : 'Stage offline'),
      snapshot
    }
  }

  async function reloadStageAssets(): Promise<StageActionResult> {
    const res = await fetchStageJson<{ ok?: boolean }>('/reload', { method: 'POST' })
    await refreshWorkspaceMap()
    const snapshot = await refreshSnapshot(true)
    const zh = snapshot.language === 'zh'
    const ok = Boolean(res?.ok)
    return {
      ok,
      message: ok
        ? (zh ? `已刷新 ${snapshot.discoveredBots.length} 个角色` : `Reloaded ${snapshot.discoveredBots.length} bot(s)`)
        : (zh ? '桌宠服务未连接' : 'Stage offline'),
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
    const res = await clearStage()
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
  orca.panels.handle('stage.demo', async () => runDemo())
  orca.panels.handle('stage.clear', async () => clearStage())
  orca.panels.handle('stage.reload', async () => reloadStageAssets())

  // Initial state hydration BEFORE subscribing to live host events so initial
  // workspace.changed / agent.status.changed cannot race with config & focus loading.
  const initialSnap = await refreshSnapshot(false)
  for (const active of initialSnap.activeBots) {
    emittedActiveBots.add(active.bot)
  }
  await refreshWorkspaceMap()
  try {
    const ctx = await orca.host.call('workspace.readContext')
    focusedWorkspaceId = ctx?.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(focusedWorkspaceId)
    focusedBot = identity?.botId ?? null
    const initNow = currentTimeMs()
    if (focusedBot) {
      markBotEngaged(focusedBot, initNow)
    }
    await fetchStageJson('/event', {
      method: 'POST',
      body: {
        type: 'workspace.changed',
        bot: focusedBot,
        displayName: identity?.displayName ?? null,
        workspace_id: focusedWorkspaceId
      }
    })
  } catch {
    // Ignore.
  }

  // Events
  const subWorkspace = orca.events.on('workspace.changed', async ({ context }) => {
    if (disposed) return
    const nowMs = currentTimeMs()
    const nextWorkspaceId = context?.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(nextWorkspaceId)
    const nextBot = identity?.botId ?? null

    // Orca also emits `workspace.changed` when terminals open/close/rename in the same workspace.
    // Ignore no-op focus echoes so background terminal churn does not refresh engagement timers.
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
    await fetchStageJson('/event', {
      method: 'POST',
      body: {
        type: 'workspace.changed',
        bot: focusedBot,
        displayName: identity?.displayName ?? null,
        workspace_id: focusedWorkspaceId
      }
    })
    if (appearanceScope === 'focused') {
      await dismissIneligibleBots(nowMs)
    }
    if (focusedBot) {
      const focusedSessions = botSessions.get(focusedBot)
      const agg = aggregateBotSessions(focusedSessions)
      if (agg.state === 'working' || agg.state === 'waiting') {
        if (focusedSessions) {
          for (const rec of focusedSessions.values()) {
            rec.emitted = true
          }
        }
        emittedActiveBots.add(focusedBot)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot: focusedBot,
            displayName: identity?.displayName ?? botDisplayNames.get(focusedBot) ?? prettifyBotName(focusedBot),
            state: agg.state,
            timestamp: nowMs / 1000
          }
        })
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
    if (!identity) return

    const bot = identity.botId
    const displayName = identity.displayName
    const sessionKey = payload.sessionId || payload.terminalId || payload.paneKey || 'default'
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
      sessions.set(sessionKey, {
        state: incoming,
        updatedAt: eventNow,
        emitted: eligible || wasSessionEmitted
      })
      if (eligible) {
        const agg = aggregateBotSessions(sessions)
        emittedActiveBots.add(bot)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      }
      return
    }

    // Terminal / non-active transitions (`done` with success/failure/cancelled/etc.)
    sessions.delete(sessionKey)
    const agg = aggregateBotSessions(sessions)

    if (outcome === 'failure') {
      const allowFailed =
        hadSession && wasSessionEmitted && !inStartupGrace && !isStaleDone && (eligible || emittedActiveBots.has(bot))
      if (allowFailed) {
        const stateToEmit = agg.state === 'working' ? 'working' : 'failed'
        if (stateToEmit !== 'working') {
          emittedActiveBots.delete(bot)
        }
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: stateToEmit,
            outcome: 'failure',
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      } else if (hadSession && emittedActiveBots.has(bot)) {
        if (agg.state === 'idle') {
          emittedActiveBots.delete(bot)
        }
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      }
      return
    }

    // Explicitly ignore non-success terminal outcomes (cancellation/interruption/superseded/unconfirmed)
    if (outcome && IGNORED_DONE_OUTCOMES.has(outcome)) {
      if (hadSession && emittedActiveBots.has(bot)) {
        if (agg.state === 'idle') {
          emittedActiveBots.delete(bot)
        }
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: agg.state,
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      }
      return
    }

    // Strict lifecycle gate for normal `done`:
    // Must have observed AND emitted this session while active, past startup grace, fresh timestamp, and eligible.
    const allowDone =
      hadSession &&
      wasSessionEmitted &&
      !inStartupGrace &&
      !isStaleDone &&
      (eligible || emittedActiveBots.has(bot))

    if (agg.state === 'idle') {
      if (allowDone) {
        emittedActiveBots.delete(bot)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: 'done',
            outcome: outcome ?? 'success',
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      } else if (hadSession && emittedActiveBots.has(bot)) {
        emittedActiveBots.delete(bot)
        await fetchStageJson('/event', {
          method: 'POST',
          body: {
            type: 'agent.status',
            bot,
            displayName,
            session_id: payload.sessionId ?? null,
            state: 'idle',
            timestamp: eventNow / 1000
          }
        })
        await refreshSnapshot(true)
      }
    } else if (hadSession && wasSessionEmitted && (eligible || emittedActiveBots.has(bot))) {
      await fetchStageJson('/event', {
        method: 'POST',
        body: {
          type: 'agent.status',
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

  await reconcileAllBots()
  await refreshSnapshot(true)

  // Periodic 2s status bar & panel sync (immediately reflects right-click Close / Hide / Reset)
  statusTimer = setInterval(() => {
    if (disposed) return
    void refreshSnapshot(false)
  }, STATUS_POLL_MS)
  if (typeof statusTimer === 'object' && statusTimer !== null && 'unref' in statusTimer) {
    statusTimer.unref()
  }

  reconcileTimer = setInterval(() => {
    if (disposed) return
    void reconcileAllBots().then(() => refreshSnapshot(false))
  }, RECONCILE_POLL_MS)
  if (typeof reconcileTimer === 'object' && reconcileTimer !== null && 'unref' in reconcileTimer) {
    reconcileTimer.unref()
  }

  activeDisposables.push({
    dispose() {
      disposed = true
    }
  })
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
