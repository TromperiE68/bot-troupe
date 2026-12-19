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
      bubbleFromTTS: false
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
      bubbleFromTTS: true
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

export default defineCheck({
  activeStage: {
    requests: {
      'stage.status': () => activeSnapshot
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
