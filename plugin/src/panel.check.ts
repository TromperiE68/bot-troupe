import { defineCheck } from 'orca/testing'
import type { StagePanelSnapshot } from './protocol'

const activeSnapshot: StagePanelSnapshot = {
  stageOnline: true,
  errorKind: null,
  visible: true,
  visibilityReason: 'ok',
  enabled: true,
  dutyBot: null,
  spriteScale: 1.0,
  bubbleDurationSec: 7.0,
  language: 'en',
  trackAllWorkspaces: false,
  showDiscoveredBots: false,
  appearanceScope: 'all',
  hostMode: 'hosts',
  activeHost: 'orca',
  activeHostName: 'Orca',
  dockEdge: 'auto',
  resolvedDockMode: 'bottom-right',
  engagedWindowSec: 600,
  maxConcurrentPets: 3,
  edgePeekEnabled: true,
  hideInFullscreen: true,
  optionPassthroughEnabled: true,
  askingSoundEnabled: true,
  doneSoundEnabled: false,
  interactionEffectsEnabled: true,
  fullscreenHidden: false,
  optionPassthrough: false,
  activeInteractions: [
    {
      id: 'int-1',
      fromBot: 'atlas',
      toBot: 'nova',
      kind: 'handoff',
      summary: 'Review release check',
      startedAt: 1730000000,
      expiresAt: 1730000007
    }
  ],
  discoveredPetsCount: 2,
  usingProceduralFallback: false,
  ttsConfigured: false,
  ttsOnline: false,
  ttsSpeakConfigured: false,
  ttsSpeakEnabled: true,
  focusedBot: 'atlas',
  activeCount: 2,
  hiddenBots: ['echo'],
  discoveredBots: [
    {
      id: 'atlas',
      displayName: 'Atlas',
      accentColor: '#6C9BD2',
      explicitPetId: null,
      assignedPetId: 'fox-pixel',
      assignedPetName: 'Pixel Fox',
      isProcedural: false,
      hidden: false,
      anchored: true
    },
    {
      id: 'nova',
      displayName: 'Nova',
      accentColor: '#D99B52',
      explicitPetId: 'owl-coder',
      assignedPetId: 'owl-coder',
      assignedPetName: 'Owl Coder',
      isProcedural: false,
      hidden: false,
      anchored: false
    },
    {
      id: 'echo',
      displayName: 'Echo',
      accentColor: '#68AD7D',
      explicitPetId: null,
      assignedPetId: 'fox-pixel',
      assignedPetName: 'Pixel Fox',
      isProcedural: false,
      hidden: true,
      anchored: false
    }
  ],
  discoveredPets: [
    { id: 'fox-pixel', displayName: 'Pixel Fox', directoryName: 'fox-pixel.codex-pet' },
    { id: 'owl-coder', displayName: 'Owl Coder', directoryName: 'owl-coder.codex-pet' }
  ],
  activeBots: [
    {
      bot: 'atlas',
      displayName: 'Atlas',
      accentColor: '#6C9BD2',
      petPackId: 'fox-pixel',
      phase: 'roaming',
      animation: 'idle',
      anchored: true,
      simulated: false,
      bubbleText: null,
      bubbleKind: null,
      bubbleFromTTS: false,
      activity: 'coding',
      toolCount: 4,
      facing: 'right',
      peekEdge: 'none',
      hostApp: 'orca'
    },
    {
      bot: 'nova',
      displayName: 'Nova',
      accentColor: '#D99B52',
      petPackId: 'owl-coder',
      phase: 'reviewing',
      animation: 'review',
      anchored: false,
      simulated: true,
      bubbleText: 'Build finished and tests are green.',
      bubbleKind: 'tts',
      bubbleFromTTS: true,
      activity: 'reading',
      toolCount: 2,
      facing: 'left',
      peekEdge: 'left',
      hostApp: 'orca'
    }
  ]
}

const idleFallbackSnapshot: StagePanelSnapshot = {
  ...activeSnapshot,
  visible: false,
  visibilityReason: 'stage_idle',
  discoveredPetsCount: 0,
  usingProceduralFallback: true,
  discoveredPets: [],
  activeCount: 0,
  hiddenBots: [],
  activeBots: []
}

const offlineSnapshot: StagePanelSnapshot = {
  stageOnline: false,
  errorKind: 'unreachable',
  visible: false,
  visibilityReason: 'stage_offline',
  enabled: true,
  dutyBot: null,
  spriteScale: 1.0,
  bubbleDurationSec: 7.0,
  language: 'en',
  trackAllWorkspaces: false,
  showDiscoveredBots: false,
  appearanceScope: 'all',
  hostMode: 'hosts',
  activeHost: 'orca',
  activeHostName: 'Orca',
  dockEdge: 'auto',
  resolvedDockMode: 'bottom-right',
  engagedWindowSec: 600,
  maxConcurrentPets: 3,
  edgePeekEnabled: true,
  hideInFullscreen: true,
  optionPassthroughEnabled: true,
  askingSoundEnabled: true,
  doneSoundEnabled: false,
  interactionEffectsEnabled: true,
  fullscreenHidden: false,
  optionPassthrough: false,
  activeInteractions: [],
  discoveredPetsCount: 0,
  usingProceduralFallback: true,
  ttsConfigured: false,
  ttsOnline: false,
  ttsSpeakConfigured: false,
  ttsSpeakEnabled: true,
  focusedBot: null,
  activeCount: 0,
  hiddenBots: [],
  activeBots: [],
  discoveredBots: [],
  discoveredPets: []
}

const askingAndCollabSnapshot: StagePanelSnapshot = {
  ...activeSnapshot,
  activeBots: [
    {
      bot: 'atlas',
      displayName: 'Atlas',
      accentColor: '#6C9BD2',
      petPackId: 'fox-pixel',
      phase: 'waiting',
      animation: 'idle',
      anchored: false,
      simulated: false,
      bubbleText: 'Need confirmation',
      bubbleKind: 'asking',
      bubbleFromTTS: false,
      activity: 'asking',
      toolCount: 8,
      facing: 'right',
      peekEdge: 'none',
      hostApp: 'orca'
    }
  ],
  activeCount: 1
}

export default defineCheck({
  activeStage: {
    requests: {
      'stage.status': () => activeSnapshot
    }
  },
  askingAndCollabStage: {
    requests: {
      'stage.status': () => askingAndCollabSnapshot
    }
  },
  idleFallbackStage: {
    requests: {
      'stage.status': () => idleFallbackSnapshot
    }
  },
  offlineStage: {
    requests: {
      'stage.status': () => offlineSnapshot
    }
  }
})
