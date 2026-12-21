import { classifyToolActivity } from './activity-classifier'
import type { BotInteractionKind } from './protocol'

export type { BotInteractionKind }

export const MAX_INTERACTION_SUMMARY_LEN = 36
export const MAX_EVENT_SUMMARY_LEN = 40
export const MAX_RAW_SUMMARY_CHARS = 256
export const DEFAULT_INTERACTION_DEDUPE_MS = 3000
const MAX_PROMPT_HEADER_CHARS = 1024
const MAX_PROMPT_JSON_PARSE_CHARS = 16384
const MAX_PROMPT_HEADER_LINES = 12
const MAX_PROMPT_PAYLOAD_BLOCK_CHARS = 4096
const MAX_PROMPT_PAYLOAD_MARKER_GAP = 32
const MAX_PROMPT_FOOTER_BLOCK_CHARS = 4096
const MAX_PROMPT_FOOTER_LINES = 24
const MAX_DEDUPE_ENTRIES = 256
const MAX_OUTPUT_SCAN_CHARS = 8192

export type OrchestrationSubcommand = 'send' | 'reply' | 'worker-start' | 'ask'

export interface DetectedInteraction {
  fromBot: string
  toBot: string
  kind: BotInteractionKind
  summary?: string
}

export interface InteractionResolvers {
  resolveRecipient?: (rawTarget: string) => string | null
  resolveSessionBot?: (sessionId: string) => string | null
  resolveMessageSender?: (messageId: string) => string | null
  resolveCoordinator?: (ref: {
    dispatchId?: string | null
    taskId?: string | null
    fromSession?: string | null
  }) => string | null
  resolveWorkerTarget?: (ref: {
    worktree?: string | null
    agent?: string | null
    taskId?: string | null
    dispatchId?: string | null
  }) => string | null
}

export interface OrchestrationCommandMeta {
  subcommand: OrchestrationSubcommand
  rawTo: string | null
  rawFrom: string | null
  rawType: string | null
  messageId: string | null
  dispatchId: string | null
  taskId: string | null
  worktree: string | null
  agent: string | null
}

export interface OrchestrationReferences {
  messageIds: string[]
  dispatchIds: string[]
  taskIds: string[]
  workerSessionIds: string[]
  coordinatorSessionId: string | null
  isDispatch: boolean
}

const RESERVED_BOT_NAMES = new Set([
  'none',
  'null',
  'undefined',
  'unknown',
  'all',
  'coordinator',
  'system',
  '__none__'
])

const INTERACTION_KIND_MAP = new Map<string, BotInteractionKind>([
  ['handoff', 'handoff'],
  ['handover', 'handoff'],
  ['question', 'question'],
  ['ask', 'question'],
  ['escalation', 'question'],
  ['reply', 'reply'],
  ['answer', 'reply'],
  ['dispatch', 'dispatch'],
  ['delegate', 'dispatch'],
  ['worker_done', 'worker_done'],
  ['done', 'worker_done'],
  ['collab', 'collab']
])

const UNSAFE_CONTROL_OR_BIDI_RE =
  /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]/g
const SECRET_ASSIGNMENT_RE =
  /\b[a-z0-9_]*(?:token|api[_-]?key|apikey|secret|password|passwd|auth(?:orization)?|cookie|bearer)[a-z0-9_]*\s*[:=]\s*(?:"[^"]*"|'[^']*'|\S+)/gi
const SECRET_VALUE_RE =
  /(?:-----BEGIN [A-Z0-9 ]+-----|\bBearer\s+[A-Za-z0-9._~+/=-]+|\bBasic\s+\S+|\bAIza[0-9A-Za-z_-]{35}\b|\b(?:sk|pk|ghp|gho|ghu|ghs|ghr|xox[baprs]|glpat)[-_][A-Za-z0-9_-]{12,}|\bAKIA[0-9A-Z]{16}\b|\b[A-Fa-f0-9]{32,}\b|\b[A-Za-z0-9+/=_-]{40,}\b)/g
