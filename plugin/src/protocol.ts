export type AppearanceScope = 'engaged' | 'focused' | 'all'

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
  bubbleText: string | null
  bubbleKind: string | null
  bubbleFromTTS: boolean
}

export interface StagePanelSnapshot {
  stageOnline: boolean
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
  engagedWindowSec: number
  maxConcurrentPets: number
  discoveredPetsCount: number
  usingProceduralFallback: boolean
  ttsConfigured: boolean
  ttsOnline: boolean
  ttsSpeakConfigured: boolean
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
    'stage.demo': { output: StageActionResult }
    'stage.clear': { output: StageActionResult }
    'stage.reload': { output: StageActionResult }
  }
  interface PluginPanelEvents {
    'state.changed': StagePanelSnapshot
  }
}
