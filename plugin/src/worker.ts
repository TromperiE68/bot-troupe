import { randomBytes } from 'node:crypto'
import { existsSync, lstatSync, readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import type { OrcaWorkerApi } from 'orca/worker'
import { classifyToolActivity, isCompactPrompt, TurnToolCounter } from './activity-classifier'
import {
  detectInteractionFromPrompt,
  detectInteractionFromTool,
  extractCommandFromToolInput,
  extractOrchestrationReferencesFromOutput,
  extractOrchestrationReferencesFromPrompt,
  InteractionDeduper,
  MAX_EVENT_SUMMARY_LEN,
  parseOrchestrationCommandMeta,
  sanitizeBotToken,
  sanitizeEventSummary,
  type DetectedInteraction,
  type InteractionResolvers
} from './handoff-detector'
import type {
  AgentEventState,
  BotActivityKind,
  ConnectionState,
  EventOutcome,
  StageActionResult,
  StageErrorKind,
  StageEventV2,
  StagePanelSnapshot,
  StageRuntimeState
} from './protocol'

const HTTP_TIMEOUT_MS = 1000
const RECONCILE_POLL_MS = 10_000
const STATUS_POLL_MS = 2000
const STARTUP_GRACE_MS = 3000
const STALE_DONE_THRESHOLD_MS = 60_000
const WORKSPACE_MISS_THROTTLE_MS = 5000
const TERMINAL_INFO_MAX_ENTRIES = 512
const TERMINAL_INFO_TTL_MS = 30 * 60_000
const INTERACTION_REF_MAX_ENTRIES = 256
const INTERACTION_REF_TTL_MS = 30 * 60_000
const MAX_WORKSPACE_ALIASES = 256
const MAX_SESSION_TURNS = 512
const MAX_TOMBSTONES = 512
const TOMBSTONE_TTL_MS = 60_000
const ENGAGED_WINDOW_MS = 600_000
const MAX_ASYNC_QUEUE_SIZE = 64
const MAX_ASYNC_IN_FLIGHT = 4
const MAX_TOKEN_FILE_BYTES = 4096
const MAX_IDENTIFIER_LENGTH = 128
const MAX_DISPLAY_NAME_LENGTH = 48
const DEFAULT_PORT = 19882
const ORCA_HOST_BUNDLE = 'com.stablyai.orca'

const GENERIC_BOT_PATH_RE = /[\\/]\.orca[\\/]bots[\\/]([^\\/]+)(?:[\\/]|$)/i
const UNSAFE_CONTROL_OR_BIDI_RE =
  /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]/g
const IGNORED_DONE_OUTCOMES = new Set(['interruption', 'superseded', 'unconfirmed'])
const LOOPBACK_HOSTS = new Set(['127.0.0.1', 'localhost', '[::1]'])
const GENERIC_STATUS_TITLES = new Set([
  'claude',
  'claude code',
  'codex',
  'pi',
  'gemini',
  'gemini cli',
  'antigravity',
  'cursor',
  'opencode',
  'dsh',
  'bash',
  'zsh',
  'sh',
  'fish',
  'terminal',
  'orca',
  'agent',
  'shell'
])

class BoundedTtlMap<V> {
  private readonly entries = new Map<string, { value: V; createdAt: number }>()
  private readonly maxEntries: number
  private readonly ttlMs: number

  constructor(maxEntries: number, ttlMs: number) {
    this.maxEntries = maxEntries
    this.ttlMs = ttlMs
  }

  private prune(nowMs: number): void {
    for (const [key, entry] of this.entries.entries()) {
      if (nowMs - entry.createdAt > this.ttlMs) {
        this.entries.delete(key)
      }
    }
    while (this.entries.size > this.maxEntries) {
      const oldest = this.entries.keys().next().value
      if (oldest === undefined) break
      this.entries.delete(oldest)
    }
  }

  set(key: string | null | undefined, value: V, nowMs: number): void {
    if (!key) return
    this.prune(nowMs)
    if (this.entries.has(key)) {
      this.entries.delete(key)
    } else if (this.entries.size >= this.maxEntries) {
      const oldest = this.entries.keys().next().value
      if (oldest !== undefined) {
        this.entries.delete(oldest)
      }
    }
    this.entries.set(key, { value, createdAt: nowMs })
  }

  get(key: string | null | undefined, nowMs: number): V | null {
    if (!key) return null
    const entry = this.entries.get(key)
    if (!entry) return null
    if (nowMs - entry.createdAt > this.ttlMs) {
      this.entries.delete(key)
      return null
    }
    return entry.value
  }

  clear(): void {
    this.entries.clear()
  }
}

function extractAskingSummaryFromToolInput(tool: string | null | undefined, input: unknown): string | undefined {
  if (!isPlainRecord(input)) return undefined
  const lowerTool = (tool ?? '').toLowerCase()
  const keys = lowerTool.includes('notify_user')
    ? ['message', 'summary', 'title', 'prompt', 'question']
    : ['question', 'title', 'prompt', 'message', 'summary']
  for (const key of keys) {
    const val = input[key]
    if (typeof val === 'string') {
      const cleaned = sanitizeEventSummary(val, MAX_EVENT_SUMMARY_LEN)
      if (cleaned) return cleaned
    }
  }
  const questions = input.questions
  if (Array.isArray(questions) && questions.length > 0 && isPlainRecord(questions[0])) {
    for (const key of ['question', 'header', 'title']) {
      const val = questions[0][key]
      if (typeof val === 'string') {
        const cleaned = sanitizeEventSummary(val, MAX_EVENT_SUMMARY_LEN)
        if (cleaned) return cleaned
      }
    }
  }
  return undefined
}

function sanitizeStatusSummary(
  candidate: string | null | undefined,
  botId: string,
  displayName: string
): string | undefined {
  const cleaned = sanitizeEventSummary(candidate, MAX_EVENT_SUMMARY_LEN)
  if (!cleaned) return undefined
  const lowered = cleaned.toLowerCase()
  if (
    GENERIC_STATUS_TITLES.has(lowered) ||
    lowered === botId.toLowerCase() ||
    lowered === displayName.toLowerCase()
  ) {
    return undefined
  }
  return cleaned
}

let clockFn: () => number = () => Date.now()
let cachedAuthToken: string | null = null
let eventCounter = 0

export function setClockForTesting(fn: (() => number) | null): void {
  clockFn = fn ?? (() => Date.now())
}

export function resetAuthTokenCacheForTesting(): void {
  cachedAuthToken = null
}

function currentTimeMs(): number {
  return clockFn()
}

function generateId(prefix: string): string {
  eventCounter = (eventCounter + 1) % Number.MAX_SAFE_INTEGER
  const suffix = randomBytes(4).toString('hex')
  return `${prefix}-${eventCounter}-${suffix}`.slice(0, MAX_IDENTIFIER_LENGTH)
}

