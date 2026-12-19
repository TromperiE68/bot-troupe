export type AppearanceScope = 'all' | 'engaged' | 'focused'
export type HostMode = 'hosts' | 'orca' | 'standalone'
export type DockEdge = 'auto' | 'bottom-left' | 'bottom-right' | 'above-composer'
export type ResolvedDockMode = 'bottom-left' | 'bottom-right' | 'above-composer'
export type StageErrorKind = 'unreachable' | 'auth_failed' | 'port_conflict' | null

export type BotActivityKind =
  | 'thinking'
  | 'reading'
  | 'coding'
  | 'running_cmd'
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

export type PeekEdge = 'none' | 'left' | 'right'

export interface StageConfigPatch {
  edgePeekEnabled?: boolean
  hideInFullscreen?: boolean
  optionPassthroughEnabled?: boolean
  askingSoundEnabled?: boolean
  doneSoundEnabled?: boolean
  interactionEffectsEnabled?: boolean
}

export interface StageInteractionSummary {
  id: string
  fromBot: string
  toBot: string
  kind: BotInteractionKind
  summary: string | null
  startedAt: number
  expiresAt: number
}

export interface DiscoveredBot {
  id: string
  displayName: string
  accentColor: string
  explicitPetId: string | null
  assignedPetId: string
  assignedPetName: string
  isProcedural: boolean
  hidden: boolean
  anchored: boolean
}

export interface DiscoveredPet {
  id: string
  displayName: string
  directoryName: string
}

export interface StageActiveBot {
  bot: string
  displayName: string
  accentColor: string
  petPackId: string | null
  phase: string
  animation: string
  anchored: boolean
  simulated: boolean
  bubbleText: string | null
  bubbleKind: string | null
  bubbleFromTTS: boolean
  activity?: BotActivityKind | null
  toolCount?: number
  facing?: 'left' | 'right'
  peekEdge?: PeekEdge
  hostApp?: string | null
}

export interface StagePanelSnapshot {
  stageOnline: boolean
  errorKind: StageErrorKind
  visible: boolean
  visibilityReason: string
  enabled: boolean
  dutyBot: string | null
  spriteScale: number
  bubbleDurationSec: number
  language: 'en' | 'zh'
  trackAllWorkspaces: boolean
  showDiscoveredBots: boolean
  appearanceScope: AppearanceScope
  hostMode: HostMode
  activeHost: string | null
  activeHostName: string | null
  dockEdge: DockEdge
  resolvedDockMode: ResolvedDockMode
  engagedWindowSec: number
  maxConcurrentPets: number
  edgePeekEnabled: boolean
  hideInFullscreen: boolean
  optionPassthroughEnabled: boolean
  askingSoundEnabled: boolean
  doneSoundEnabled: boolean
  interactionEffectsEnabled: boolean
  fullscreenHidden?: boolean
  optionPassthrough?: boolean
  activeInteractions?: StageInteractionSummary[]
  discoveredPetsCount: number
  usingProceduralFallback: boolean
  ttsConfigured: boolean
  ttsOnline: boolean
  ttsSpeakConfigured: boolean
  ttsSpeakEnabled: boolean
  focusedBot: string | null
  activeCount: number
  hiddenBots: string[]
  activeBots: StageActiveBot[]
  discoveredBots: DiscoveredBot[]
  discoveredPets: DiscoveredPet[]
}

export interface StageActionResult {
  ok: boolean
  message: string
  snapshot: StagePanelSnapshot
}

declare module 'orca' {
  interface PluginRequests {
    'stage.status': { output: StagePanelSnapshot }
    'stage.toggle': { input?: { enabled?: boolean }; output: StageActionResult }
    'stage.resetPositions': { output: StageActionResult }
    'stage.setDutyBot': { input: { dutyBot: string | null }; output: StageActionResult }
    'stage.setBotPet': { input: { botId: string; petId: string | null }; output: StageActionResult }
    'stage.setTrackAllWorkspaces': { input: { trackAllWorkspaces: boolean }; output: StageActionResult }
    'stage.setShowDiscoveredBots': { input: { showDiscoveredBots: boolean }; output: StageActionResult }
    'stage.setAppearanceScope': { input: { appearanceScope: AppearanceScope }; output: StageActionResult }
    'stage.setHostMode': { input: { hostMode: HostMode }; output: StageActionResult }
    'stage.setDockEdge': { input: { dockEdge: DockEdge }; output: StageActionResult }
    'stage.setClickVoice': { input: { ttsSpeakEnabled: boolean }; output: StageActionResult }
    'stage.setConfig': { input: StageConfigPatch; output: StageActionResult }
    'stage.unhideBot': { input: { botId: string }; output: StageActionResult }
    'stage.showAllHidden': { output: StageActionResult }
    'stage.unpinBot': { input: { botId: string }; output: StageActionResult }
    'stage.demo': { output: StageActionResult }
    'stage.clear': { output: StageActionResult }
    'stage.reload': { output: StageActionResult }
  }
  interface PluginPanelEvents {
    'state.changed': StagePanelSnapshot
  }
}
