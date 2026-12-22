export const MAX_EVENT_SUMMARY_LEN = 40
export const MAX_RAW_SUMMARY_CHARS = 256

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

const UNSAFE_CONTROL_OR_BIDI_RE =
  /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]/g
const SECRET_ASSIGNMENT_RE =
  /\b[a-z0-9_]*(?:token|api[ _-]?key|secret|password|passwd|auth(?:orization)?|cookie|bearer)[a-z0-9_]*\s*[:=]\s*(?:"[^"]*"|'[^']*'|\S+)/gi
const SECRET_VALUE_RE =
  /(?:-----BEGIN [A-Z0-9 ]+-----|\bBearer\s+(?!(?:authentication|auth|token|tokens|scheme)\b(?![-._~+/=]))[A-Za-z0-9._~+/=-]+|\bBasic\s+[A-Za-z0-9+/]{8,}={0,2}(?=\s|$)|\bAIza[0-9A-Za-z_-]{35}\b|\b(?:sk|pk|ghp|gho|ghu|ghs|ghr|xox[baprs]|glpat)[-_][A-Za-z0-9_-]{12,}|\bAKIA[0-9A-Z]{16}\b|\b[A-Fa-f0-9]{32,}\b|\b[A-Za-z0-9+/=_-]{40,}\b)/gi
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