function toEpochMs(raw: number | null | undefined): number {
  const val = typeof raw === 'number' && Number.isFinite(raw) && raw > 0 ? raw : currentTimeMs()
  return Math.max(1, Math.min(Number.MAX_SAFE_INTEGER, Math.round(val)))
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function hasUnsafeControlOrBidi(text: string): boolean {
  UNSAFE_CONTROL_OR_BIDI_RE.lastIndex = 0
  return UNSAFE_CONTROL_OR_BIDI_RE.test(text)
}

export function sanitizeIdentifier(
  raw: string | null | undefined,
  maxLength: number = MAX_IDENTIFIER_LENGTH,
  disallowSlashesAndSpaces = true
): string | null {
  if (typeof raw !== 'string' || maxLength <= 0) return null
  const trimmed = raw.replace(UNSAFE_CONTROL_OR_BIDI_RE, '').trim()
  if (!trimmed) return null
  const cleaned = disallowSlashesAndSpaces ? trimmed.replace(/[/\\\s]+/g, '') : trimmed
  if (!cleaned) return null
  return cleaned.length > maxLength ? cleaned.slice(0, maxLength) : cleaned
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const SESSION_ID_PREFIX_RE = /^orca_session_id\s*:\s*/i

export function sanitizeSessionId(raw: string | null | undefined): string | null {
  if (typeof raw !== 'string') return null
  const trimmed = raw.trim()
  if (!trimmed || trimmed.length > MAX_IDENTIFIER_LENGTH) return null
  if (trimmed.toLowerCase() === 'default') return null
  if (hasUnsafeControlOrBidi(trimmed)) return null
  if (/[/\\\s]/.test(trimmed)) return null
  const stripped = SESSION_ID_PREFIX_RE.test(trimmed)
    ? trimmed.replace(SESSION_ID_PREFIX_RE, '').trim()
    : trimmed
  if (!stripped || stripped.toLowerCase() === 'default') return null
  return UUID_RE.test(stripped) ? stripped.toLowerCase() : stripped
}

/**
 * Compares session handles case-insensitively and tolerates an `orca_session_id:` prefix on
 * either side, so a handle that arrives already prefixed still matches a bare `sessionTurns` key.
 */
export function normalizeSessionIdForCompare(raw: string): string {
  if (typeof raw !== 'string') return ''
  return raw.replace(SESSION_ID_PREFIX_RE, '').trim().toLowerCase()
}

export function sanitizeDisplayName(raw: string | null | undefined): string | null {
  if (typeof raw !== 'string') return null
  const collapsed = raw
    .replace(UNSAFE_CONTROL_OR_BIDI_RE, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (!collapsed) return null
  return collapsed.length > MAX_DISPLAY_NAME_LENGTH
    ? collapsed.slice(0, MAX_DISPLAY_NAME_LENGTH)
    : collapsed
}

function extractOptionalStringField(value: unknown, keys: readonly string[]): string | null {
  if (!isPlainRecord(value)) return null
  for (const key of keys) {
    if (typeof value[key] === 'string') {
      return value[key]
    }
  }
  return null
}

export function extractTrustedParentSessionId(payload: unknown, currentSessionId: string | null): string | null {
  if (!isPlainRecord(payload)) return null
  const raw =
    typeof payload.parentSessionId === 'string'
      ? payload.parentSessionId
      : typeof payload.parent_session_id === 'string'
        ? payload.parent_session_id
        : null
  const sanitized = sanitizeSessionId(raw)
  if (!sanitized) return null
  if (currentSessionId && sanitized === currentSessionId) return null
  return sanitized
}

/** Resolves and strictly validates a loopback-only stage URL; returns null on non-loopback or invalid config. */
export function resolveStageBaseUrl(): string | null {
  const rawUrl = process.env.ORCA_PET_STAGE_URL?.trim()
  if (rawUrl) {
    try {
      const parsed = new URL(rawUrl)
      if (parsed.protocol !== 'http:') return null
      if (!LOOPBACK_HOSTS.has(parsed.hostname.toLowerCase())) return null
      if (parsed.username || parsed.password) return null
      if (parsed.search || parsed.hash) return null
      if (parsed.pathname && parsed.pathname !== '/') return null
      const port = parsed.port ? Number(parsed.port) : 80
      if (!Number.isInteger(port) || port < 1 || port > 65535) return null
      return parsed.origin
    } catch {
      return null
    }
  }

  const rawPort = process.env.ORCA_PET_STAGE_PORT?.trim()
  if (rawPort) {
    if (!/^\d+$/.test(rawPort)) return null
    const port = Number(rawPort)
    if (!Number.isInteger(port) || port < 1 || port > 65535) return null
    return `http://127.0.0.1:${port}`
  }

  return `http://127.0.0.1:${DEFAULT_PORT}`
}

function resolveAuthTokenPath(): string {
  const explicit = process.env.ORCA_PET_STAGE_TOKEN_PATH?.trim()
  if (explicit) return explicit
  const baseHome = process.env.HOME?.trim() || homedir()
  return join(baseHome, '.local', 'share', 'orca-pet-stage', 'auth.token')
}

function isValidTokenString(raw: string): boolean {
  if (!raw || raw.length > MAX_TOKEN_FILE_BYTES) return false
  if (/\s/.test(raw) || hasUnsafeControlOrBidi(raw)) return false
  return true
}

function readAuthToken(forceReload = false): string | null {
  if (!forceReload && cachedAuthToken !== null) {
    return cachedAuthToken
  }
  try {
    const tokenPath = resolveAuthTokenPath()
    const stat = lstatSync(tokenPath)
    if (!stat.isFile() || stat.isSymbolicLink() || stat.size > MAX_TOKEN_FILE_BYTES) {
      cachedAuthToken = null
      return null
    }
    const raw = readFileSync(tokenPath, 'utf8').trim()
    if (!isValidTokenString(raw)) {
      cachedAuthToken = null
      return null
    }
    cachedAuthToken = raw
    return raw
  } catch {
    cachedAuthToken = null
    return null
  }
}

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

interface WorkspaceBotIdentity {
  botId: string
  displayName: string
}

/** Tracks only Orca named bot workspaces (`~/.orca/bots/<id>` with `bot.json` when present on disk; excludes `group-*`). */
export function extractBotFromWorkspace(
  ws: { id?: string; name?: string | null; path?: string | null }
): WorkspaceBotIdentity | null {
  const pathStr = ws.path ?? ''
  const botMatch = GENERIC_BOT_PATH_RE.exec(pathStr)
  if (!botMatch) return null
  const botId = normalizeBotId(botMatch[1])
  if (!botId || botId.startsWith('group-')) return null
  const botRootDir = pathStr.slice(0, botMatch.index + botMatch[0].length).replace(/[\\/]+$/, '')
  if (botRootDir && existsSync(botRootDir) && !existsSync(join(botRootDir, 'bot.json'))) {
    return null
  }
  const rawName = sanitizeDisplayName(ws.name)
  const displayName =
    rawName && rawName.toLowerCase() !== botId
      ? rawName
      : (sanitizeDisplayName(prettifyBotName(botId)) ?? botId)
  return { botId, displayName }
}

/**
 * Resolves the v2 `session_id` sent to AI Pet Stage.
 * Preserves sanitized raw `agentSessionId` / `sessionId` (matching `ORCA_AGENT_SESSION_ID`)
 * and `terminalHandle` / `terminalId` (matching `ORCA_TERMINAL_HANDLE`) without adding
 * private prefixes that would break `SessionStore` parent folding.
 */
export function buildSessionIdForEvent(input: {
  agentSessionId?: string | null
  sessionId?: string | null
  terminalHandle?: string | null
  terminalId?: string | null
  paneKey?: string | null
  workspaceId?: string | null
}): string | null {
  const explicitAgentSession = sanitizeSessionId(input.agentSessionId)
  if (explicitAgentSession) return explicitAgentSession
  const explicitSession = sanitizeSessionId(input.sessionId)
  if (explicitSession) return explicitSession
  const termHandle = sanitizeSessionId(input.terminalHandle)
  if (termHandle) return termHandle
  const term = sanitizeSessionId(input.terminalId)
  if (term) return term
  const pane = sanitizeIdentifier(input.paneKey, MAX_IDENTIFIER_LENGTH - 5, true)
  if (pane) return `pane:${pane}`
  const ws = sanitizeIdentifier(input.workspaceId, MAX_IDENTIFIER_LENGTH - 3, true)
  if (ws) return `ws:${ws}`
  return null
}

function parseRuntimeState(raw: unknown): StageRuntimeState | null {
  if (raw === 'running' || raw === 'paused' || raw === 'disabled') return raw
  return null
}

function parseConnectionState(raw: unknown): ConnectionState {
  if (raw === 'pending_handshake' || raw === 'connected' || raw === 'error') return raw
  return 'not_connected'
}

interface ParsedStageState {
  ok: boolean
  errorKind: StageErrorKind
  snapshot: StagePanelSnapshot | null
  orcaConnectionId: string | null
}

function parseStageState(raw: unknown, fallbackLanguage: 'en' | 'zh'): ParsedStageState {
  if (!isPlainRecord(raw)) {
    return { ok: false, errorKind: 'port_conflict', snapshot: null, orcaConnectionId: null }
  }
  if ('schema_version' in raw && raw.schema_version !== 2) {
    return { ok: false, errorKind: 'incompatible', snapshot: null, orcaConnectionId: null }
  }
  if (raw.schema_version !== 2) {
    return { ok: false, errorKind: 'port_conflict', snapshot: null, orcaConnectionId: null }
  }
  if (raw.ok === false) {
    return { ok: false, errorKind: 'port_conflict', snapshot: null, orcaConnectionId: null }
  }

  const runtimeState = parseRuntimeState(raw.runtime_state)
  const connectedRaw = raw.connected_harness_count
  const activeRaw = raw.total_active_sessions
  const splitRaw = raw.orca_split_named_bots
  if (
    !runtimeState ||
    typeof connectedRaw !== 'number' ||
    !Number.isFinite(connectedRaw) ||
    connectedRaw < 0 ||
    typeof activeRaw !== 'number' ||
    !Number.isFinite(activeRaw) ||
    activeRaw < 0 ||
    typeof splitRaw !== 'boolean'
  ) {
    return { ok: false, errorKind: 'port_conflict', snapshot: null, orcaConnectionId: null }
  }

  const language: 'en' | 'zh' = raw.language === 'zh' ? 'zh' : raw.language === 'en' ? 'en' : fallbackLanguage
  const hasAnyAsking = Boolean(raw.has_any_asking)

  let rawConnection: Record<string, unknown> | null = null
  if (isPlainRecord(raw.orca_connection)) {
    rawConnection = raw.orca_connection
  } else if (Array.isArray(raw.harnesses)) {
    const orcaEntry = raw.harnesses.find((item) => isPlainRecord(item) && item.harness === 'orca')
    if (isPlainRecord(orcaEntry) && isPlainRecord(orcaEntry.connection)) {
      rawConnection = orcaEntry.connection
    }
  }

  const orcaConnectionState = parseConnectionState(rawConnection?.state)
  let orcaConnectionId: string | null = null
  if (orcaConnectionState === 'pending_handshake' || orcaConnectionState === 'connected') {
    orcaConnectionId = sanitizeIdentifier(
      typeof rawConnection?.connection_id === 'string' ? rawConnection.connection_id : null,
      MAX_IDENTIFIER_LENGTH,
      true
    )
  }

  return {
    ok: true,
    errorKind: null,
    snapshot: {
      stageOnline: true,
      errorKind: null,
      runtimeState,
      language,
      connectedHarnessCount: Math.trunc(connectedRaw),
      totalActiveSessions: Math.trunc(activeRaw),
      hasAnyAsking,
      orcaSplitNamedBots: splitRaw,
      orcaConnectionState
    },
    orcaConnectionId
  }
}

interface Disposable {
  dispose(): void
}

interface TerminalBotEntry {
  workspaceId: string
  botId: string
  displayName: string
  updatedAt: number
}

interface SessionTurnRecord {
  botId: string
  sessionId: string
  turnId: string
  seq: number
  sawActive: boolean
  enqueuedActive: boolean
  emittedActive: boolean
  lastState: AgentEventState
  lastActivity: BotActivityKind | null
  lastAskingSummary: string | null
  lastTaskTitle: string | null
  permissionOnly: boolean
  provisional: boolean
  terminalId: string | null
  parentSessionId: string | null
  updatedAt: number
}

interface FetchStageOutcome<T> {
  ok: boolean
  status: number
  data: T | null
  errorKind: StageErrorKind
}

type DeliveryPriority = 'asking' | 'terminal' | 'normal'

interface QueuedDelivery {
  priority: DeliveryPriority
  connectionId: string | null
  run: () => Promise<void>
}

let activeDisposables: Disposable[] = []
let statusTimer: ReturnType<typeof setInterval> | null = null
let reconcileTimer: ReturnType<typeof setInterval> | null = null
let activeAbortControllers = new Set<AbortController>()
let asyncQueue: QueuedDelivery[] = []
let asyncInFlight = 0

function unrefTimer(timer: unknown): void {
  if (typeof timer === 'object' && timer !== null && 'unref' in timer) {
    const candidate = timer as { unref?: () => void }
    if (typeof candidate.unref === 'function') {
      candidate.unref()
    }
  }
}

function abortAndClearAsyncState(): void {
  asyncQueue = []
  for (const controller of activeAbortControllers) {
    try {
      controller.abort()
    } catch {
      // Ignore abort errors.
    }
  }
  activeAbortControllers.clear()
  asyncInFlight = 0
}

function dropQueuedDeliveriesForConnection(connectionId: string): void {
  asyncQueue = asyncQueue.filter((item) => item.connectionId !== connectionId)
}

function drainAsyncQueue(isDisposed: () => boolean): void {
  while (!isDisposed() && asyncInFlight < MAX_ASYNC_IN_FLIGHT && asyncQueue.length > 0) {
    const next = asyncQueue.shift()
    if (!next) break
    asyncInFlight += 1
    void next
      .run()
      .catch(() => {
        // Hook delivery is strictly fire-and-forget.
      })
      .finally(() => {
        if (asyncInFlight > 0) {
          asyncInFlight -= 1
        }
        if (!isDisposed()) {
          drainAsyncQueue(isDisposed)
        }
      })
  }
}

function enqueueBoundedDelivery(
  priority: DeliveryPriority,
  connectionId: string | null,
  isDisposed: () => boolean,
  run: () => Promise<void>
): void {
  if (isDisposed()) return
  if (asyncQueue.length >= MAX_ASYNC_QUEUE_SIZE) {
    if (priority === 'normal') {
      return
    }
    const normalIdx = asyncQueue.findIndex((item) => item.priority === 'normal')
    if (normalIdx >= 0) {
      asyncQueue.splice(normalIdx, 1)
    } else {
      const terminalIdx = asyncQueue.findIndex((item) => item.priority === 'terminal')
      if (terminalIdx >= 0) {
        asyncQueue.splice(terminalIdx, 1)
      } else if (priority === 'terminal') {
        // Never let terminal events evict queued asking events.
        return
      } else {
        asyncQueue.shift()
      }
    }
  }
  asyncQueue.push({ priority, connectionId, run })
  drainAsyncQueue(isDisposed)
}

async function fetchStage<T>(
  path: string,
  options?: {
    method?: 'GET' | 'POST'
    body?: unknown
    timeoutMs?: number
    allowEmptyResponse?: boolean
  },
  allowAuthRetry = true
): Promise<FetchStageOutcome<T>> {
  const baseUrl = resolveStageBaseUrl()
  if (!baseUrl) {
    return { ok: false, status: 0, data: null, errorKind: 'unreachable' }
  }

  const controller = new AbortController()
  activeAbortControllers.add(controller)
  const timer = setTimeout(() => controller.abort(), options?.timeoutMs ?? HTTP_TIMEOUT_MS)
  try {
    const method = options?.method ?? 'GET'
    const headers: Record<string, string> = {}
    const hasBody = method === 'POST' && options?.body !== undefined
    if (hasBody) {
      headers['Content-Type'] = 'application/json'
    }
    const token = readAuthToken(false)
    if (token) {
      headers.Authorization = `Bearer ${token}`
    }

    const res = await fetch(`${baseUrl}${path}`, {
      method,
      headers: Object.keys(headers).length > 0 ? headers : undefined,
      body: hasBody ? JSON.stringify(options?.body) : undefined,
      redirect: 'manual',
      signal: controller.signal
    })

    // On 401, reload auth.token exactly once and retry if a distinct valid token is available.
    if (res.status === 401 && allowAuthRetry) {
      clearTimeout(timer)
      activeAbortControllers.delete(controller)
      const freshToken = readAuthToken(true)
      if (freshToken && freshToken !== token) {
        return fetchStage<T>(path, options, false)
      }
      return { ok: false, status: 401, data: null, errorKind: 'auth_failed' }
    }

    if (res.status === 401 || res.status === 403) {
      return { ok: false, status: res.status, data: null, errorKind: 'auth_failed' }
    }

    if (res.status >= 300 && res.status < 400) {
      return { ok: false, status: res.status, data: null, errorKind: 'port_conflict' }
    }

    if (res.status === 404) {
      return { ok: false, status: res.status, data: null, errorKind: 'port_conflict' }
    }

    if (!res.ok) {
      return { ok: false, status: res.status, data: null, errorKind: 'unreachable' }
    }

    const text = await res.text()
    if (!text) {
      if (options?.allowEmptyResponse) {
        return { ok: true, status: res.status, data: null, errorKind: null }
      }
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
    activeAbortControllers.delete(controller)
  }
}

export default async function activate(orca: OrcaWorkerApi): Promise<void> {
  cleanup()

  // Register disposal sentinel before any await so fast deactivate/reload aborts activation cleanly.
  let disposed = false
  activeDisposables.push({
    dispose() {
      disposed = true
    }
  })

  const workspaceBotMap = new Map<string, WorkspaceBotIdentity>()
  const workspaceAliasMap = new Map<string, string>()
  const workspaceStatusMap = new Map<string, { state: string; lastActivityAt: number | null }>()
  const terminalInfoMap = new Map<string, TerminalBotEntry>()
  const terminalSessionIdMap = new Map<string, string>()
  const botDisplayNames = new Map<string, string>()
  const sessionTurns = new Map<string, SessionTurnRecord>()
  const deletedSessionTombstones = new Map<string, number>()
  const lastEngagedAt = new Map<string, number>()
  const messageSenderMap = new BoundedTtlMap<string>(INTERACTION_REF_MAX_ENTRIES, INTERACTION_REF_TTL_MS)
  const coordinatorMap = new BoundedTtlMap<string>(INTERACTION_REF_MAX_ENTRIES, INTERACTION_REF_TTL_MS)
  const turnToolCounter = new TurnToolCounter(undefined, MAX_SESSION_TURNS)
  const interactionDeduper = new InteractionDeduper()

  activeDisposables.push({
    dispose() {
      messageSenderMap.clear()
      coordinatorMap.clear()
      workspaceAliasMap.clear()
      workspaceStatusMap.clear()
    }
  })
  const activatedAt = currentTimeMs()
  let workspaceMapLoaded = false
  let lastWorkspaceMissRefreshAt = 0
  let focusedWorkspaceId: string | null = null
  let focusedBot: string | null = null
  let lastLanguage: 'en' | 'zh' = 'en'
  let lastOrcaSplit = true
  let orcaConnectionId: string | null = null
  let wasStageOnline = false
  let lastSnapshot: StagePanelSnapshot = buildOfflineSnapshot('unreachable')
  let reconcileInFlight: Promise<void> | null = null
  let reconcileQueued = false

  function isDisposed(): boolean {
    return disposed
  }

  function buildOfflineSnapshot(errorKind: StageErrorKind): StagePanelSnapshot {
    return {
      stageOnline: false,
      errorKind,
      runtimeState: 'disabled',
      language: lastLanguage,
      connectedHarnessCount: 0,
      totalActiveSessions: 0,
      hasAnyAsking: false,
      orcaSplitNamedBots: lastOrcaSplit,
      orcaConnectionState: errorKind === 'auth_failed' ? 'error' : 'not_connected'
    }
  }

  function turnMapKey(botId: string, sessionId: string | null): string {
    return `${botId}|${sessionId ?? 'anon'}`
  }

  function counterKey(botId: string, sessionId: string | null, turnId: string): string {
    return `${botId}|${sessionId ?? 'anon'}|${turnId}`
  }

  function pruneTerminalInfoMap(nowMs: number = currentTimeMs()): void {
    for (const [termId, entry] of terminalInfoMap.entries()) {
      if (nowMs - entry.updatedAt > TERMINAL_INFO_TTL_MS) {
        terminalInfoMap.delete(termId)
        terminalSessionIdMap.delete(termId)
      }
    }
    if (terminalInfoMap.size <= TERMINAL_INFO_MAX_ENTRIES) return
    const oldest = Array.from(terminalInfoMap.entries()).sort((a, b) => a[1].updatedAt - b[1].updatedAt)
    const removeCount = terminalInfoMap.size - TERMINAL_INFO_MAX_ENTRIES
    for (let i = 0; i < removeCount; i += 1) {
      const termId = oldest[i][0]
      terminalInfoMap.delete(termId)
      terminalSessionIdMap.delete(termId)
    }
  }

  function pruneSessionTurns(nowMs: number = currentTimeMs()): void {
    for (const [key, ts] of deletedSessionTombstones.entries()) {
      if (nowMs - ts > TOMBSTONE_TTL_MS) {
        deletedSessionTombstones.delete(key)
      }
    }
    if (deletedSessionTombstones.size > MAX_TOMBSTONES) {
      const oldest = Array.from(deletedSessionTombstones.entries()).sort((a, b) => a[1] - b[1])
      for (let i = 0; i < deletedSessionTombstones.size - MAX_TOMBSTONES; i += 1) {
        deletedSessionTombstones.delete(oldest[i][0])
      }
    }
    if (sessionTurns.size <= MAX_SESSION_TURNS) return
    const oldest = Array.from(sessionTurns.entries()).sort((a, b) => a[1].updatedAt - b[1].updatedAt)
    const removeCount = sessionTurns.size - MAX_SESSION_TURNS
    for (let i = 0; i < removeCount; i += 1) {
      const [key, rec] = oldest[i]
      sessionTurns.delete(key)
      turnToolCounter.reset(counterKey(rec.botId, rec.sessionId, rec.turnId))
    }
  }

  function ensureActiveTurn(params: {
    botId: string
    sessionId: string
    state: AgentEventState
    activity?: BotActivityKind | null
    askingSummary?: string | null
    taskTitle?: string | null
    permissionOnly?: boolean
    nowMs: number
    provisional: boolean
    terminalId?: string | null
    parentSessionId?: string | null
  }): SessionTurnRecord {
    const key = turnMapKey(params.botId, params.sessionId)
    const existing = sessionTurns.get(key)
    const isTerminalPrev =
      existing !== undefined &&
      (existing.lastState === 'done' || existing.lastState === 'failed' || existing.lastState === 'idle')
    if (existing && !isTerminalPrev) {
      existing.lastState = params.state
      existing.sawActive = true
      existing.updatedAt = params.nowMs
      if (params.activity !== undefined && params.activity !== null) {
        existing.lastActivity = params.activity
      }
      if (params.askingSummary) {
        existing.lastAskingSummary = params.askingSummary
      } else if (params.activity && params.activity !== 'asking' && params.state === 'working') {
        existing.lastAskingSummary = null
      }
      if (params.taskTitle) {
        existing.lastTaskTitle = params.taskTitle
      }
      if (params.permissionOnly === false) {
        existing.permissionOnly = false
      }
      if (params.terminalId) existing.terminalId = params.terminalId
      if (params.parentSessionId && params.parentSessionId !== params.sessionId) {
        existing.parentSessionId = params.parentSessionId
      }
      if (!params.provisional) existing.provisional = false
      return existing
    }
    const created: SessionTurnRecord = {
      botId: params.botId,
      sessionId: params.sessionId,
      turnId: generateId('turn'),
      seq: 0,
      sawActive: true,
      enqueuedActive: false,
      emittedActive: false,
      lastState: params.state,
      lastActivity: params.activity ?? null,
      lastAskingSummary: params.askingSummary ?? null,
      lastTaskTitle: params.taskTitle ?? null,
      permissionOnly: params.permissionOnly ?? false,
      provisional: params.provisional,
      terminalId: params.terminalId ?? null,
      parentSessionId:
        params.parentSessionId && params.parentSessionId !== params.sessionId ? params.parentSessionId : null,
      updatedAt: params.nowMs
    }
    sessionTurns.set(key, created)
    pruneSessionTurns(params.nowMs)
    return created
  }

  function buildV2Event(params: {
    botId: string
    displayName: string
    state: AgentEventState
    occurredAtMs: number
    sessionId: string | null
    turnId?: string | null
    seq?: number
    activity?: StageEventV2['activity']
    callId?: string | null
    parentSessionId?: string | null
    outcome?: EventOutcome
    toolCount?: number
    bigTask?: boolean
    summary?: string | null
    attachConnectionId: boolean
  }): StageEventV2 {
    const body: StageEventV2 = {
      v: 2,
      type: 'agent.status',
      source: 'orca',
      harness: 'orca',
      event_id: generateId('orca'),
      occurred_at_ms: toEpochMs(params.occurredAtMs),
      state: params.state,
      bot: params.botId,
      host_bundle: ORCA_HOST_BUNDLE
    }
    const cleanName = sanitizeDisplayName(params.displayName)
    if (cleanName) body.display_name = cleanName
    if (params.sessionId) body.session_id = params.sessionId
    if (params.turnId) body.turn_id = params.turnId
    if (typeof params.seq === 'number' && Number.isSafeInteger(params.seq) && params.seq >= 0) {
      body.seq = params.seq
    }
    if (params.activity) body.activity = params.activity
    const cleanCallId = sanitizeIdentifier(params.callId, MAX_IDENTIFIER_LENGTH, false)
    if (cleanCallId) body.call_id = cleanCallId
    if (params.parentSessionId && params.parentSessionId !== params.sessionId) {
      body.parent_session_id = params.parentSessionId
    }
    if (params.outcome) body.outcome = params.outcome
    if (typeof params.toolCount === 'number' && Number.isInteger(params.toolCount) && params.toolCount >= 0) {
      body.tool_count = params.toolCount
    }
    if (typeof params.bigTask === 'boolean') body.big_task = params.bigTask
    const cleanSummary =
      typeof params.summary === 'string'
        ? sanitizeEventSummary(params.summary, MAX_EVENT_SUMMARY_LEN)
        : undefined
    if (cleanSummary) body.summary = cleanSummary
    if (params.attachConnectionId && orcaConnectionId) {
      body.connection_id = orcaConnectionId
    }
    return body
  }

  function recordWorkspaceAlias(
    workspaceId: string | null | undefined,
    workspaceListId: string | null | undefined
  ): void {
    if (!workspaceId || !workspaceListId || workspaceId === workspaceListId) return
    if (workspaceAliasMap.has(workspaceId)) {
      workspaceAliasMap.delete(workspaceId)
    } else if (workspaceAliasMap.size >= MAX_WORKSPACE_ALIASES) {
      const oldest = workspaceAliasMap.keys().next().value
      if (oldest !== undefined) workspaceAliasMap.delete(oldest)
    }
    workspaceAliasMap.set(workspaceId, workspaceListId)
  }

  function resolveWorkspaceIdentityFromCache(
    workspaceId: string | null | undefined
  ): { canonicalId: string; identity: WorkspaceBotIdentity } | null {
    if (!workspaceId) return null
    const direct = workspaceBotMap.get(workspaceId)
    if (direct) return { canonicalId: workspaceId, identity: direct }
    const aliased = workspaceAliasMap.get(workspaceId)
    if (aliased) {
      const mapped = workspaceBotMap.get(aliased)
      if (mapped) return { canonicalId: aliased, identity: mapped }
    }
    return null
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
    workspaceListId?: string | null
    terminalId?: string | null
  }): WorkspaceBotIdentity | null {
    const candidates = [input.workspaceListId, input.workspaceId].filter(
      (id): id is string => typeof id === 'string' && id.length > 0
    )
    for (const candidate of candidates) {
      const resolved = resolveWorkspaceIdentityFromCache(candidate)
      if (resolved) {
        recordTerminalBot(input.terminalId, resolved.canonicalId, resolved.identity)
        return resolved.identity
      }
    }
    if (input.terminalId) {
      const mapped = terminalInfoMap.get(input.terminalId)
      if (mapped) {
        mapped.updatedAt = currentTimeMs()
        return {
          botId: mapped.botId,
          displayName: botDisplayNames.get(mapped.botId) ?? mapped.displayName
        }
      }
    }
    return null
  }

  function resolveRecipientBot(rawTarget: string): string | null {
    const trimmed = rawTarget.trim()
    if (!trimmed) return null
    const byWs = resolveWorkspaceIdentityFromCache(trimmed)
    if (byWs) return byWs.identity.botId
    const sanitized = sanitizeBotToken(trimmed)
    if (sanitized && botDisplayNames.has(sanitized)) return sanitized
    const lowered = trimmed.toLowerCase()
    for (const [botId, displayName] of botDisplayNames.entries()) {
      if (displayName.toLowerCase() === lowered) return botId
    }
    return null
  }

  function buildInteractionResolvers(nowMs: number): InteractionResolvers {
    return {
      resolveRecipient: resolveRecipientBot,
      resolveSessionBot: resolveBotForSessionId,
      resolveMessageSender: (messageId) => messageSenderMap.get(messageId, nowMs),
      resolveCoordinator: ({ dispatchId, taskId, fromSession }) => {
        if (dispatchId) {
          const byDispatch = coordinatorMap.get(`dispatch:${dispatchId}`, nowMs)
          if (byDispatch) return byDispatch
        }
        if (taskId) {
          const byTask = coordinatorMap.get(`task:${taskId}`, nowMs)
          if (byTask) return byTask
        }
        if (fromSession) {
          const norm = normalizeSessionIdForCompare(fromSession)
          if (norm) {
            const bySession = coordinatorMap.get(`session:${norm}`, nowMs)
            if (bySession) return bySession
          }
        }
        return null
      },
      resolveWorkerTarget: ({ worktree }) => {
        if (!worktree || worktree === 'current') return null
        const direct = resolveRecipientBot(worktree)
        if (direct) return direct
        const base = worktree.split(/[\\/]/).filter(Boolean).pop()
        return base ? resolveRecipientBot(base) : null
      }
    }
  }

  function recordCoordinatorRefs(
    coordinatorBot: string,
    refs: { dispatchIds: readonly string[]; taskIds: readonly string[]; workerSessionIds: readonly string[] },
    nowMs: number
  ): void {
    for (const dispatchId of refs.dispatchIds) {
      coordinatorMap.set(`dispatch:${dispatchId}`, coordinatorBot, nowMs)
    }
    for (const taskId of refs.taskIds) {
      coordinatorMap.set(`task:${taskId}`, coordinatorBot, nowMs)
    }
    for (const workerSessionId of refs.workerSessionIds) {
      const norm = normalizeSessionIdForCompare(workerSessionId)
      if (norm) coordinatorMap.set(`session:${norm}`, coordinatorBot, nowMs)
    }
  }

  /**
   * Orca mail headers may name the sender only as `ORCA_SESSION_ID:<uuid>`. `sessionTurns`
   * already pairs botId with sessionId (bounded to MAX_SESSION_TURNS), so resolve the
   * sender through it instead of guessing from the raw handle.
   */
  function resolveBotForSessionId(sessionId: string): string | null {
    const needle = normalizeSessionIdForCompare(sessionId)
    if (!needle) return null
    for (const record of sessionTurns.values()) {
      if (normalizeSessionIdForCompare(record.sessionId) === needle) return record.botId
    }
    return null
  }

  function getWorkspaceIdsForCanonical(canonicalWsId: string | null | undefined): string[] {
    if (!canonicalWsId) return []
    const ids = new Set<string>([canonicalWsId])
    for (const [aliasId, targetId] of workspaceAliasMap.entries()) {
      if (targetId === canonicalWsId) ids.add(aliasId)
    }
    return Array.from(ids)
  }

  function getActiveExplicitTurnsForBot(botId: string, excludeSessionId?: string | null): SessionTurnRecord[] {
    const out: SessionTurnRecord[] = []
    for (const rec of sessionTurns.values()) {
      if (rec.botId !== botId || rec.provisional) continue
      if (rec.lastState === 'done' || rec.lastState === 'failed' || rec.lastState === 'idle') continue
      if (excludeSessionId && rec.sessionId === excludeSessionId) continue
      out.push(rec)
    }
    return out
  }

  function getSingleActiveExplicitTurn(botId: string): SessionTurnRecord | null {
    const active = getActiveExplicitTurnsForBot(botId)
    return active.length === 1 ? active[0] : null
  }

  function isSingleExplicitForBot(
    botId: string,
    explicitSessionId: string,
    extraActiveExplicitIds?: ReadonlySet<string> | null
  ): boolean {
    if (getActiveExplicitTurnsForBot(botId, explicitSessionId).length > 0) return false
    if (extraActiveExplicitIds) {
      for (const id of extraActiveExplicitIds) {
        if (id !== explicitSessionId) return false
      }
    }
    return true
  }

  function promoteTerminalProvisionalTurns(params: {
    botId: string
    displayName: string
    explicitSessionId: string
    terminalId?: string | null
    terminalHandle?: string | null
    paneKey?: string | null
    workspaceId?: string | null
    nowMs: number
    transferToolsToState?: AgentEventState | null
    parentSessionId?: string | null
    taskTitle?: string | null
    allowOrphanTerminalCleanup?: boolean
    activeExplicitIdsInWs?: ReadonlySet<string> | null
    activeTerminalIdsInWs?: ReadonlySet<string> | null
  }): {
    migrated: boolean
    state: AgentEventState | null
    activity: BotActivityKind | null
    summary: string | null
  } {
    const { botId, displayName, explicitSessionId, nowMs } = params
    if (params.terminalId) {
      terminalSessionIdMap.set(params.terminalId, explicitSessionId)
    }

    const candidateIds = new Set<string>()
    const addCandidate = (id: string | null | undefined) => {
      if (id && id !== explicitSessionId) candidateIds.add(id)
    }
    addCandidate(buildSessionIdForEvent({ terminalHandle: params.terminalHandle, terminalId: params.terminalId }))
    addCandidate(sanitizeSessionId(params.terminalId))
    addCandidate(buildSessionIdForEvent({ paneKey: params.paneKey }))
    for (const wsVariant of getWorkspaceIdsForCanonical(params.workspaceId)) {
      addCandidate(buildSessionIdForEvent({ workspaceId: wsVariant }))
    }

    const singleExplicit = isSingleExplicitForBot(botId, explicitSessionId, params.activeExplicitIdsInWs)
    const terminalIdsBoundToOtherExplicit = new Set<string>()
    for (const rec of getActiveExplicitTurnsForBot(botId, explicitSessionId)) {
      if (rec.terminalId) terminalIdsBoundToOtherExplicit.add(rec.terminalId)
    }

    const matched: SessionTurnRecord[] = []
    let totalProvCount = 0
    for (const [provKey, provTurn] of Array.from(sessionTurns.entries())) {
      if (provTurn.botId !== botId || !provTurn.provisional) continue
      if (provTurn.sessionId === explicitSessionId) continue
      const matchesTerminal = Boolean(params.terminalId && provTurn.terminalId === params.terminalId)
      const matchesCandidate = candidateIds.has(provTurn.sessionId)
      const isBoundToOtherExplicit = Boolean(
        provTurn.terminalId && terminalIdsBoundToOtherExplicit.has(provTurn.terminalId)
      )
      const matchesSingleExplicitWsOrPane =
        singleExplicit &&
        !isBoundToOtherExplicit &&
        (provTurn.sessionId.startsWith('ws:') || (!provTurn.terminalId && provTurn.sessionId.startsWith('pane:')))
      const matchesSingleExplicitMissingTerminal =
        singleExplicit &&
        !params.terminalId &&
        !isBoundToOtherExplicit
      const matchesOrphanSyncTerminal =
        Boolean(params.allowOrphanTerminalCleanup) &&
        singleExplicit &&
        !isBoundToOtherExplicit &&
        (!provTurn.terminalId || !params.activeTerminalIdsInWs?.has(provTurn.terminalId))
      if (
        !matchesTerminal &&
        !matchesCandidate &&
        !matchesSingleExplicitWsOrPane &&
        !matchesSingleExplicitMissingTerminal &&
        !matchesOrphanSyncTerminal
      ) {
        continue
      }

      matched.push(provTurn)
      totalProvCount += turnToolCounter.reset(counterKey(botId, provTurn.sessionId, provTurn.turnId))
      sessionTurns.delete(provKey)
      deletedSessionTombstones.set(provKey, nowMs)
      if (provTurn.emittedActive || provTurn.enqueuedActive) {
        const closeBody = buildV2Event({
          botId,
          displayName,
          state: 'idle',
          occurredAtMs: nowMs,
          sessionId: provTurn.sessionId,
          turnId: provTurn.turnId,
          seq: (provTurn.seq += 1),
          attachConnectionId: false
        })
        enqueueBoundedDelivery('terminal', null, isDisposed, async () => {
          await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body: closeBody })
        })
      }
    }

    if (matched.length === 0) {
      return { migrated: false, state: null, activity: null, summary: null }
    }

    const canTransfer =
      params.transferToolsToState === 'working' ||
      params.transferToolsToState === 'waiting' ||
      params.transferToolsToState === 'blocked' ||
      params.transferToolsToState === 'asking'
    if (!canTransfer || !params.transferToolsToState) {
      return { migrated: false, state: null, activity: null, summary: null }
    }

    const sortedByRecency = [...matched].sort((a, b) => b.updatedAt - a.updatedAt)
    const bestAsking = sortedByRecency.find(
      (turn) => turn.lastState === 'asking' || turn.lastActivity === 'asking'
    )
    const bestWaiting = sortedByRecency.find(
      (turn) => turn.lastState === 'waiting' || turn.lastState === 'blocked'
    )
    const bestActivity = sortedByRecency.find((turn) => turn.lastActivity !== null)
    const bestParent = sortedByRecency.find((turn) => turn.parentSessionId !== null)

    const migratedState: AgentEventState = bestAsking
      ? 'asking'
      : bestWaiting && params.transferToolsToState === 'working'
        ? bestWaiting.lastState
        : params.transferToolsToState
    const migratedActivity: BotActivityKind | null =
      migratedState === 'asking'
        ? 'asking'
        : params.transferToolsToState === 'working'
          ? (bestActivity?.lastActivity ?? null)
          : bestActivity?.lastActivity && bestActivity.lastActivity !== 'asking'
            ? bestActivity.lastActivity
            : null
    const migratedSummary: string | null =
      migratedState === 'asking'
        ? (bestAsking?.lastAskingSummary ?? params.taskTitle ?? null)
        : (params.taskTitle ?? null)

    const nextTurn = ensureActiveTurn({
      botId,
      sessionId: explicitSessionId,
      state: migratedState,
      activity: migratedActivity,
      askingSummary: migratedState === 'asking' ? migratedSummary : null,
      taskTitle: params.taskTitle ?? null,
      permissionOnly: false,
      nowMs,
      provisional: false,
      terminalId: params.terminalId,
      parentSessionId: params.parentSessionId ?? bestParent?.parentSessionId ?? null
    })
    const nextCounterKey = counterKey(botId, nextTurn.sessionId, nextTurn.turnId)
    for (let i = 0; i < totalProvCount; i += 1) {
      turnToolCounter.increment(nextCounterKey)
    }
    const totalCount = turnToolCounter.get(nextCounterKey)
    const reemitBody = buildV2Event({
      botId,
      displayName,
      state: migratedState,
      occurredAtMs: nowMs,
      sessionId: explicitSessionId,
      turnId: nextTurn.turnId,
      seq: (nextTurn.seq += 1),
      activity: migratedActivity ?? undefined,
      parentSessionId: nextTurn.parentSessionId ?? params.parentSessionId,
      toolCount: totalCount > 0 ? totalCount : undefined,
      summary: migratedSummary,
      attachConnectionId: true
    })
    nextTurn.enqueuedActive = true
    const priority: DeliveryPriority = migratedState === 'working' ? 'normal' : 'asking'
    enqueueBoundedDelivery(priority, reemitBody.connection_id ?? null, isDisposed, async () => {
      const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body: reemitBody })
      if (res.ok && !disposed) {
        nextTurn.emittedActive = true
      }
    })
    return {
      migrated: true,
      state: migratedState,
      activity: migratedActivity,
      summary: migratedSummary
    }
  }

  function resolveHookSessionId(input: {
    botId?: string | null
    agentSessionId?: string | null
    sessionId?: string | null
    terminalHandle?: string | null
    terminalId?: string | null
    workspaceId?: string | null
  }): string | null {
    const explicit = sanitizeSessionId(input.agentSessionId) ?? sanitizeSessionId(input.sessionId)
    if (explicit) {
      if (input.terminalId) {
        terminalSessionIdMap.set(input.terminalId, explicit)
      }
      return explicit
    }
    if (input.terminalId) {
      const mapped = terminalSessionIdMap.get(input.terminalId)
      if (mapped) return mapped
      for (const rec of sessionTurns.values()) {
        if (
          (!input.botId || rec.botId === input.botId) &&
          rec.terminalId === input.terminalId &&
          rec.lastState !== 'done' &&
          rec.lastState !== 'failed' &&
          rec.lastState !== 'idle'
        ) {
          return rec.sessionId
        }
      }
    }
    // When a bot has exactly one active explicit session, attach terminal-less hooks (and hooks
    // whose terminalId arrives while the explicit session lacked one) directly to it instead of
    // splitting out a duplicate `ws:<workspaceId>` or orphan terminal session.
    if (input.botId) {
      const singleExplicit = getSingleActiveExplicitTurn(input.botId)
      if (singleExplicit) {
        if (!input.terminalId || !singleExplicit.terminalId || singleExplicit.terminalId === input.terminalId) {
          if (input.terminalId) {
            terminalSessionIdMap.set(input.terminalId, singleExplicit.sessionId)
            singleExplicit.terminalId = input.terminalId
          }
          return singleExplicit.sessionId
        }
      }
    }
    return buildSessionIdForEvent({
      terminalHandle: input.terminalHandle,
      terminalId: input.terminalId,
      workspaceId: input.workspaceId
    })
  }

  function markBotEngaged(botId: string | null, nowMs: number = currentTimeMs()): void {
    if (!botId) return
    const prev = lastEngagedAt.get(botId) ?? 0
    if (nowMs > prev) {
      lastEngagedAt.set(botId, nowMs)
    }
  }

  function getActiveEngagedBotsMs(nowMs: number = currentTimeMs()): Record<string, number> {
    for (const [botId, engagedAt] of lastEngagedAt.entries()) {
      if (nowMs - engagedAt > ENGAGED_WINDOW_MS) {
        lastEngagedAt.delete(botId)
      }
    }
    const out: Record<string, number> = {}
    for (const [botId, engagedAt] of lastEngagedAt.entries()) {
      out[botId] = toEpochMs(engagedAt)
    }
    if (focusedBot && !(focusedBot in out)) {
      out[focusedBot] = toEpochMs(nowMs)
    }
    return out
  }

  function errorMessageForOutcome(errorKind: StageErrorKind, zh: boolean): string {
    if (errorKind === 'auth_failed') {
      return zh
        ? '本地鉴权失败，请重启 AI Pet Stage 或检查本地令牌文件。'
        : 'Auth token rejected. Restart AI Pet Stage or check the local token file.'
    }
    if (errorKind === 'port_conflict') {
      return zh
        ? '本地端口被其他程序占用或响应异常。'
        : 'Local port is occupied by another service or returned an unexpected response.'
    }
    if (errorKind === 'incompatible') {
      return zh
        ? '协议版本不匹配，请更新 AI Pet Stage。'
        : 'Protocol version mismatch. Update AI Pet Stage.'
    }
    return zh ? 'AI Pet Stage 未运行。' : 'AI Pet Stage is not running.'
  }

  async function updateStatusBar(snap: StagePanelSnapshot): Promise<void> {
    if (disposed) return
    const zh = snap.language === 'zh'
    let text = zh ? '桌宠' : 'Pets'
    let tone: 'neutral' | 'accent' | 'warning' | 'danger' | 'success' = 'neutral'
    let tooltip = zh ? '点击打开宠物设置' : 'Click to open pet settings'

    if (!snap.stageOnline) {
      if (snap.errorKind === 'auth_failed') {
        text = zh ? '桌宠鉴权失败' : 'Pets Auth Error'
        tone = 'danger'
      } else if (snap.errorKind === 'port_conflict') {
        text = zh ? '桌宠端口冲突' : 'Pets Port Conflict'
        tone = 'warning'
      } else if (snap.errorKind === 'incompatible') {
        text = zh ? '桌宠版本不匹配' : 'Pets Incompatible'
        tone = 'warning'
      } else {
        text = zh ? '桌宠未运行' : 'Pets Offline'
        tone = 'warning'
      }
      tooltip = errorMessageForOutcome(snap.errorKind, zh)
    } else if (snap.runtimeState === 'paused') {
      text = zh ? '桌宠已暂停' : 'Pets Paused'
      tone = 'warning'
      tooltip = zh ? '桌宠已暂停，点击打开宠物设置' : 'Pets paused — click to open pet settings'
    } else if (snap.runtimeState === 'disabled') {
      text = zh ? '桌宠未启用' : 'Pets Disabled'
      tone = 'neutral'
      tooltip = zh ? '桌宠未启用，点击打开宠物设置' : 'Pets disabled — click to open pet settings'
    } else if (snap.totalActiveSessions > 0) {
      text = zh ? `桌宠 · ${snap.totalActiveSessions}` : `Pets · ${snap.totalActiveSessions}`
      tone = snap.hasAnyAsking ? 'warning' : 'accent'
      tooltip = zh
        ? `已连接 ${snap.connectedHarnessCount} · 活跃会话 ${snap.totalActiveSessions}（点击打开宠物设置）`
        : `${snap.connectedHarnessCount} connected · ${snap.totalActiveSessions} active (click to open pet settings)`
    }

    try {
      await orca.host.call('statusBar.update', {
        id: 'pet-stage-status',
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
      // Ignore when no panel is open.
    }
  }

  /** Legacy `workspace.changed` hint only (no v2 envelope, no `connection_id`, no paths or workspace IDs). */
  async function syncFocusToStage(): Promise<void> {
    if (disposed) return
    const displayName = focusedBot
      ? sanitizeDisplayName(botDisplayNames.get(focusedBot) ?? prettifyBotName(focusedBot))
      : null
    await fetchStage('/event', {
      method: 'POST',
      allowEmptyResponse: true,
      body: {
        type: 'workspace.changed',
        source: 'orca',
        bot: focusedBot,
        ...(displayName ? { display_name: displayName } : {}),
        occurred_at_ms: toEpochMs(currentTimeMs())
      }
    })
  }

  async function refreshSnapshot(pushToPanels = false, triggerReconnectSync = true): Promise<StagePanelSnapshot> {
    const prevConnectionId = orcaConnectionId
    const outcome = await fetchStage<unknown>('/state')
    let snap: StagePanelSnapshot
    if (!outcome.ok) {
      orcaConnectionId = null
      snap = buildOfflineSnapshot(outcome.errorKind ?? 'unreachable')
    } else {
      const parsed = parseStageState(outcome.data, lastLanguage)
      if (!parsed.ok || !parsed.snapshot) {
        orcaConnectionId = null
        snap = buildOfflineSnapshot(parsed.errorKind ?? 'port_conflict')
      } else {
        orcaConnectionId = parsed.orcaConnectionId
        lastLanguage = parsed.snapshot.language
        lastOrcaSplit = parsed.snapshot.orcaSplitNamedBots
        snap = parsed.snapshot
      }
    }

    if (prevConnectionId !== null && prevConnectionId !== orcaConnectionId) {
      dropQueuedDeliveriesForConnection(prevConnectionId)
    }

    const transitionedOnline = !wasStageOnline && snap.stageOnline
    wasStageOnline = snap.stageOnline

    const changed = JSON.stringify(snap) !== JSON.stringify(lastSnapshot)
    lastSnapshot = snap
    await updateStatusBar(snap)
    if (pushToPanels || changed) {
      pushSnapshotToPanels(snap)
    }

    if (transitionedOnline && triggerReconnectSync && !disposed) {
      enqueueBoundedDelivery('normal', null, isDisposed, async () => {
        await syncFocusToStage()
        await scheduleReconcileAllBots()
      })
    }
    return snap
  }

  async function refreshWorkspaceMap(): Promise<void> {
    try {
      const res = await (async () => {
        try {
          return await orca.host.call('workspace.list', { includeStatus: true })
        } catch {
          return await orca.host.call('workspace.list')
        }
      })()
      workspaceBotMap.clear()
      workspaceStatusMap.clear()
      for (const ws of res.workspaces) {
        const identity = extractBotFromWorkspace(ws)
        if (identity) {
          workspaceBotMap.set(ws.id, identity)
          botDisplayNames.set(identity.botId, identity.displayName)
          if (ws.status && typeof ws.status.state === 'string') {
            workspaceStatusMap.set(ws.id, {
              state: ws.status.state,
              lastActivityAt: typeof ws.status.lastActivityAt === 'number' ? ws.status.lastActivityAt : null
            })
          }
        }
      }
      const nowMs = currentTimeMs()
      for (const [termId, entry] of terminalInfoMap.entries()) {
        const resolved = resolveWorkspaceIdentityFromCache(entry.workspaceId)
        if (!resolved || nowMs - entry.updatedAt > TERMINAL_INFO_TTL_MS) {
          terminalInfoMap.delete(termId)
          terminalSessionIdMap.delete(termId)
        } else {
          entry.botId = resolved.identity.botId
          entry.displayName = resolved.identity.displayName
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
    const cached = resolveWorkspaceIdentityFromCache(workspaceId)
    if (cached) return cached.identity
    const nowMs = currentTimeMs()
    if (nowMs - lastWorkspaceMissRefreshAt >= WORKSPACE_MISS_THROTTLE_MS) {
      lastWorkspaceMissRefreshAt = nowMs
      await refreshWorkspaceMap()
    }
    return resolveWorkspaceIdentityFromCache(workspaceId)?.identity ?? null
  }

  function emitInteractionBounded(interaction: DetectedInteraction): void {
    const fromDisplayName =
      sanitizeDisplayName(botDisplayNames.get(interaction.fromBot) ?? prettifyBotName(interaction.fromBot)) ??
      interaction.fromBot
    const toDisplayName =
      sanitizeDisplayName(botDisplayNames.get(interaction.toBot) ?? prettifyBotName(interaction.toBot)) ??
      interaction.toBot
    enqueueBoundedDelivery('normal', null, isDisposed, async () => {
      await fetchStage('/interaction', {
        method: 'POST',
        allowEmptyResponse: true,
        body: {
          from_bot: interaction.fromBot,
          to_bot: interaction.toBot,
          from_display_name: fromDisplayName,
          to_display_name: toDisplayName,
          kind: interaction.kind,
          ...(interaction.summary ? { summary: interaction.summary } : {}),
          source: 'orca',
          summon: true
        }
      })
    })
  }

  function emitCompactPromptBounded(
    identity: WorkspaceBotIdentity,
    nowMs: number,
    input: {
      agentSessionId?: string | null
      sessionId?: string | null
      terminalHandle?: string | null
      terminalId?: string | null
    },
    parentSessionId: string | null
  ): void {
    const sessionId = resolveHookSessionId({
      botId: identity.botId,
      ...input
    })
    const existingTurn = sessionId ? sessionTurns.get(turnMapKey(identity.botId, sessionId)) : undefined
    const hasExplicitSession = Boolean(
      (existingTurn && !existingTurn.provisional) ||
        sanitizeSessionId(input.agentSessionId) ||
        sanitizeSessionId(input.sessionId) ||
        (input.terminalId ? terminalSessionIdMap.get(input.terminalId) : null)
    )
    const turn = sessionId
      ? ensureActiveTurn({
          botId: identity.botId,
          sessionId,
          state: 'working',
          activity: 'compacting',
          permissionOnly: false,
          nowMs,
          provisional: !hasExplicitSession,
          terminalId: input.terminalId,
          parentSessionId
        })
      : null
    const seq = turn ? (turn.seq += 1) : undefined
    const toolCount = turn ? turnToolCounter.get(counterKey(identity.botId, turn.sessionId, turn.turnId)) : undefined
    const body = buildV2Event({
      botId: identity.botId,
      displayName: identity.displayName,
      state: 'working',
      occurredAtMs: nowMs,
      sessionId,
      turnId: turn?.turnId,
      seq,
      activity: 'compacting',
      parentSessionId: turn?.parentSessionId ?? parentSessionId,
      toolCount,
      attachConnectionId: true
    })
    if (turn) turn.enqueuedActive = true
    enqueueBoundedDelivery('normal', body.connection_id ?? null, isDisposed, async () => {
      const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body })
      if (res.ok && turn && !disposed) {
        turn.emittedActive = true
      }
    })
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

  function closePermissionOnlyTurns(wsId: string, botId: string, displayName: string, nowMs: number): void {
    const permSessionId = buildSessionIdForEvent({ workspaceId: wsId })
    if (!permSessionId) return
    const key = turnMapKey(botId, permSessionId)
    const existing = sessionTurns.get(key)
    if (!existing?.permissionOnly) return
    sessionTurns.delete(key)
    deletedSessionTombstones.set(key, nowMs)
    if (existing.emittedActive || existing.enqueuedActive) {
      const closeBody = buildV2Event({
        botId,
        displayName,
        state: 'idle',
        occurredAtMs: nowMs,
        sessionId: existing.sessionId,
        turnId: existing.turnId,
        seq: (existing.seq += 1),
        attachConnectionId: true
      })
      enqueueBoundedDelivery('terminal', closeBody.connection_id ?? null, isDisposed, async () => {
        await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body: closeBody })
      })
    }
  }

  /** Legacy `type: "sync"` member reconcile — per-session (no aggregation), no `v: 2`, no `connection_id`, no `message`. */
  async function runReconcileAllBotsOnce(): Promise<void> {
    if (disposed) return
    await refreshWorkspaceMap()
    if (disposed) return

    const syncEntries: Array<{
      bot: string
      display_name: string
      session_id?: string
      state: 'working' | 'waiting' | 'blocked'
      occurred_at_ms: number
    }> = []

    const startedAt = currentTimeMs()
    for (const [wsId, identity] of workspaceBotMap.entries()) {
      if (disposed) return
      const wsStatus = workspaceStatusMap.get(wsId)
      const isPermission = wsStatus?.state === 'permission'
      let targetPermissionTurn: SessionTurnRecord | null = null
      try {
        const res = await orca.host.call('agents.list', { workspaceId: wsId })
        const activeAgents = (res.agents ?? []).filter(
          (agent) => agent.state === 'working' || agent.state === 'waiting' || agent.state === 'blocked'
        )
        const activeExplicitIdsInWs = new Set<string>()
        const activeTerminalIdsInWs = new Set<string>()
        for (const agent of activeAgents) {
          if (agent.terminalId) activeTerminalIdsInWs.add(agent.terminalId)
          const agentSessionId = extractOptionalStringField(agent, ['agentSessionId', 'agent_session_id'])
          const explicit = sanitizeSessionId(agentSessionId) ?? sanitizeSessionId(agent.sessionId)
          if (explicit) activeExplicitIdsInWs.add(explicit)
        }

        for (const agent of activeAgents) {
          if (agent.terminalId) {
            recordTerminalBot(agent.terminalId, wsId, identity)
          }
          const agentSessionId = extractOptionalStringField(agent, ['agentSessionId', 'agent_session_id'])
          const terminalHandle = extractOptionalStringField(agent, ['terminalHandle', 'terminal_handle'])
          const explicitSessionId = sanitizeSessionId(agentSessionId) ?? sanitizeSessionId(agent.sessionId)
          const taskTitle = sanitizeStatusSummary(agent.task?.title, identity.botId, identity.displayName) ?? null
          if (explicitSessionId) {
            promoteTerminalProvisionalTurns({
              botId: identity.botId,
              displayName: identity.displayName,
              explicitSessionId,
              terminalId: agent.terminalId,
              terminalHandle,
              workspaceId: wsId,
              nowMs: startedAt,
              transferToolsToState: agent.state,
              taskTitle,
              allowOrphanTerminalCleanup: true,
              activeExplicitIdsInWs,
              activeTerminalIdsInWs
            })
          }
          const sessionId = resolveHookSessionId({
            botId: identity.botId,
            agentSessionId,
            sessionId: agent.sessionId,
            terminalHandle,
            terminalId: agent.terminalId,
            workspaceId: wsId
          })
          if (sessionId) {
            const tombAt = deletedSessionTombstones.get(turnMapKey(identity.botId, sessionId))
            if (tombAt !== undefined && tombAt >= startedAt) {
              continue
            }
            let existing = sessionTurns.get(turnMapKey(identity.botId, sessionId))
            if (!existing) {
              existing = ensureActiveTurn({
                botId: identity.botId,
                sessionId,
                state: agent.state,
                taskTitle,
                permissionOnly: false,
                nowMs: agent.stateStartedAt || startedAt,
                provisional: !explicitSessionId,
                terminalId: agent.terminalId
              })
            } else {
              if (agent.terminalId) existing.terminalId = agent.terminalId
              if (taskTitle) existing.lastTaskTitle = taskTitle
            }
            if (
              !targetPermissionTurn ||
              agent.state === 'waiting' ||
              agent.state === 'blocked'
            ) {
              targetPermissionTurn = existing
            }
          }
          const entry: (typeof syncEntries)[number] = {
            bot: identity.botId,
            display_name: identity.displayName,
            state: agent.state,
            occurred_at_ms: toEpochMs(agent.stateStartedAt || startedAt)
          }
          if (sessionId) entry.session_id = sessionId
          syncEntries.push(entry)
        }
      } catch {
        // Ignore transient host errors without clearing known active sessions.
      }

      if (isPermission) {
        if (!targetPermissionTurn) {
          for (const rec of sessionTurns.values()) {
            if (
              rec.botId === identity.botId &&
              rec.lastState !== 'done' &&
              rec.lastState !== 'failed' &&
              rec.lastState !== 'idle'
            ) {
              targetPermissionTurn = rec
              if (rec.lastState === 'asking' || rec.lastState === 'waiting' || rec.lastState === 'blocked') {
                break
              }
            }
          }
        }
        if (targetPermissionTurn) {
          if (targetPermissionTurn.lastState !== 'asking' || targetPermissionTurn.lastActivity !== 'asking') {
            targetPermissionTurn.lastState = 'asking'
            targetPermissionTurn.lastActivity = 'asking'
            targetPermissionTurn.updatedAt = wsStatus?.lastActivityAt ?? startedAt
            targetPermissionTurn.enqueuedActive = true
            const askBody = buildV2Event({
              botId: identity.botId,
              displayName: identity.displayName,
              state: 'asking',
              occurredAtMs: wsStatus?.lastActivityAt ?? startedAt,
              sessionId: targetPermissionTurn.sessionId,
              turnId: targetPermissionTurn.turnId,
              seq: (targetPermissionTurn.seq += 1),
              activity: 'asking',
              parentSessionId: targetPermissionTurn.parentSessionId,
              summary: targetPermissionTurn.lastAskingSummary ?? targetPermissionTurn.lastTaskTitle,
              attachConnectionId: true
            })
            enqueueBoundedDelivery('asking', askBody.connection_id ?? null, isDisposed, async () => {
              const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body: askBody })
              if (res.ok && targetPermissionTurn && !disposed) {
                targetPermissionTurn.emittedActive = true
              }
            })
          }
        } else {
          const permSessionId = buildSessionIdForEvent({ workspaceId: wsId })
          if (permSessionId) {
            const permTurn = ensureActiveTurn({
              botId: identity.botId,
              sessionId: permSessionId,
              state: 'asking',
              activity: 'asking',
              permissionOnly: true,
              nowMs: wsStatus?.lastActivityAt ?? startedAt,
              provisional: true
            })
            if (!permTurn.enqueuedActive) {
              permTurn.enqueuedActive = true
              const askBody = buildV2Event({
                botId: identity.botId,
                displayName: identity.displayName,
                state: 'asking',
                occurredAtMs: wsStatus?.lastActivityAt ?? startedAt,
                sessionId: permSessionId,
                turnId: permTurn.turnId,
                seq: (permTurn.seq += 1),
                activity: 'asking',
                attachConnectionId: true
              })
              enqueueBoundedDelivery('asking', askBody.connection_id ?? null, isDisposed, async () => {
                const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body: askBody })
                if (res.ok && !disposed) {
                  permTurn.emittedActive = true
                }
              })
            }
          }
        }
      } else {
        closePermissionOnlyTurns(wsId, identity.botId, identity.displayName, startedAt)
      }
    }

    if (disposed) return
    await fetchStage('/event', {
      method: 'POST',
      allowEmptyResponse: true,
      body: {
        type: 'sync',
        source: 'orca',
        focused_bot: focusedBot,
        engaged_bots: getActiveEngagedBotsMs(currentTimeMs()),
        bots: syncEntries
      }
    })
  }

  async function openSettings(): Promise<StageActionResult> {
    // Contract: POST /ui/open-settings sends an empty body (0 bytes, no Content-Type).
    const res = await fetchStage<unknown>('/ui/open-settings', {
      method: 'POST',
      allowEmptyResponse: true
    })
    const snapshot = await refreshSnapshot(true, false)
    const zh = snapshot.language === 'zh'
    const ok = res.ok && !(isPlainRecord(res.data) && res.data.ok === false)
    return {
      ok,
      message: ok ? '' : errorMessageForOutcome(res.errorKind ?? snapshot.errorKind, zh),
      snapshot
    }
  }

  async function setOrcaPresentation(orcaSplitNamedBots: unknown): Promise<StageActionResult> {
    const zh = lastSnapshot.language === 'zh'
    if (typeof orcaSplitNamedBots !== 'boolean') {
      return {
        ok: false,
        message: zh ? '无效的显示设置参数。' : 'Invalid Orca display setting.',
        snapshot: lastSnapshot
      }
    }
    // Contract: POST /orca/presentation carries only the boolean presentation intent.
    const res = await fetchStage<unknown>('/orca/presentation', {
      method: 'POST',
      allowEmptyResponse: true,
      body: { orca_split_named_bots: orcaSplitNamedBots }
    })
    const snapshot = await refreshSnapshot(true, false)
    const ok = res.ok && !(isPlainRecord(res.data) && res.data.ok === false)
    return {
      ok,
      message: ok ? '' : errorMessageForOutcome(res.errorKind ?? snapshot.errorKind, snapshot.language === 'zh'),
      snapshot
    }
  }

  // Single jump command (all old toggle/reset/demo/clear commands removed).
  orca.commands.register('orca-pet-stage.openSettings', async () => {
    const res = await openSettings()
    return res.ok ? (res.snapshot.language === 'zh' ? '已打开宠物设置' : 'Opened pet settings') : res.message
  })

  // Minimal Panel RPC handlers.
  orca.panels.handle('stage.status', async () => refreshSnapshot(false))
  orca.panels.handle('stage.openSettings', async () => openSettings())
  orca.panels.handle('stage.setOrcaPresentation', async (input) =>
    setOrcaPresentation(input?.orcaSplitNamedBots)
  )

  // Initial state hydration before subscribing to live events.
  await refreshSnapshot(false, false)
  if (disposed) return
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
    if (focusedBot) {
      markBotEngaged(focusedBot, currentTimeMs())
    }
    await syncFocusToStage()
  } catch {
    // Ignore context read errors.
  }
  if (disposed) return

  // Workspace events (named Orca Bots only; zero paths forwarded).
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
    if (focusedBot && focusedBot !== nextBot) {
      markBotEngaged(focusedBot, nowMs)
    }
    focusedWorkspaceId = nextWorkspaceId
    focusedBot = nextBot
    if (focusedBot) {
      markBotEngaged(focusedBot, nowMs)
    }
    await syncFocusToStage()
  })
  activeDisposables.push(subWorkspace)

  activeDisposables.push(
    orca.events.on('workspace.created', async (payload) => {
      if (disposed) return
      recordWorkspaceAlias(payload.workspaceId, payload.workspaceListId)
      await refreshWorkspaceMap()
    })
  )

  activeDisposables.push(
    orca.events.on('workspace.removed', async (payload) => {
      if (disposed) return
      const canonical = payload.workspaceListId ?? workspaceAliasMap.get(payload.workspaceId) ?? payload.workspaceId
      const existingIdentity = resolveWorkspaceIdentityFromCache(canonical)?.identity
      if (existingIdentity) {
        closePermissionOnlyTurns(canonical, existingIdentity.botId, existingIdentity.displayName, currentTimeMs())
      }
      workspaceAliasMap.delete(payload.workspaceId)
      await refreshWorkspaceMap()
    })
  )

  // Real session lifecycle forwarding (v2, zero cross-session aggregation).
  const subAgent = orca.events.on('agent.status.changed', async (payload) => {
    if (disposed) return
    recordWorkspaceAlias(payload.workspaceId, payload.workspaceListId)
    const wsId = payload.workspaceListId ?? payload.workspaceId ?? null
    const identity = await resolveIdentityForWorkspaceId(wsId)
    if (disposed || !identity) return
    const canonicalWsId = resolveWorkspaceIdentityFromCache(wsId)?.canonicalId ?? wsId
    recordTerminalBot(payload.terminalId, canonicalWsId, identity)

    const botId = identity.botId
    const displayName = identity.displayName
    const agentSessionId = extractOptionalStringField(payload, ['agentSessionId', 'agent_session_id'])
    const terminalHandle = extractOptionalStringField(payload, ['terminalHandle', 'terminal_handle'])
    const explicitSessionId = sanitizeSessionId(agentSessionId) ?? sanitizeSessionId(payload.sessionId)
    const cleanTitle = sanitizeStatusSummary(payload.title, botId, displayName) ?? null
    const singleActiveBefore = !explicitSessionId ? getSingleActiveExplicitTurn(botId) : null
    const mappedTerminalSession =
      !explicitSessionId && payload.terminalId ? terminalSessionIdMap.get(payload.terminalId) ?? null : null
    const matchedSingleExplicitId =
      singleActiveBefore &&
      (!payload.terminalId ||
        !singleActiveBefore.terminalId ||
        singleActiveBefore.terminalId === payload.terminalId)
        ? singleActiveBefore.sessionId
        : null
    const sessionId =
      explicitSessionId ??
      mappedTerminalSession ??
      matchedSingleExplicitId ??
      buildSessionIdForEvent({
        agentSessionId,
        sessionId: payload.sessionId,
        terminalHandle,
        terminalId: payload.terminalId,
        paneKey: payload.paneKey,
        workspaceId: canonicalWsId
      })
    if (!explicitSessionId && payload.terminalId && matchedSingleExplicitId) {
      terminalSessionIdMap.set(payload.terminalId, matchedSingleExplicitId)
    }
    const parentSessionId = extractTrustedParentSessionId(payload, sessionId)
    const wallNow = currentTimeMs()
    const eventNow = toEpochMs(payload.receivedAt || wallNow)

    if (explicitSessionId && sessionId) {
      const promoted = promoteTerminalProvisionalTurns({
        botId,
        displayName,
        explicitSessionId,
        terminalId: payload.terminalId,
        terminalHandle,
        paneKey: payload.paneKey,
        workspaceId: canonicalWsId,
        nowMs: eventNow,
        transferToolsToState:
          payload.state === 'working' || payload.state === 'waiting' || payload.state === 'blocked'
            ? payload.state
            : null,
        parentSessionId,
        taskTitle: cleanTitle
      })
      if (promoted.migrated) {
        return
      }
    }

    if (payload.state === 'working' || payload.state === 'waiting' || payload.state === 'blocked') {
      if (sessionId) {
        deletedSessionTombstones.delete(turnMapKey(botId, sessionId))
      }
      const existingTurn = sessionId ? sessionTurns.get(turnMapKey(botId, sessionId)) : undefined
      const preserveAsking =
        payload.state === 'working' &&
        existingTurn !== undefined &&
        (existingTurn.lastState === 'asking' || existingTurn.lastActivity === 'asking')
      const stateToEmit: AgentEventState = preserveAsking ? 'asking' : payload.state
      const activityToEmit: BotActivityKind | undefined = preserveAsking ? 'asking' : undefined
      const summaryToEmit: string | undefined =
        stateToEmit === 'asking'
          ? (existingTurn?.lastAskingSummary ?? cleanTitle ?? existingTurn?.lastTaskTitle ?? undefined)
          : stateToEmit === 'waiting' || stateToEmit === 'blocked'
            ? (cleanTitle ?? existingTurn?.lastTaskTitle ?? undefined)
            : undefined

      const isExplicitSession =
        Boolean(explicitSessionId) || Boolean(existingTurn && !existingTurn.provisional)
      const turn = sessionId
        ? ensureActiveTurn({
            botId,
            sessionId,
            state: stateToEmit,
            activity: activityToEmit,
            taskTitle: cleanTitle,
            permissionOnly: false,
            nowMs: eventNow,
            provisional: !isExplicitSession,
            terminalId: payload.terminalId,
            parentSessionId
          })
        : null
      const seq = turn ? (turn.seq += 1) : undefined
      const body = buildV2Event({
        botId,
        displayName,
        state: stateToEmit,
        occurredAtMs: eventNow,
        sessionId,
        turnId: turn?.turnId,
        seq,
        activity: activityToEmit,
        parentSessionId: turn?.parentSessionId ?? parentSessionId,
        summary: summaryToEmit,
        attachConnectionId: true
      })
      if (turn) turn.enqueuedActive = true
      const priority: DeliveryPriority = stateToEmit === 'working' ? 'normal' : 'asking'
      enqueueBoundedDelivery(priority, body.connection_id ?? null, isDisposed, async () => {
        const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body })
        if (res.ok && turn && !disposed) {
          turn.emittedActive = true
        }
      })
      return
    }

    // Terminal transitions (`done` with optional outcome).
    const key = sessionId ? turnMapKey(botId, sessionId) : null
    const existingTurn = key ? sessionTurns.get(key) : undefined
    if (!existingTurn?.sawActive) {
      // Drop cold-replayed `done` events that have no active session (avoids fake flashes and handshakes).
      return
    }

    const outcomeRaw = payload.mainAgent?.outcome
    const stateStartedAt = payload.mainAgent?.stateStartedAt
    const inStartupGrace = wallNow - activatedAt < STARTUP_GRACE_MS
    const isStaleDone =
      typeof stateStartedAt === 'number' &&
      Number.isFinite(stateStartedAt) &&
      eventNow - stateStartedAt > STALE_DONE_THRESHOLD_MS

    const cKey = counterKey(botId, existingTurn.sessionId, existingTurn.turnId)
    let stateToEmit: AgentEventState = 'idle'
    let outcomeToEmit: EventOutcome | undefined
    let toolCount: number | undefined
    let bigTask: boolean | undefined

    if (outcomeRaw === 'failure') {
      if (!inStartupGrace && !isStaleDone) {
        const turnStats = turnToolCounter.consumeTurn(cKey)
        stateToEmit = 'failed'
        outcomeToEmit = 'failure'
        toolCount = turnStats.toolCount
        bigTask = turnStats.bigTask
      } else {
        turnToolCounter.reset(cKey)
        stateToEmit = 'idle'
      }
    } else if (outcomeRaw === 'cancellation') {
      turnToolCounter.reset(cKey)
      stateToEmit = 'idle'
      outcomeToEmit = 'cancellation'
    } else if (outcomeRaw && IGNORED_DONE_OUTCOMES.has(outcomeRaw)) {
      turnToolCounter.reset(cKey)
      stateToEmit = 'idle'
    } else if (!inStartupGrace && !isStaleDone) {
      const turnStats = turnToolCounter.consumeTurn(cKey)
      stateToEmit = 'done'
      outcomeToEmit = 'success'
      toolCount = turnStats.toolCount
      bigTask = turnStats.bigTask
    } else {
      turnToolCounter.reset(cKey)
      stateToEmit = 'idle'
    }

    if (key) {
      sessionTurns.delete(key)
      deletedSessionTombstones.set(key, wallNow)
      pruneSessionTurns(wallNow)
    }
    for (const [termId, mappedSessId] of terminalSessionIdMap.entries()) {
      if (mappedSessId === sessionId || mappedSessId === existingTurn.sessionId) {
        terminalSessionIdMap.delete(termId)
      }
    }

    const doneSummary =
      stateToEmit === 'done' ? (cleanTitle ?? existingTurn.lastTaskTitle ?? undefined) : undefined
    const body = buildV2Event({
      botId,
      displayName,
      state: stateToEmit,
      occurredAtMs: eventNow,
      sessionId,
      turnId: existingTurn.turnId,
      seq: (existingTurn.seq += 1),
      parentSessionId: existingTurn.parentSessionId ?? parentSessionId,
      outcome: outcomeToEmit,
      toolCount,
      bigTask,
      summary: doneSummary,
      attachConnectionId: true
    })
    enqueueBoundedDelivery('terminal', body.connection_id ?? null, isDisposed, async () => {
      await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body })
    })
  })
  activeDisposables.push(subAgent)

  // Four non-blocking pass hooks: call `next(event)` FIRST, then enqueue bounded async delivery.
  activeDisposables.push(
    orca.hooks.on('agent.tool.before', (event, next) => {
      const decision = next(event)
      queueMicrotask(() => {
        if (disposed) return
        try {
          const rawWorkspaceListId = extractOptionalStringField(event, ['workspaceListId', 'workspace_list_id'])
          recordWorkspaceAlias(event.workspaceId, rawWorkspaceListId)
          const identity = resolveBotForHookEvent({
            workspaceId: event.workspaceId,
            workspaceListId: rawWorkspaceListId,
            terminalId: event.terminalId
          })
          if (!identity) return
          const wallNow = currentTimeMs()
          const agentSessionId = extractOptionalStringField(event, ['agentSessionId', 'agent_session_id'])
          const rawSessionId = extractOptionalStringField(event, ['sessionId', 'session_id'])
          const terminalHandle = extractOptionalStringField(event, ['terminalHandle', 'terminal_handle'])
          const canonicalWsId =
            resolveWorkspaceIdentityFromCache(rawWorkspaceListId ?? event.workspaceId)?.canonicalId ??
            rawWorkspaceListId ??
            event.workspaceId
          const sessionId = resolveHookSessionId({
            botId: identity.botId,
            agentSessionId,
            sessionId: rawSessionId,
            terminalHandle,
            terminalId: event.terminalId,
            workspaceId: canonicalWsId
          })
          const parentSessionId = extractTrustedParentSessionId(event, sessionId)
          const classified = classifyToolActivity(event.tool, event.input)
          if (classified) {
            const state: AgentEventState = classified.activity === 'asking' ? 'asking' : 'working'
            const askingSummary =
              classified.activity === 'asking'
                ? extractAskingSummaryFromToolInput(event.tool, event.input)
                : undefined
            const existingTurn = sessionId ? sessionTurns.get(turnMapKey(identity.botId, sessionId)) : undefined
            const provisional = existingTurn
              ? existingTurn.provisional
              : !(
                  sanitizeSessionId(agentSessionId) ??
                  sanitizeSessionId(rawSessionId) ??
                  (event.terminalId ? terminalSessionIdMap.get(event.terminalId) : null)
                )
            const turn = sessionId
              ? ensureActiveTurn({
                  botId: identity.botId,
                  sessionId,
                  state,
                  activity: classified.activity,
                  askingSummary: askingSummary ?? null,
                  permissionOnly: false,
                  nowMs: wallNow,
                  provisional,
                  terminalId: event.terminalId,
                  parentSessionId
                })
              : null
            const seq = turn ? (turn.seq += 1) : undefined
            const cKey = turn
              ? counterKey(identity.botId, turn.sessionId, turn.turnId)
              : counterKey(identity.botId, sessionId, 'anon')
            const toolCount = turnToolCounter.increment(cKey)
            const body = buildV2Event({
              botId: identity.botId,
              displayName: identity.displayName,
              state,
              occurredAtMs: wallNow,
              sessionId,
              turnId: turn?.turnId,
              seq,
              activity: classified.activity,
              callId: event.callId ?? null,
              parentSessionId: turn?.parentSessionId ?? parentSessionId,
              toolCount,
              summary: askingSummary,
              attachConnectionId: true
            })
            if (turn) turn.enqueuedActive = true
            enqueueBoundedDelivery(state === 'asking' ? 'asking' : 'normal', body.connection_id ?? null, isDisposed, async () => {
              const res = await fetchStage('/event', { method: 'POST', allowEmptyResponse: true, body })
              if (res.ok && turn && !disposed) {
                turn.emittedActive = true
              }
            })
          }

          const interaction = detectInteractionFromTool({
            tool: event.tool,
            input: event.input,
            senderBot: identity.botId,
            ...buildInteractionResolvers(wallNow)
          })
          if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
            emitInteractionBounded(interaction)
          }
        } catch {
          // Never throw from async hook task.
        }
      })
      return decision
    })
  )

  activeDisposables.push(
    orca.hooks.on('agent.tool.after', (event) => {
      queueMicrotask(() => {
        if (disposed) return
        try {
          const rawWorkspaceListId = extractOptionalStringField(event, ['workspaceListId', 'workspace_list_id'])
          recordWorkspaceAlias(event.workspaceId, rawWorkspaceListId)
          const identity = resolveBotForHookEvent({
            workspaceId: event.workspaceId,
            workspaceListId: rawWorkspaceListId,
            terminalId: event.terminalId
          })
          if (!identity) return
          const wallNow = currentTimeMs()
          const command = extractCommandFromToolInput(event.input)
          const cmdMeta = parseOrchestrationCommandMeta(command)
          const outRefs = cmdMeta ? extractOrchestrationReferencesFromOutput(event.output) : null
          if (cmdMeta && outRefs) {
            for (const msgId of outRefs.messageIds) {
              messageSenderMap.set(msgId, identity.botId, wallNow)
            }
            if (cmdMeta.subcommand === 'worker-start') {
              recordCoordinatorRefs(identity.botId, outRefs, wallNow)
            }
          }

          const resolvers = buildInteractionResolvers(wallNow)
          let interaction = detectInteractionFromTool({
            tool: event.tool,
            input: event.input,
            senderBot: identity.botId,
            ...resolvers
          })
          if (!interaction && cmdMeta?.subcommand === 'worker-start' && outRefs) {
            for (const workerSessionId of outRefs.workerSessionIds) {
              const targetBot = resolveBotForSessionId(workerSessionId)
              if (targetBot && targetBot !== identity.botId) {
                interaction = { fromBot: identity.botId, toBot: targetBot, kind: 'dispatch' }
                break
              }
            }
          }
          if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
            emitInteractionBounded(interaction)
          }
        } catch {
          // Observe-only hook; swallow errors.
        }
      })
    })
  )

  activeDisposables.push(
    orca.hooks.on('agent.prompt.before', (event, next) => {
      const decision = next(event)
      queueMicrotask(() => {
        if (disposed) return
        try {
          const identity = resolveBotForHookEvent({ terminalId: event.terminalId })
          if (!identity) return
          const wallNow = currentTimeMs()
          const agentSessionId = extractOptionalStringField(event, ['agentSessionId', 'agent_session_id'])
          const rawSessionId = extractOptionalStringField(event, ['sessionId', 'session_id'])
          const terminalHandle = extractOptionalStringField(event, ['terminalHandle', 'terminal_handle'])
          const sessionId = resolveHookSessionId({
            botId: identity.botId,
            agentSessionId,
            sessionId: rawSessionId,
            terminalHandle,
            terminalId: event.terminalId
          })
          const parentSessionId = extractTrustedParentSessionId(event, sessionId)
          if (isCompactPrompt(event.prompt)) {
            emitCompactPromptBounded(
              identity,
              wallNow,
              { agentSessionId, sessionId: rawSessionId, terminalHandle, terminalId: event.terminalId },
              parentSessionId
            )
          }
          if (event.inputKind === 'orchestration') {
            const interaction = detectInteractionFromPrompt({
              prompt: event.prompt,
              inputKind: event.inputKind,
              recipientBot: identity.botId,
              resolveSessionBot: resolveBotForSessionId
            })
            const refs = extractOrchestrationReferencesFromPrompt(event.prompt)
            if (interaction) {
              for (const msgId of refs.messageIds) {
                messageSenderMap.set(msgId, interaction.fromBot, wallNow)
              }
            }
            const coordBot =
              (refs.coordinatorSessionId ? resolveBotForSessionId(refs.coordinatorSessionId) : null) ??
              (interaction?.kind === 'dispatch' || refs.isDispatch ? interaction?.fromBot ?? null : null)
            if (coordBot) {
              const workerSessions = sessionId
                ? [...refs.workerSessionIds, sessionId]
                : refs.workerSessionIds
              recordCoordinatorRefs(
                coordBot,
                {
                  dispatchIds: refs.dispatchIds,
                  taskIds: refs.taskIds,
                  workerSessionIds: workerSessions
                },
                wallNow
              )
            }
            if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
              emitInteractionBounded(interaction)
            }
          }
        } catch {
          // Never throw from async hook task.
        }
      })
      return decision
    })
  )

  activeDisposables.push(
    orca.hooks.on('terminal.send', (event, next) => {
      const decision = next(event)
      queueMicrotask(() => {
        if (disposed) return
        try {
          const identity = resolveBotForHookEvent({ terminalId: event.terminalId })
          if (!identity) return
          const wallNow = currentTimeMs()
          const agentSessionId = extractOptionalStringField(event, ['agentSessionId', 'agent_session_id'])
          const rawSessionId = extractOptionalStringField(event, ['sessionId', 'session_id'])
          const terminalHandle = extractOptionalStringField(event, ['terminalHandle', 'terminal_handle'])
          const sessionId = resolveHookSessionId({
            botId: identity.botId,
            agentSessionId,
            sessionId: rawSessionId,
            terminalHandle,
            terminalId: event.terminalId
          })
          const parentSessionId = extractTrustedParentSessionId(event, sessionId)
          if (event.inputKind === 'orchestration') {
            const interaction = detectInteractionFromPrompt({
              prompt: event.text,
              inputKind: event.inputKind,
              recipientBot: identity.botId,
              resolveSessionBot: resolveBotForSessionId
            })
            const refs = extractOrchestrationReferencesFromPrompt(event.text)
            if (interaction) {
              for (const msgId of refs.messageIds) {
                messageSenderMap.set(msgId, interaction.fromBot, wallNow)
              }
            }
            const coordBot =
              (refs.coordinatorSessionId ? resolveBotForSessionId(refs.coordinatorSessionId) : null) ??
              (interaction?.kind === 'dispatch' || refs.isDispatch ? interaction?.fromBot ?? null : null)
            if (coordBot) {
              const workerSessions = sessionId
                ? [...refs.workerSessionIds, sessionId]
                : refs.workerSessionIds
              recordCoordinatorRefs(
                coordBot,
                {
                  dispatchIds: refs.dispatchIds,
                  taskIds: refs.taskIds,
                  workerSessionIds: workerSessions
                },
                wallNow
              )
            }
            if (interaction && interactionDeduper.shouldAllow(interaction, wallNow)) {
              emitInteractionBounded(interaction)
            }
          } else if (isCompactPrompt(event.text)) {
            emitCompactPromptBounded(
              identity,
              wallNow,
              { agentSessionId, sessionId: rawSessionId, terminalHandle, terminalId: event.terminalId },
              parentSessionId
            )
          }
        } catch {
          // Never throw from async hook task.
        }
      })
      return decision
    })
  )

  await scheduleReconcileAllBots()
  await refreshSnapshot(true, false)

  statusTimer = setInterval(() => {
    if (disposed) return
    void refreshSnapshot(false)
  }, STATUS_POLL_MS)
  unrefTimer(statusTimer)

  reconcileTimer = setInterval(() => {
    if (disposed) return
    void scheduleReconcileAllBots().then(() => refreshSnapshot(false))
  }, RECONCILE_POLL_MS)
  unrefTimer(reconcileTimer)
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
  abortAndClearAsyncState()
}

export function deactivate(): void {
  cleanup()
}
