import type { BotActivityKind } from './protocol'

export type { BotActivityKind }

export const BIG_TASK_TOOL_THRESHOLD = 8

const MAX_TOOL_LABEL_LENGTH = 64

export interface ClassifiedActivity {
  activity: BotActivityKind
  tool: string
  isAsyncAsk: boolean
}

const IGNORED_TOOLS = new Set([
  'update_steps',
  'task_boundary',
  'manage_task'
])

const ASKING_TOOLS = new Set([
  'ask_question',
  'askuserquestion',
  'request_user_input',
  'request_user_input_async',
  'ask_user',
  'askuser',
  'notify_user',
  'question',
  'permission',
  'permission_request',
  'clarify',
  'exit_plan_mode',
  'exitplanmode',
  'ask',
  'elicitation',
  'request_approval',
  'request_permission'
])

const ASKING_PATTERN =
  /(?:^|_)(?:ask_user|ask_question|request_user_input|request_user_input_async|exit_plan_mode|clarify|notify_user|permission_request|request_permission|request_approval)(?:$|_)/

const READING_TOOLS = new Set([
  'read_file',
  'view_file',
  'view_file_outline',
  'view_code_item',
  'list_dir',
  'list_directory',
  'grep_search',
  'grep',
  'find',
  'find_by_name',
  'codebase_search',
  'code_search',
  'glob',
  'read_resource',
  'list_resources',
  'search_files',
  'ls',
  'cat',
  'ripgrep',
  'read'
])

const CODING_TOOLS = new Set([
  'edit_file',
  'write_file',
  'write_to_file',
  'replace_file_content',
  'multi_replace_file_content',
  'patch',
  'apply_patch',
  'str_replace',
  'str_replace_editor',
  'multi_edit',
  'multiedit',
  'edit',
  'write',
  'create_file',
  'delete_file',
  'notebook_edit',
  'notebookedit',
  'edit_notebook',
  'generate_image'
])

const RUNNING_CMD_TOOLS = new Set([
  'run_command',
  'bash',
  'shell_exec',
  'shell_command',
  'shell',
  'exec',
  'exec_command',
  'execute_command',
  'run_shell_command',
  'command',
  'send_command_input',
  'read_terminal',
  'terminal',
  'command_status',
  'write_stdin',
  'powershell',
  'cmd'
])

const RUNNING_TOOLS = new Set([
  'codemode',
  'batch',
  'execute_script',
  'run_script',
  'run_tests',
  'build',
  'compile'
])

const SEARCHING_TOOLS = new Set([
  'search_web',
  'web_search',
  'websearch',
  'read_url_content',
  'read_url',
  'open_browser_url',
  'fetch',
  'web_fetch',
  'webfetch',
  'google_search',
  'bing_search',
  'brave_search',
  'tavily_search',
  'http_request'
])

const COMPACT_PROMPT_RE = /^\/(?:compact|compress)(?:\s|$)/i

const FUZZY_ACTIVITY_MAP = new Map<string, BotActivityKind>([
  ['thinking', 'thinking'],
  ['reasoning', 'thinking'],
  ['delegating', 'thinking'],
  ['subagent', 'thinking'],
  ['reading', 'reading'],
  ['read', 'reading'],
  ['inspect', 'reading'],
  ['grep', 'reading'],
  ['glob', 'reading'],
  ['view', 'reading'],
  ['coding', 'coding'],
  ['writing', 'coding'],
  ['write', 'coding'],
  ['edit', 'coding'],
  ['patch', 'coding'],
  ['drawing', 'coding'],
  ['draw', 'coding'],
  ['running_cmd', 'running_cmd'],
  ['running', 'running'],
  ['batch', 'running'],
  ['executing', 'running'],
  ['codemode', 'running'],
  ['processing', 'running'],
  ['run', 'running_cmd'],
  ['bash', 'running_cmd'],
  ['shell', 'running_cmd'],
  ['exec', 'running_cmd'],
  ['command', 'running_cmd'],
  ['terminal', 'running_cmd'],
  ['searching', 'searching'],
  ['search', 'searching'],
  ['web', 'searching'],
  ['browse', 'searching'],
  ['fetch', 'searching'],
  ['compacting', 'compacting'],
  ['compact', 'compacting'],
  ['compress', 'compacting'],
  ['asking', 'asking'],
  ['ask', 'asking'],
  ['permission', 'asking'],
  ['elicitation', 'asking'],
  ['question', 'asking'],
  ['approval', 'asking'],
  ['proud', 'proud'],
  ['big_task', 'proud'],
  ['celebrate', 'proud'],
  ['victory', 'proud']
])

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

const UNSAFE_CONTROL_OR_BIDI_RE =
  /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]/g

function sanitizeToolLabel(raw: string): string {
  const cleaned = raw.replace(UNSAFE_CONTROL_OR_BIDI_RE, '').trim()
  if (cleaned.length <= MAX_TOOL_LABEL_LENGTH) return cleaned
  return cleaned.slice(0, MAX_TOOL_LABEL_LENGTH)
}

