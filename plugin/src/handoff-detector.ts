import { classifyToolActivity } from './activity-classifier'
import type { BotInteractionKind } from './protocol'

export type { BotInteractionKind }

export const MAX_INTERACTION_SUMMARY_LEN = 60
export const DEFAULT_INTERACTION_DEDUPE_MS = 3000
const MAX_PROMPT_HEADER_CHARS = 1024
const MAX_PROMPT_JSON_PARSE_CHARS = 16384
const MAX_PROMPT_HEADER_LINES = 12
const MAX_DEDUPE_ENTRIES = 256

export interface DetectedInteraction {
  fromBot: string
  toBot: string
  kind: BotInteractionKind
  summary?: string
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

const SHELL_OPERATORS = new Set([';', '&&', '||', '|', '&', '\n'])
const IGNORED_VALUE_FLAGS = new Set([
  '--body',
  '--body-file',
  '--note',
  '--note-file',
  '--question',
  '--question-file',
  '--spec',
  '--spec-file',
  '--prompt',
  '--prompt-file',
  '--message',
  '--message-file',
  '--cwd',
  '--dir',
  '--task-id',
  '--dispatch-id',
  '--item',
  '--id',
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

export function sanitizeInteractionSummary(
  raw: string | null | undefined,
  maxLen: number = MAX_INTERACTION_SUMMARY_LEN
): string | undefined {
  if (!raw) return undefined
  let cleaned = raw
    .replace(/[\r\n\t]+/g, ' ')
    .replace(UNSAFE_CONTROL_OR_BIDI_RE, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (!cleaned) return undefined

  cleaned = cleaned.replace(SECRET_ASSIGNMENT_RE, '[redacted]')
  cleaned = cleaned.replace(SECRET_VALUE_RE, '[redacted]')
  cleaned = cleaned.replace(FILESYSTEM_PATH_RE, '[path]')
  cleaned = cleaned.replace(/\s+/g, ' ').trim()
  if (!cleaned) return undefined

  const withoutPlaceholders = cleaned
    .replace(/\[(?:redacted|path)\]/g, '')
    .replace(/[\s:;,.!?()[\]{}"'`\-_/\\]+/g, '')
  if (!withoutPlaceholders) return undefined

  const codePoints = Array.from(cleaned)
  if (codePoints.length <= maxLen) return cleaned
  return codePoints.slice(0, maxLen).join('').trimEnd()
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

function isOrcaBinary(token: string): boolean {
  const base = token.split(/[\\/]/).pop() ?? token
  return base === 'orca'
}

export function detectInteractionFromCommand(params: {
  command: string | null | undefined
  senderBot: string | null | undefined
  resolveRecipient?: (rawTarget: string) => string | null
}): DetectedInteraction | null {
  const command = params.command?.trim()
  if (!command) return null
  if (!command.includes('orchestration')) return null

  const segments = splitShellSegments(command)
  for (const tokens of segments) {
    let cmdIdx = -1
    for (let i = 0; i < tokens.length - 2; i += 1) {
      if (
        isOrcaBinary(tokens[i]) &&
        tokens[i + 1] === 'orchestration' &&
        (tokens[i + 2] === 'send' || tokens[i + 2] === 'reply' || tokens[i + 2] === 'worker-start')
      ) {
        cmdIdx = i
        break
      }
    }
    if (cmdIdx < 0) continue

    const subcommand = tokens[cmdIdx + 2]
    let rawTo: string | null = null
    let rawFrom: string | null = null
    let rawType: string | null = null
    let rawSubject: string | null = null

    for (let i = cmdIdx + 3; i < tokens.length; i += 1) {
      const tok = tokens[i]
      if (tok === '--') break
      if (IGNORED_VALUE_FLAGS.has(tok) && i + 1 < tokens.length) {
        i += 1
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

      // Strictly allowlist non-secret flags only; never inspect --body, --token, etc.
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
      const subjectVal = readValue('--subject')
      if (subjectVal !== null) {
        rawSubject = subjectVal
        continue
      }
    }

    if (!rawTo) continue
    const toBot =
      (rawTo.toLowerCase().startsWith('bot:') ? sanitizeBotToken(rawTo) : null) ??
      params.resolveRecipient?.(rawTo) ??
      null
    if (!toBot) continue

    const fromBot =
      (rawFrom && rawFrom.toLowerCase().startsWith('bot:') ? sanitizeBotToken(rawFrom) : null) ??
      sanitizeBotToken(params.senderBot)
    if (!fromBot || fromBot === toBot) continue

    const defaultKind: BotInteractionKind =
      subcommand === 'reply' ? 'reply' : subcommand === 'worker-start' ? 'dispatch' : 'handoff'
    const kind = normalizeInteractionKind(rawType, defaultKind)
    if (!kind) continue

    const summary = sanitizeInteractionSummary(rawSubject, MAX_INTERACTION_SUMMARY_LEN)
    return summary ? { fromBot, toBot, kind, summary } : { fromBot, toBot, kind }
  }

  return null
}

export function detectInteractionFromTool(params: {
  tool: string | null | undefined
  input: unknown
  senderBot: string | null | undefined
  resolveRecipient?: (rawTarget: string) => string | null
}): DetectedInteraction | null {
  const classified = classifyToolActivity(params.tool, params.input)
  if (!classified || classified.activity !== 'running_cmd') return null
  const command = extractCommandFromToolInput(params.input)
  if (!command) return null
  return detectInteractionFromCommand({
    command,
    senderBot: params.senderBot,
    resolveRecipient: params.resolveRecipient
  })
}

function parseFromHeaderValue(rawValue: string): string | null {
  const trimmed = rawValue.trim()
  if (!trimmed) return null
  const withoutParen = trimmed.replace(/\s*\([^)]*\)\s*$/, '').trim()
  const firstToken = withoutParen.split(/\s+/)[0] ?? ''
  return sanitizeBotToken(firstToken)
}

function extractHeaderMetadata(prompt: string): {
  rawFrom: string | null
  rawKind: string | null
  rawSubject: string | null
} {
  const slice = prompt.slice(0, MAX_PROMPT_HEADER_CHARS)
  const trimmedSlice = slice.trimStart()
  let rawFrom: string | null = null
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
          return { rawFrom, rawKind, rawSubject }
        }
      }
    } catch {
      // Fall through to line/pattern inspection for partial or mixed headers.
    }
  }

  const lines = slice.split(/\r?\n/).slice(0, MAX_PROMPT_HEADER_LINES)
  for (const line of lines) {
    const trimmedLine = line.trim().replace(/^\[|\]$/g, '').trim()
    if (!trimmedLine) continue

    if (!rawFrom) {
      const fromLineMatch = /^from\s*:\s*(.+)$/i.exec(trimmedLine)
      if (fromLineMatch) {
        rawFrom = fromLineMatch[1]
      }
    }
    if (!rawFrom) {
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

  if (!rawFrom) {
    const jsonBlockMatch = /"botRequest"\s*:\s*\{[^{}]{0,400}?"from"\s*:\s*"([^"]+)"/i.exec(slice)
    if (jsonBlockMatch) {
      rawFrom = jsonBlockMatch[1]
    }
  }

  return { rawFrom, rawKind, rawSubject }
}

export function detectInteractionFromPrompt(params: {
  prompt: string | null | undefined
  inputKind: string | null | undefined
  recipientBot: string | null | undefined
}): DetectedInteraction | null {
  if (params.inputKind !== 'orchestration') return null
  const prompt = params.prompt
  if (!prompt || !prompt.trim()) return null

  const toBot = sanitizeBotToken(params.recipientBot)
  if (!toBot) return null

  const { rawFrom, rawKind, rawSubject } = extractHeaderMetadata(prompt)
  if (!rawFrom) return null

  const fromBot = parseFromHeaderValue(rawFrom)
  if (!fromBot || fromBot === toBot) return null

  const kind = normalizeInteractionKind(rawKind, 'handoff') ?? 'handoff'
  const summary = sanitizeInteractionSummary(rawSubject, MAX_INTERACTION_SUMMARY_LEN)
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
