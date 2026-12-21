export type StageErrorKind = 'unreachable' | 'auth_failed' | 'port_conflict' | 'incompatible' | null
export type StageRuntimeState = 'running' | 'paused' | 'disabled'
export type ConnectionState = 'not_connected' | 'pending_handshake' | 'connected' | 'error'

export type AgentEventState =
  | 'working'
  | 'waiting'
  | 'asking'
  | 'blocked'
  | 'failed'
  | 'done'
  | 'idle'

export type EventOutcome = 'success' | 'failure' | 'cancellation'

export type BotActivityKind =
  | 'thinking'
  | 'reading'
  | 'coding'
  | 'running_cmd'
  | 'running'
  | 'searching'
  | 'compacting'
  | 'asking'
  | 'proud'

export type BotInteractionKind =
  | 'handoff'
  | 'question'
  | 'reply'
  | 'dispatch'
  | 'worker_done'
  | 'collab'

/** Strict v2 `POST /event` wire contract matching `StageContracts.swift` and `EventDecoder.swift`. */
export interface StageEventV2 {
  v: 2
  type: 'agent.status'
  source: 'orca'
  harness: 'orca'
  event_id: string
  occurred_at_ms: number
  state: AgentEventState
  session_id?: string
  turn_id?: string
  seq?: number
  activity?: BotActivityKind
  host_bundle?: string
  connection_id?: string
  call_id?: string
  parent_session_id?: string
  bot?: string
  display_name?: string
  outcome?: EventOutcome
  tool_count?: number
  big_task?: boolean
  summary?: string
}

/** Minimal redacted snapshot exposed to the single Orca status card (never includes paths, prompts, or tokens). */
export interface StagePanelSnapshot {
  stageOnline: boolean
  errorKind: StageErrorKind
  runtimeState: StageRuntimeState
  language: 'en' | 'zh'
  connectedHarnessCount: number
  totalActiveSessions: number
  hasAnyAsking: boolean
  orcaSplitNamedBots: boolean
  orcaConnectionState: ConnectionState
}

export interface StageActionResult {
  ok: boolean
  message: string
  snapshot: StagePanelSnapshot
}

declare module 'orca' {
  interface PluginRequests {
    'stage.status': { output: StagePanelSnapshot }
    'stage.openSettings': { output: StageActionResult }
    'stage.setOrcaPresentation': { input: { orcaSplitNamedBots: boolean }; output: StageActionResult }
  }
  interface PluginPanelEvents {
    'state.changed': StagePanelSnapshot
  }
}