const FILESYSTEM_PATH_RE =
  /(?:(?:^|(?<=[\s=:"'(\[]))~\/[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))[A-Za-z]:\\[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))\/(?:Users|home|private|var|tmp|opt|etc|Volumes)\/[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))\/[A-Za-z0-9._-]+(?:\/[A-Za-z0-9._-]+)+)/g
const RELATIVE_PATH_RE =
  /(?:^|[\s"'(\[])(?:\.\.?\/[^\s"'`,;)]+|[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_./-]*|[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\.[A-Za-z0-9]{1,8})(?=$|[\s"'`,;)\]])/
const FENCED_CODE_RE = /```[\s\S]*?(?:```|$)/g
const INLINE_CODE_RE = /`[^`]*`/g
const MARKDOWN_LINK_RE = /\[([^\]]+)\]\([^)]+\)/g
const MARKDOWN_HEADING_RE = /^(?:#{1,6}\s+)+/
const MARKDOWN_EMPHASIS_RE = /(\*\*|__|~~|\*)/g
const CODE_SNIPPET_RE = /(?:\$\{|\$\(|=>|===|!==|&&|\|\||::|->|!=|<=|>=|(?:^|\s)--[a-z][a-z0-9-]*\b)/i
const CODE_SYMBOL_RE = /[{}();=<>\\]/g
const SAFE_REF_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{1,95}$/

const SHELL_OPERATORS = new Set([';', '&&', '||', '|', '&', '\n'])
const IGNORED_VALUE_FLAGS = new Set([
  '--body-file',
  '--note',
  '--note-file',
  '--question-file',
  '--spec-file',
  '--prompt',
  '--prompt-file',
  '--message',
  '--message-file',
  '--cwd',
  '--dir',
  '--item',
  '--token',
  '--secret',
  '--password',
  '--api-key'
])

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

export function normalizeInteractionKind(
  raw: string | null | undefined,
  fallback?: BotInteractionKind | null
): BotInteractionKind | null {
  if (!raw || !raw.trim()) return fallback ?? null
  const key = raw.trim().toLowerCase().replace(/-/g, '_')
  return INTERACTION_KIND_MAP.get(key) ?? null
}

export function sanitizeBotToken(raw: string | null | undefined): string | null {
  if (!raw) return null
  const stripped = raw.trim().replace(/^["'`[\]]+|["'`[\],;]+$/g, '').trim()
  if (!stripped) return null

  let candidate = stripped
  if (candidate.includes(':')) {
    const colonMatch = /^bot:([a-z0-9][a-z0-9_-]{0,47})$/i.exec(candidate)
    if (!colonMatch) return null
    candidate = colonMatch[1]
  } else if (!/^[a-z0-9][a-z0-9_-]{0,47}$/i.test(candidate)) {
    return null
  }

  const normalized = candidate
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-+|-+$/g, '')
  if (!normalized || RESERVED_BOT_NAMES.has(normalized)) return null
  return normalized
}

function stripMarkdownAndCode(input: string): string {
  return input
    .replace(FENCED_CODE_RE, ' ')
    .replace(INLINE_CODE_RE, ' ')
    .replace(MARKDOWN_LINK_RE, '$1')
    .replace(MARKDOWN_HEADING_RE, '')
    .replace(MARKDOWN_EMPHASIS_RE, '')
}

function hasCodeSnippet(text: string): boolean {
  if (CODE_SNIPPET_RE.test(text)) return true
  const withoutPlaceholders = text.replace(/\[(?:redacted|path)\]/g, '')
  const symbols = withoutPlaceholders.match(CODE_SYMBOL_RE)
  return (symbols?.length ?? 0) >= 3
}

function truncateUnicodeWithEllipsis(text: string, maxLen: number): string {
  const codePoints = Array.from(text)
  if (codePoints.length <= maxLen) return text
  if (maxLen <= 1) return '…'
  return `${codePoints.slice(0, maxLen - 1).join('').trimEnd()}…`
}

export function extractFirstSentence(raw: string | null | undefined): string | undefined {
  if (!raw) return undefined
  const bounded = raw.slice(0, MAX_RAW_SUMMARY_CHARS).replace(/\r\n?/g, '\n')
  const firstLine = bounded
    .split('\n')
    .map((line) => line.trim())
    .find((line) => line.length > 0)
  if (!firstLine) return undefined

  const match = /^(.+?[。！？!?；;]|.+?[.!?](?=\s|$))/.exec(firstLine)
  const sentence = (match?.[1] ?? firstLine).trim().replace(/[。；;]+$/, '').replace(/\.$/, '').trim()
  return sentence || undefined
}

export function sanitizeInteractionSummary(
  raw: string | null | undefined,
  maxLen: number = MAX_INTERACTION_SUMMARY_LEN
): string | undefined {
  if (!raw) return undefined
  const bounded = raw.slice(0, MAX_RAW_SUMMARY_CHARS)
  let cleaned = bounded
    .replace(/[\r\n\t]+/g, ' ')
    .replace(UNSAFE_CONTROL_OR_BIDI_RE, '')
  cleaned = stripMarkdownAndCode(cleaned)
    .replace(/\s+/g, ' ')
    .trim()
  if (!cleaned) return undefined

  if (CODE_SNIPPET_RE.test(cleaned)) return undefined
  cleaned = cleaned.replace(SECRET_ASSIGNMENT_RE, '[redacted]')
  cleaned = cleaned.replace(SECRET_VALUE_RE, '[redacted]')
  cleaned = cleaned.replace(FILESYSTEM_PATH_RE, '[path]')
  cleaned = cleaned.replace(/\s+/g, ' ').trim()
  if (!cleaned || hasCodeSnippet(cleaned)) return undefined

  const withoutPlaceholders = cleaned
    .replace(/\[(?:redacted|path)\]/g, '')
    .replace(/[\s:;,.!?()[\]{}"'`\-_/\\]+/g, '')
  if (!withoutPlaceholders) return undefined

  return truncateUnicodeWithEllipsis(cleaned, maxLen)
}

/**
 * Strict sanitizer for `POST /event` v2 `summary` lines (`done`/`asking`/`waiting`).
 * Rejects any text containing secrets, filesystem/relative paths, or code snippets outright
 * so user-facing bubbles never expose placeholders like `[path]` or leak private details.
 */
export function sanitizeEventSummary(
  raw: string | null | undefined,
  maxLen: number = MAX_EVENT_SUMMARY_LEN
): string | undefined {
  if (!raw) return undefined
  const bounded = raw.slice(0, MAX_RAW_SUMMARY_CHARS)
  FENCED_CODE_RE.lastIndex = 0
  INLINE_CODE_RE.lastIndex = 0
  if (FENCED_CODE_RE.test(bounded) || INLINE_CODE_RE.test(bounded)) {
    FENCED_CODE_RE.lastIndex = 0
    INLINE_CODE_RE.lastIndex = 0
    return undefined
  }
  let cleaned = bounded
    .replace(/[\r\n\t]+/g, ' ')
    .replace(UNSAFE_CONTROL_OR_BIDI_RE, '')
    .replace(MARKDOWN_LINK_RE, '$1')
    .replace(MARKDOWN_HEADING_RE, '')
    .replace(MARKDOWN_EMPHASIS_RE, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (!cleaned) return undefined

  SECRET_ASSIGNMENT_RE.lastIndex = 0
  SECRET_VALUE_RE.lastIndex = 0
  FILESYSTEM_PATH_RE.lastIndex = 0
  if (
    SECRET_ASSIGNMENT_RE.test(cleaned) ||
    SECRET_VALUE_RE.test(cleaned) ||
    FILESYSTEM_PATH_RE.test(cleaned) ||
    RELATIVE_PATH_RE.test(cleaned) ||
    hasCodeSnippet(cleaned)
  ) {
    return undefined
  }

  const meaningful = cleaned.replace(/[\s:;,.!?。！？；，、()[\]{}"'`\-_/\\]+/g, '')
  if (!meaningful) return undefined

  return truncateUnicodeWithEllipsis(cleaned, maxLen)
}

export function extractCommandFromToolInput(input: unknown): string | null {
  if (typeof input === 'string') {
    const trimmed = input.trim()
    return trimmed || null
  }
  if (!isPlainRecord(input)) return null

  const candidateKeys = ['CommandLine', 'commandLine', 'command', 'cmd', 'script']
  for (const key of candidateKeys) {
    const value = input[key]
    if (typeof value === 'string' && value.trim()) {
      return value.trim()
    }
    if (Array.isArray(value) && value.every((part) => typeof part === 'string')) {
      const joined = value.join(' ').trim()
      if (joined) return joined
    }
  }
  return null
}

function splitShellSegments(command: string): string[][] {
  const segments: string[][] = []
  let currentSegment: string[] = []
  let currentToken = ''
  let hasToken = false
  let quote: "'" | '"' | null = null

  const flushToken = () => {
    if (hasToken) {
      currentSegment.push(currentToken)
      currentToken = ''
      hasToken = false
    }
  }

  const flushSegment = () => {
    flushToken()
    if (currentSegment.length > 0) {
      segments.push(currentSegment)
      currentSegment = []
    }
  }

  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i]

    if (quote === "'") {
      if (ch === "'") {
        quote = null
      } else {
        currentToken += ch
        hasToken = true
      }
      continue
    }

    if (quote === '"') {
      if (ch === '\\' && i + 1 < command.length) {
        const next = command[i + 1]
        if (next === '"' || next === '\\' || next === '$' || next === '`') {
          currentToken += next
          hasToken = true
          i += 1
          continue
        }
      }
      if (ch === '"') {
        quote = null
      } else {
        currentToken += ch
        hasToken = true
      }
      continue
    }

    if (ch === '\\' && i + 1 < command.length) {
      const next = command[i + 1]
      if (next === '\n') {
        i += 1
        continue
      }
      currentToken += next
      hasToken = true
      i += 1
      continue
    }

    if (ch === "'" || ch === '"') {
      quote = ch
      hasToken = true
      continue
    }

    if (ch === '\n' || ch === ';') {
      flushSegment()
      continue
    }

    if (ch === '&' || ch === '|') {
      const doubled = command[i + 1] === ch
      flushSegment()
      if (doubled) i += 1
      continue
    }

    if (ch === ' ' || ch === '\t' || ch === '\r') {
      flushToken()
      continue
    }

    currentToken += ch
    hasToken = true
  }

  flushSegment()
  return segments.filter((seg) => seg.length > 0 && !SHELL_OPERATORS.has(seg[0]))
}

// Orca's own prompts and harness wrappers invoke the CLI through an environment
// override with an inline default (`"${ORCA_CLI_COMMAND:-orca}"`). Resolve those
// expansions conservatively so the real send side is recognized.
const BRACED_EXPANSION_RE = /^\$\{([A-Za-z_][A-Za-z0-9_]*)(?::[-=])?([^{}]*)\}$/
const SIMPLE_EXPANSION_RE = /^\$([A-Za-z_][A-Za-z0-9_]*)$/
const ASSIGNMENT_TOKEN_RE = /^[A-Za-z_][A-Za-z0-9_]*=/
const COMMAND_WRAPPER_WORDS = new Set(['command', 'sudo', 'env', 'nohup', 'time'])

function isOrcaCommandEnvName(name: string): boolean {
  return /(^|_)ORCA(_|$)/i.test(name)
}

/** Returns the literal command name a shell token resolves to, or '' when unknown. */
function resolveCommandToken(token: string): string {
  const trimmed = token.trim()
  if (!trimmed) return ''
  const braced = BRACED_EXPANSION_RE.exec(trimmed)
  if (braced) {
    const inline = braced[2]?.trim() ?? ''
    if (inline) return inline
    return isOrcaCommandEnvName(braced[1]) ? 'orca' : ''
  }
  const simple = SIMPLE_EXPANSION_RE.exec(trimmed)
  if (simple) return isOrcaCommandEnvName(simple[1]) ? 'orca' : ''
  return trimmed
}

function isOrcaBinary(token: string): boolean {
  const resolved = resolveCommandToken(token)
  if (!resolved) return false
  const base = resolved.split(/[\\/]/).pop() ?? resolved
  return base.toLowerCase() === 'orca'
}

/**
 * Index of the token that actually executes the segment. Leading `NAME=value`
 * assignments and a couple of wrapper words (`sudo`, `env`, ...) are skipped, so
 * `echo "${ORCA_CLI_COMMAND:-orca}" orchestration send ...` never matches.
 */
function findCommandTokenIndex(tokens: readonly string[]): number {
  let index = 0
  const skipAssignments = () => {
    while (index < tokens.length && ASSIGNMENT_TOKEN_RE.test(tokens[index])) index += 1
  }
  skipAssignments()
  let wrappers = 0
  while (
    index < tokens.length &&
    wrappers < 2 &&
    !isOrcaBinary(tokens[index]) &&
    COMMAND_WRAPPER_WORDS.has(tokens[index].toLowerCase())
  ) {
    index += 1
    wrappers += 1
    skipAssignments()
  }
  return index
}

function isOrchestrationSubcommand(token: string): token is OrchestrationSubcommand {
  return token === 'send' || token === 'reply' || token === 'worker-start' || token === 'ask'
}

function sanitizeRefId(raw: string | null | undefined): string | null {
  if (!raw) return null
  const trimmed = raw.trim()
  if (!SAFE_REF_ID_RE.test(trimmed)) return null
  return trimmed
}

function parseOrchestrationSegment(tokens: readonly string[]): {
  meta: OrchestrationCommandMeta
  rawSubject: string | null
  rawQuestion: string | null
  rawBody: string | null
  rawSpec: string | null
} | null {
  const cmdIdx = findCommandTokenIndex(tokens)
  if (
    cmdIdx < 0 ||
    cmdIdx + 2 >= tokens.length ||
    !isOrcaBinary(tokens[cmdIdx]) ||
    tokens[cmdIdx + 1] !== 'orchestration'
  ) {
    return null
  }

  const subcommand = tokens[cmdIdx + 2]
  if (!isOrchestrationSubcommand(subcommand)) return null

  let rawTo: string | null = null
  let rawFrom: string | null = null
  let rawType: string | null = null
  let rawMessageId: string | null = null
  let rawDispatchId: string | null = null
  let rawTaskId: string | null = null
  let rawWorktree: string | null = null
  let rawAgent: string | null = null
  let rawSubject: string | null = null
  let rawQuestion: string | null = null
  let rawBody: string | null = null
  let rawSpec: string | null = null

  for (let i = cmdIdx + 3; i < tokens.length; i += 1) {
    const tok = tokens[i]
    if (tok === '--') break

    // Strictly skip secret flags and all `--*-file` flags (never read file paths/contents).
    if (
      (IGNORED_VALUE_FLAGS.has(tok) || (tok.startsWith('--') && tok.endsWith('-file'))) &&
      i + 1 < tokens.length
    ) {
      i += 1
      continue
    }
    if (tok.startsWith('--') && /^--[a-z0-9-]+-file=/.test(tok)) {
      continue
    }

    const readValue = (flag: string): string | null => {
      if (tok === flag && i + 1 < tokens.length) {
        i += 1
        return tokens[i]
      }
      if (tok.startsWith(`${flag}=`)) {
        return tok.slice(flag.length + 1)
      }
      return null
    }

    // Strictly allowlist non-secret flags only; never inspect --token, --secret, or --*-file.
    const toVal = readValue('--to')
    if (toVal !== null) {
      rawTo = toVal
      continue
    }
    const fromVal = readValue('--from')
    if (fromVal !== null) {
      rawFrom = fromVal
      continue
    }
    const typeVal = readValue('--type')
    if (typeVal !== null) {
      rawType = typeVal
      continue
    }
    const idVal = readValue('--id')
    if (idVal !== null) {
      rawMessageId = idVal
      continue
    }
    const dispatchVal = readValue('--dispatch-id')
    if (dispatchVal !== null) {
      rawDispatchId = dispatchVal
      continue
    }
    const taskVal = readValue('--task-id')
    if (taskVal !== null) {
      rawTaskId = taskVal
      continue
    }
    const worktreeVal = readValue('--worktree')
    if (worktreeVal !== null) {
      rawWorktree = worktreeVal
      continue
    }
    const agentVal = readValue('--agent')
    if (agentVal !== null) {
      rawAgent = agentVal
      continue
    }
    const subjectVal = readValue('--subject')
    if (subjectVal !== null) {
      rawSubject = subjectVal
      continue
    }
    const questionVal = readValue('--question')
    if (questionVal !== null) {
      rawQuestion = questionVal
      continue
    }
    const bodyVal = readValue('--body')
    if (bodyVal !== null) {
      rawBody = bodyVal
      continue
    }
    const specVal = readValue('--spec')
    if (specVal !== null) {
      rawSpec = specVal
      continue
    }
  }

  return {
    meta: {
      subcommand,
      rawTo,
      rawFrom,
      rawType,
      messageId: sanitizeRefId(rawMessageId),
      dispatchId: sanitizeRefId(rawDispatchId),
      taskId: sanitizeRefId(rawTaskId),
      worktree: rawWorktree?.trim() || null,
      agent: rawAgent?.trim() || null
    },
    rawSubject,
    rawQuestion,
    rawBody,
    rawSpec
  }
}

export function parseOrchestrationCommandMeta(
  command: string | null | undefined
): OrchestrationCommandMeta | null {
  const trimmed = command?.trim()
  if (!trimmed || !trimmed.includes('orchestration')) return null
  for (const tokens of splitShellSegments(trimmed)) {
    const parsed = parseOrchestrationSegment(tokens)
    if (parsed) return parsed.meta
  }
  return null
}

function selectInteractionSummary(parts: {
  rawSubject: string | null
  rawQuestion: string | null
  rawBody: string | null
  rawSpec: string | null
}): string | undefined {
  return (
    sanitizeInteractionSummary(parts.rawSubject, MAX_INTERACTION_SUMMARY_LEN) ??
    sanitizeInteractionSummary(extractFirstSentence(parts.rawQuestion), MAX_INTERACTION_SUMMARY_LEN) ??
    sanitizeInteractionSummary(extractFirstSentence(parts.rawBody), MAX_INTERACTION_SUMMARY_LEN) ??
    sanitizeInteractionSummary(extractFirstSentence(parts.rawSpec), MAX_INTERACTION_SUMMARY_LEN)
  )
}

export function detectInteractionFromCommand(
  params: {
    command: string | null | undefined
    senderBot: string | null | undefined
  } & InteractionResolvers
): DetectedInteraction | null {
  const command = params.command?.trim()
  if (!command) return null
  if (!command.includes('orchestration')) return null

  const segments = splitShellSegments(command)
  for (const tokens of segments) {
    const parsed = parseOrchestrationSegment(tokens)
    if (!parsed) continue
    const { meta } = parsed

    let toBot: string | null = null
    if (meta.rawTo) {
      toBot =
        (meta.rawTo.toLowerCase().startsWith('bot:') ? sanitizeBotToken(meta.rawTo) : null) ??
        params.resolveRecipient?.(meta.rawTo) ??
        null
    } else if (meta.subcommand === 'reply') {
      toBot =
        (meta.messageId ? params.resolveMessageSender?.(meta.messageId) ?? null : null) ??
        params.resolveCoordinator?.({
          dispatchId: meta.dispatchId,
          taskId: meta.taskId,
          fromSession: meta.rawFrom
        }) ??
        null
    } else if (meta.subcommand === 'ask') {
      toBot =
        params.resolveCoordinator?.({
          dispatchId: meta.dispatchId,
          taskId: meta.taskId,
          fromSession: meta.rawFrom
        }) ?? null
    } else if (meta.subcommand === 'send') {
      toBot =
        params.resolveCoordinator?.({
          dispatchId: meta.dispatchId,
          taskId: meta.taskId,
          fromSession: meta.rawFrom
        }) ?? null
    } else if (meta.subcommand === 'worker-start') {
      toBot =
        params.resolveWorkerTarget?.({
          worktree: meta.worktree,
          agent: meta.agent,
          taskId: meta.taskId,
          dispatchId: meta.dispatchId
        }) ?? null
    }

    if (!toBot) continue

    const rawFromSession = meta.rawFrom ? parseSessionHandle(meta.rawFrom) : null
    const fromBot =
      (meta.rawFrom && meta.rawFrom.toLowerCase().startsWith('bot:') ? sanitizeBotToken(meta.rawFrom) : null) ??
      (rawFromSession ? sanitizeBotToken(params.resolveSessionBot?.(rawFromSession)) : null) ??
      sanitizeBotToken(params.senderBot)
    if (!fromBot || fromBot === toBot) continue

    const defaultKind: BotInteractionKind =
      meta.subcommand === 'reply'
        ? 'reply'
        : meta.subcommand === 'worker-start'
          ? 'dispatch'
          : meta.subcommand === 'ask'
            ? 'question'
            : 'handoff'
    const kind = normalizeInteractionKind(meta.rawType, defaultKind)
    if (!kind) continue

    const summary = selectInteractionSummary(parsed)
    return summary ? { fromBot, toBot, kind, summary } : { fromBot, toBot, kind }
  }

  return null
}

export function detectInteractionFromTool(
  params: {
    tool: string | null | undefined
    input: unknown
    senderBot: string | null | undefined
  } & InteractionResolvers
): DetectedInteraction | null {
  const classified = classifyToolActivity(params.tool, params.input)
  if (!classified || classified.activity !== 'running_cmd') return null
  const command = extractCommandFromToolInput(params.input)
  if (!command) return null
  return detectInteractionFromCommand({
    command,
    senderBot: params.senderBot,
    resolveRecipient: params.resolveRecipient,
    resolveSessionBot: params.resolveSessionBot,
    resolveMessageSender: params.resolveMessageSender,
    resolveCoordinator: params.resolveCoordinator,
    resolveWorkerTarget: params.resolveWorkerTarget
  })
}

function pushUniqueRef(target: string[], raw: string | null | undefined): void {
  const cleaned = sanitizeRefId(raw)
  if (!cleaned || target.includes(cleaned) || target.length >= 8) return
  target.push(cleaned)
}

/**
 * Extracts orchestration routing IDs (`message_id`, `dispatch_id`, `task_id`, `session_id`)
 * from an orchestration prompt so the worker can populate in-memory reply/coordinator maps.
 * These IDs never leave the plugin process.
 */
export function extractOrchestrationReferencesFromPrompt(
  prompt: string | null | undefined
): OrchestrationReferences {
  const refs: OrchestrationReferences = {
    messageIds: [],
    dispatchIds: [],
    taskIds: [],
    workerSessionIds: [],
    coordinatorSessionId: null,
    isDispatch: false
  }
  if (!prompt) return refs

  const head = prompt.slice(0, 2048)
  const tail = prompt.length > 4096 ? prompt.slice(-4096) : prompt

  const coordMatch = /coordinator(?:'s)?\s+orca\s+session\s+id\s*is\s*:\s*([^\s"'`,;]+)/i.exec(head)
  if (coordMatch) {
    refs.coordinatorSessionId = parseSessionHandle(coordMatch[1]) ?? sanitizeRefId(coordMatch[1])
  }
  const taskLineMatch = /(?:^|\n)\s*(?:your\s+)?task\s+id(?:\s+is)?\s*:\s*([A-Za-z0-9._-]+)/i.exec(head)
  if (taskLineMatch) {
    pushUniqueRef(refs.taskIds, taskLineMatch[1])
  }
  const selfSessionMatch = /(?:^|\n)\s*your\s+orca\s+session\s+id(?:\s+is)?\s*:\s*([^\s"'`,;]+)/i.exec(head)
  if (selfSessionMatch) {
    const sess = parseSessionHandle(selfSessionMatch[1]) ?? sanitizeRefId(selfSessionMatch[1])
    if (sess) pushUniqueRef(refs.workerSessionIds, sess)
  }

  // Scan footer flags such as `[Reply: orca orchestration reply --id msg_x --dispatch-id ctx_y]`.
  for (const match of tail.matchAll(/\[Reply:[^\]]*--id(?:=|\s+)([A-Za-z0-9._-]+)/gi)) {
    pushUniqueRef(refs.messageIds, match[1])
  }
  for (const match of tail.matchAll(/--id(?:=|\s+)(msg_[A-Za-z0-9_-]+)/g)) {
    pushUniqueRef(refs.messageIds, match[1])
  }
  for (const match of tail.matchAll(/--dispatch-id(?:=|\s+)([A-Za-z0-9._-]+)/g)) {
    pushUniqueRef(refs.dispatchIds, match[1])
  }
  for (const match of tail.matchAll(/--task-id(?:=|\s+)([A-Za-z0-9._-]+)/g)) {
    pushUniqueRef(refs.taskIds, match[1])
  }

  const marker = '[Payload:'
  const idx = prompt.lastIndexOf(marker)
  if (idx >= 0) {
    const braceStart = prompt.indexOf('{', idx)
    if (braceStart >= 0 && braceStart - idx <= MAX_PROMPT_PAYLOAD_MARKER_GAP) {
      const json = readBoundedJson(prompt, braceStart)
      if (json) {
        let cursor = braceStart + json.length
        while (cursor < prompt.length && /\s/.test(prompt[cursor] as string)) cursor += 1
        if (prompt[cursor] === ']') cursor += 1
        if (isFooterOnlyTail(prompt.slice(cursor))) {
          try {
            const parsed = JSON.parse(json) as unknown
            if (isPlainRecord(parsed)) {
              const record = isPlainRecord(parsed.botRequest)
                ? parsed.botRequest
                : isPlainRecord(parsed.botAnswer)
                  ? parsed.botAnswer
                  : null
              for (const container of [parsed, record]) {
                if (!container) continue
                if (typeof container.messageId === 'string') pushUniqueRef(refs.messageIds, container.messageId)
                if (typeof container.message_id === 'string') pushUniqueRef(refs.messageIds, container.message_id)
                if (typeof container.dispatchId === 'string') pushUniqueRef(refs.dispatchIds, container.dispatchId)
                if (typeof container.dispatch_id === 'string') pushUniqueRef(refs.dispatchIds, container.dispatch_id)
                if (typeof container.taskId === 'string') pushUniqueRef(refs.taskIds, container.taskId)
                if (typeof container.task_id === 'string') pushUniqueRef(refs.taskIds, container.task_id)
                if (typeof container.workerSessionId === 'string') {
                  pushUniqueRef(refs.workerSessionIds, container.workerSessionId)
                }
                const kindVal =
                  typeof container.type === 'string'
                    ? container.type
                    : typeof container.kind === 'string'
                      ? container.kind
                      : null
                if (normalizeInteractionKind(kindVal) === 'dispatch') {
                  refs.isDispatch = true
                }
              }
            }
          } catch {
            // Ignore malformed payload JSON.
          }
        }
      }
    }
  }

  return refs
}

/**
 * Extracts orchestration IDs returned by CLI commands in `agent.tool.after` output
 * (supports JSON objects and `key=value` lines such as `messageId=msg_xxx`).
 */
export function extractOrchestrationReferencesFromOutput(
  output: unknown
): OrchestrationReferences {
  const refs: OrchestrationReferences = {
    messageIds: [],
    dispatchIds: [],
    taskIds: [],
    workerSessionIds: [],
    coordinatorSessionId: null,
    isDispatch: false
  }
  if (output === null || output === undefined) return refs

  const visitRecord = (rec: Record<string, unknown>, depth = 0) => {
    if (depth > 3) return
    for (const key of ['messageId', 'message_id']) {
      if (typeof rec[key] === 'string') pushUniqueRef(refs.messageIds, rec[key] as string)
    }
    for (const key of ['dispatchId', 'dispatch_id']) {
      if (typeof rec[key] === 'string') pushUniqueRef(refs.dispatchIds, rec[key] as string)
    }
    for (const key of ['taskId', 'task_id']) {
      if (typeof rec[key] === 'string') pushUniqueRef(refs.taskIds, rec[key] as string)
    }
    for (const key of ['workerSessionId', 'worker_session_id', 'sessionId', 'session_id', 'agentSessionId', 'agent_session_id']) {
      if (typeof rec[key] === 'string') {
        const rawVal = rec[key] as string
        pushUniqueRef(refs.workerSessionIds, parseSessionHandle(rawVal) ?? rawVal)
      }
    }
    for (const value of Object.values(rec)) {
      if (isPlainRecord(value)) {
        visitRecord(value, depth + 1)
      }
    }
  }

  let text: string | null = null
  if (typeof output === 'string') {
    text = output.slice(0, MAX_OUTPUT_SCAN_CHARS)
  } else if (isPlainRecord(output)) {
    visitRecord(output)
    for (const key of ['stdout', 'output', 'text', 'content', 'result']) {
      const value = output[key]
      if (typeof value === 'string') {
        text = value.slice(0, MAX_OUTPUT_SCAN_CHARS)
        break
      }
    }
  }

  if (!text) return refs

  const trimmed = text.trim()
  if (trimmed.startsWith('{') && trimmed.length <= MAX_OUTPUT_SCAN_CHARS) {
    try {
      const parsed = JSON.parse(trimmed) as unknown
      if (isPlainRecord(parsed)) {
        visitRecord(parsed)
      }
    } catch {
      // Fall through to key=value scanning.
    }
  }

  for (const match of text.matchAll(/\b(?:messageId|message_id)\s*[:=]\s*"?([A-Za-z0-9._-]+)"?/g)) {
    pushUniqueRef(refs.messageIds, match[1])
  }
  for (const match of text.matchAll(/\b(?:dispatchId|dispatch_id)\s*[:=]\s*"?([A-Za-z0-9._-]+)"?/g)) {
    pushUniqueRef(refs.dispatchIds, match[1])
  }
  for (const match of text.matchAll(/\b(?:taskId|task_id)\s*[:=]\s*"?([A-Za-z0-9._-]+)"?/g)) {
    pushUniqueRef(refs.taskIds, match[1])
  }
  for (const match of text.matchAll(
    /\b(?:workerSessionId|worker_session_id|agentSessionId|agent_session_id|sessionId|session_id)\s*[:=]\s*"?((?:orca_session_id:)?[A-Za-z0-9._-]+)"?/gi
  )) {
    const rawVal = match[1]
    pushUniqueRef(refs.workerSessionIds, parseSessionHandle(rawVal) ?? rawVal)
  }

  return refs
}

function parseFromHeaderValue(rawValue: string): string | null {
  const trimmed = rawValue.trim()
  if (!trimmed) return null
  const withoutParen = trimmed.replace(/\s*\([^)]*\)\s*$/, '').trim()
  const firstToken = withoutParen.split(/\s+/)[0] ?? ''
  return sanitizeBotToken(firstToken)
}

/**
 * Orca renders the mail header as
 * `──── FROM_HANDLE (from_handle) [urgency] (type) ────`, where `from_handle` may be
 * an opaque `orca_session_id:<uuid>` instead of a bot name. Surface that reference
 * separately so the caller can resolve it, instead of guessing.
 */
const SESSION_HANDLE_RE = /^(?:ORCA[_-])?(?:SESSION[_-]?ID|AGENT[_-]?SESSION[_-]?ID)\s*[:=]\s*([A-Za-z0-9_-]{8,64})$/i

function parseSessionHandle(rawValue: string): string | null {
  const firstToken = rawValue.trim().split(/\s+/)[0] ?? ''
  const match = SESSION_HANDLE_RE.exec(firstToken)
  if (!match) return null
  const candidate = match[1].trim()
  return /^[A-Za-z0-9_-]{8,64}$/.test(candidate) ? candidate : null
}

/**
 * Strips the `──── ... ────` decoration Orca wraps mail header lines in. Only long
 * runs of box-drawing / rule characters are removed, so real `From:`/`Subject:`
 * content keeps its own leading dashes.
 */
const HEADER_DECORATION_PREFIX_RE = /^(?:[\u2500\u2501\u254b\u254c]\s*|(?:=|\*|-|~){3,}\s*)+/
const HEADER_DECORATION_SUFFIX_RE = /(?:\s(?:=|\*|-|~){3,}|\s[\u2500\u2501\u254b\u254c]+)+$/

function stripHeaderDecoration(line: string): string {
  return line.replace(HEADER_DECORATION_PREFIX_RE, '').replace(HEADER_DECORATION_SUFFIX_RE, '').trim()
}

function extractHeaderMetadata(prompt: string): {
  rawFrom: string | null
  rawSessionRef: string | null
  rawKind: string | null
  rawSubject: string | null
} {
  const slice = prompt.slice(0, MAX_PROMPT_HEADER_CHARS)
  const trimmedSlice = slice.trimStart()
  let rawFrom: string | null = null
  let rawSessionRef: string | null = null
  let rawKind: string | null = null
  let rawSubject: string | null = null

  if (trimmedSlice.startsWith('{') && prompt.length <= MAX_PROMPT_JSON_PARSE_CHARS) {
    try {
      const parsed = JSON.parse(prompt) as unknown
      if (isPlainRecord(parsed)) {
        const botRequest = parsed.botRequest
        if (isPlainRecord(botRequest)) {
          if (typeof botRequest.from === 'string') rawFrom = botRequest.from
          if (typeof botRequest.type === 'string') rawKind = botRequest.type
          else if (typeof botRequest.kind === 'string') rawKind = botRequest.kind
          if (typeof botRequest.subject === 'string') rawSubject = botRequest.subject
        }
        if (!rawFrom && typeof parsed.from === 'string') rawFrom = parsed.from
        if (!rawKind && typeof parsed.type === 'string') rawKind = parsed.type
        if (!rawSubject && typeof parsed.subject === 'string') rawSubject = parsed.subject
        if (rawFrom) {
          return { rawFrom, rawSessionRef: null, rawKind, rawSubject }
        }
      }
    } catch {
      // Fall through to line/pattern inspection for partial or mixed headers.
    }
  }

  const lines = slice.split(/\r?\n/).slice(0, MAX_PROMPT_HEADER_LINES)
  for (const line of lines) {
    const trimmedLine = stripHeaderDecoration(line.trim().replace(/^\[|\]$/g, ''))
    if (!trimmedLine) continue

    if (!rawFrom && !rawSessionRef) {
      const fromLineMatch = /^from\s*:\s*(.+)$/i.exec(trimmedLine)
      if (fromLineMatch) {
        const value = fromLineMatch[1]
        const sessionRef = parseSessionHandle(value)
        if (sessionRef) rawSessionRef = sessionRef
        else rawFrom = value
        // Orca closes the header with a trailing `(<type>)` marker.
        if (!rawKind) {
          const kindMatch = /\(([a-z][a-z0-9_-]{1,23})\)\s*$/i.exec(value)
          if (kindMatch && normalizeInteractionKind(kindMatch[1]) !== null) {
            rawKind = kindMatch[1]
          }
        }
      }
    }
    if (!rawFrom && !rawSessionRef) {
      const dotMatch = /(?:^|[\s,{])"?botRequest\.from"?\s*[:=]\s*"?([^\s",}]+)"?/i.exec(trimmedLine)
      if (dotMatch) {
        rawFrom = dotMatch[1]
      }
    }
    if (!rawKind) {
      const kindMatch = /^(?:type|kind)\s*:\s*([a-z0-9_-]+)/i.exec(trimmedLine)
      if (kindMatch) {
        rawKind = kindMatch[1]
      }
    }
    if (!rawSubject) {
      const subjMatch = /^subject\s*:\s*(.+)$/i.exec(trimmedLine)
      if (subjMatch) {
        rawSubject = subjMatch[1]
      }
    }
  }

  if (!rawFrom && !rawSessionRef) {
    const jsonBlockMatch = /"botRequest"\s*:\s*\{[^{}]{0,400}?"from"\s*:\s*"([^"]+)"/i.exec(slice)
    if (jsonBlockMatch) {
      rawFrom = jsonBlockMatch[1]
    }
  }

  return { rawFrom, rawSessionRef, rawKind, rawSubject }
}

/**
 * Orca writes mail footer notes after the payload block. Anything else after the last
 * `[Payload: ...]` means that block is body text quoting an example, not the real footer.
 */
const FOOTER_LINE_RES: readonly RegExp[] = [
  /^\[Reply: /,
  /^\[To give this worker more work: /,
  /^\[To start more work on [^:]{0,200}: /,
  /^\[To start a new worker: /,
  /^\[To answer its sender: /,
  /^\[Its follow-up [^;]{0,200} is running; to message it: /,
  /^\[This worker was started for item /,
  /^\[Inspection only: reply and acknowledgment are unavailable\.]$/,
  /^\[Use only the supported legacy action shown below\.]$/,
  /^\[This bounded recovery replay may already have been seen\. Use only the action shown below\.]$/,
  /^\[For your information: there is nothing to answer\]$/,
  /^\[Supported action: /,
  /^Done means: /,
  /^If this result changes the item, update it with /,
  /^Its work started in /
]
const DECORATION_ONLY_LINE_RE = /^[\u2500\u2501\u254b\u254c\s]+$/

/** True when every line of `tail` is blank, a decoration rule, or a known Orca footer note. */
function isFooterOnlyTail(tail: string): boolean {
  if (tail.length > MAX_PROMPT_FOOTER_BLOCK_CHARS) return false
  const lines = tail.split('\n')
  if (lines.length > MAX_PROMPT_FOOTER_LINES) return false
  for (const raw of lines) {
    const line = raw.trim()
    if (!line || DECORATION_ONLY_LINE_RE.test(line)) continue
    if (FOOTER_LINE_RES.some((re) => re.test(line))) continue
    return false
  }
  return true
}

/**
 * Orca appends `[Payload: {...}]` after the body, so it can sit far beyond the header
 * window. Only the last block in the mail footer may name the sender: if anything follows it
 * besides footer notes, the marker is body text and we return null rather than backtracking
 * into the body (where a quoted `[Payload: {"botRequest": ...}]` example would win).
 */
function extractPayloadSender(
  prompt: string
): { rawFrom: string; rawKind: string | null; rawSubject: string | null } | null {
  const marker = '[Payload:'
  const index = prompt.lastIndexOf(marker)
  if (index < 0) return null
  const braceStart = prompt.indexOf('{', index)
  if (braceStart < 0 || braceStart - index > MAX_PROMPT_PAYLOAD_MARKER_GAP) return null
  const json = readBoundedJson(prompt, braceStart)
  if (!json) return null

  // Require a footer-only tail so a body-quoted payload block is never read as the sender.
  let cursor = braceStart + json.length
  while (cursor < prompt.length && /\s/.test(prompt[cursor] as string)) cursor += 1
  if (prompt[cursor] === ']') cursor += 1
  if (!isFooterOnlyTail(prompt.slice(cursor))) return null

  let parsed: unknown
  try {
    parsed = JSON.parse(json)
  } catch {
    return null
  }
  if (!isPlainRecord(parsed)) return null

  for (const key of ['botRequest', 'botAnswer']) {
    const record = parsed[key]
    if (!isPlainRecord(record)) continue
    const rawFrom =
      typeof record.from === 'string' && record.from.trim()
        ? record.from
        : typeof record.fromBotName === 'string' && record.fromBotName.trim()
          ? record.fromBotName
          : null
    if (!rawFrom) continue
    const rawKind =
      typeof record.type === 'string' ? record.type : typeof record.kind === 'string' ? record.kind : null
    const rawSubject = typeof record.subject === 'string' ? record.subject : null
    return { rawFrom, rawKind, rawSubject }
  }
  return null
}

/** Returns the balanced `{...}` substring starting at `start`, bounded in length. */
function readBoundedJson(prompt: string, start: number): string | null {
  const limit = Math.min(prompt.length, start + MAX_PROMPT_PAYLOAD_BLOCK_CHARS)
  let depth = 0
  let inString = false
  let escaped = false
  for (let i = start; i < limit; i += 1) {
    const ch = prompt[i]
    if (inString) {
      if (escaped) escaped = false
      else if (ch === '\\') escaped = true
      else if (ch === '"') inString = false
      continue
    }
    if (ch === '"') inString = true
    else if (ch === '{') depth += 1
    else if (ch === '}') {
      depth -= 1
      if (depth === 0) return prompt.slice(start, i + 1)
    }
  }
  return null
}

export function detectInteractionFromPrompt(params: {
  prompt: string | null | undefined
  inputKind: string | null | undefined
  recipientBot: string | null | undefined
  resolveSessionBot?: ((sessionId: string) => string | null) | null
}): DetectedInteraction | null {
  if (params.inputKind !== 'orchestration') return null
  const prompt = params.prompt
  if (!prompt || !prompt.trim()) return null

  const toBot = sanitizeBotToken(params.recipientBot)
  if (!toBot) return null

  const { rawFrom, rawSessionRef, rawKind, rawSubject } = extractHeaderMetadata(prompt)

  let resolvedFrom = rawFrom ? parseFromHeaderValue(rawFrom) : null
  let kindSource = rawKind
  let subjectSource = rawSubject

  if (!resolvedFrom) {
    // No trustworthy mail header sender: only accept Orca's own `[Payload: ...]` block.
    const payloadSender = extractPayloadSender(prompt)
    if (payloadSender) {
      resolvedFrom = parseFromHeaderValue(payloadSender.rawFrom)
      kindSource = kindSource ?? payloadSender.rawKind
      subjectSource = subjectSource ?? payloadSender.rawSubject
    }
  }

  if (!resolvedFrom && rawSessionRef) {
    const sessionBot = params.resolveSessionBot?.(rawSessionRef)
    resolvedFrom = sanitizeBotToken(sessionBot)
  }

  if (!resolvedFrom) return null

  const fromBot = resolvedFrom
  if (fromBot === toBot) return null

  const kind = normalizeInteractionKind(kindSource, 'handoff') ?? 'handoff'
  const summary = sanitizeInteractionSummary(subjectSource, MAX_INTERACTION_SUMMARY_LEN)
  return summary ? { fromBot, toBot, kind, summary } : { fromBot, toBot, kind }
}

export class InteractionDeduper {
  private readonly lastSentAt = new Map<string, number>()
  private readonly cooldownMs: number

  constructor(cooldownMs: number = DEFAULT_INTERACTION_DEDUPE_MS) {
    this.cooldownMs = cooldownMs
  }

  shouldAllow(
    interaction: Pick<DetectedInteraction, 'fromBot' | 'toBot' | 'kind'>,
    nowMs: number
  ): boolean {
    const key = `${interaction.fromBot}|${interaction.toBot}|${interaction.kind}`
    const prev = this.lastSentAt.get(key)
    if (prev !== undefined && nowMs - prev < this.cooldownMs) {
      return false
    }
    this.lastSentAt.set(key, nowMs)
    if (this.lastSentAt.size > MAX_DEDUPE_ENTRIES) {
      for (const [entryKey, ts] of this.lastSentAt.entries()) {
        if (nowMs - ts >= this.cooldownMs) {
          this.lastSentAt.delete(entryKey)
        }
      }
    }
    return true
  }

  reset(): void {
    this.lastSentAt.clear()
  }
}