function normalizeToolLookup(raw: string): {
  full: string
  leaf: string
  withoutColon: string
} {
  const lowered = sanitizeToolLabel(raw).toLowerCase()
  const colonIdx = lowered.lastIndexOf(':')
  const withoutColon =
    colonIdx >= 0 && colonIdx + 1 < lowered.length ? lowered.slice(colonIdx + 1) : lowered
  const dotIdx = withoutColon.lastIndexOf('.')
  const withoutDot =
    dotIdx >= 0 && dotIdx + 1 < withoutColon.length ? withoutColon.slice(dotIdx + 1) : withoutColon
  const full = withoutDot.replace(/-/g, '_')
  const dunderIdx = full.lastIndexOf('__')
  const leaf = dunderIdx >= 0 && dunderIdx + 2 < full.length ? full.slice(dunderIdx + 2) : full
  return { full, leaf, withoutColon }
}

function detectAsyncAsk(full: string, leaf: string, input: unknown): boolean {
  if (leaf === 'request_user_input_async' || full === 'request_user_input_async') {
    return true
  }
  if (leaf.includes('async_ask') || (leaf.includes('async') && /(?:^|_)(?:ask|input|question)(?:$|_)/.test(leaf))) {
    return true
  }
  if (isPlainRecord(input) && (input.async === true || input.isAsync === true)) {
    return true
  }
  return false
}

export function normalizeActivityKind(raw: string | null | undefined): BotActivityKind | null {
  if (!raw) return null
  const key = raw.trim().toLowerCase().replace(/-/g, '_')
  return FUZZY_ACTIVITY_MAP.get(key) ?? null
}

export function isNoiseTool(toolName: string | null | undefined): boolean {
  if (!toolName) return true
  const { full, leaf } = normalizeToolLookup(toolName)
  if (!full) return true
  return IGNORED_TOOLS.has(full) || IGNORED_TOOLS.has(leaf)
}

export function classifyToolActivity(
  toolName: string | null | undefined,
  input?: unknown
): ClassifiedActivity | null {
  if (!toolName) return null
  const tool = sanitizeToolLabel(toolName)
  if (!tool) return null

  const { full, leaf, withoutColon } = normalizeToolLookup(tool)
  if (!full || IGNORED_TOOLS.has(full) || IGNORED_TOOLS.has(leaf)) {
    return null
  }

  if (full.includes('compact') || full.includes('compress')) {
    return { activity: 'compacting', tool, isAsyncAsk: false }
  }

  if (
    ASKING_TOOLS.has(full) ||
    ASKING_TOOLS.has(leaf) ||
    ASKING_PATTERN.test(full) ||
    ASKING_PATTERN.test(leaf)
  ) {
    return {
      activity: 'asking',
      tool,
      isAsyncAsk: detectAsyncAsk(full, leaf, input)
    }
  }

  if (
    RUNNING_CMD_TOOLS.has(full) ||
    RUNNING_CMD_TOOLS.has(leaf)
  ) {
    return { activity: 'running_cmd', tool, isAsyncAsk: false }
  }

  if (
    RUNNING_TOOLS.has(full) ||
    RUNNING_TOOLS.has(leaf)
  ) {
    return { activity: 'running', tool, isAsyncAsk: false }
  }

  if (
    SEARCHING_TOOLS.has(full) ||
    SEARCHING_TOOLS.has(leaf) ||
    full.startsWith('browser') ||
    leaf.startsWith('browser') ||
    withoutColon.startsWith('browser.') ||
    full.includes('_browser_') ||
    leaf.startsWith('web_')
  ) {
    return { activity: 'searching', tool, isAsyncAsk: false }
  }

  if (READING_TOOLS.has(full) || READING_TOOLS.has(leaf)) {
    return { activity: 'reading', tool, isAsyncAsk: false }
  }

  if (CODING_TOOLS.has(full) || CODING_TOOLS.has(leaf)) {
    return { activity: 'coding', tool, isAsyncAsk: false }
  }

  if (leaf.startsWith('read_')) {
    return { activity: 'reading', tool, isAsyncAsk: false }
  }

  return { activity: 'thinking', tool, isAsyncAsk: false }
}

export function isCompactPrompt(prompt: string | null | undefined): boolean {
  if (!prompt) return false
  return COMPACT_PROMPT_RE.test(prompt.slice(0, 128).trimStart())
}

export function classifyPromptActivity(prompt: string | null | undefined): BotActivityKind | null {
  return isCompactPrompt(prompt) ? 'compacting' : null
}

export class TurnToolCounter {
  private readonly counts = new Map<string, number>()
  private readonly threshold: number
  private readonly maxEntries: number

  constructor(threshold: number = BIG_TASK_TOOL_THRESHOLD, maxEntries: number = 512) {
    this.threshold = threshold
    this.maxEntries = maxEntries
  }

  increment(key: string): number {
    if (!key) return 0
    const next = (this.counts.get(key) ?? 0) + 1
    if (this.counts.has(key)) {
      this.counts.delete(key)
    } else if (this.counts.size >= this.maxEntries) {
      const oldest = this.counts.keys().next().value
      if (oldest !== undefined) {
        this.counts.delete(oldest)
      }
    }
    this.counts.set(key, next)
    return next
  }

  get(key: string): number {
    return this.counts.get(key) ?? 0
  }

  reset(key: string): number {
    const prev = this.counts.get(key) ?? 0
    this.counts.delete(key)
    return prev
  }

  consumeTurn(key: string): { toolCount: number; bigTask: boolean } {
    const toolCount = this.reset(key)
    return {
      toolCount,
      bigTask: toolCount >= this.threshold
    }
  }

  clear(): void {
    this.counts.clear()
  }
}
