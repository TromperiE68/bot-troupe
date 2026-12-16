import { defineCheck } from 'orca/testing'
import type { StagePanelSnapshot } from './protocol'

const activeSnapshot: StagePanelSnapshot = {
  stageOnline: true,
  visible: true,
  visibilityReason: 'ok',
  enabled: true,
  dutyBot: null,
  spriteScale: 1.0,
  bubbleDurationSec: 7.0,
  language: 'en',
  trackAllWorkspaces: false,
  discoveredPetsCount: 2,
  usingProceduralFallback: false,
  ttsConfigured: false,
  ttsOnline: false,
  focusedBot: 'atlas',
  activeCount: 3,
  discoveredBots: [
    {
      id: 'atlas',
      displayName: 'Atlas',
      accentColor: '#6C9BD2',
      explicitPetId: null,
      assignedPetId: 'fox-pixel',
      assignedPetName: 'Pixel Fox',
      isProcedural: false
    },
    {
      id: 'nova',
      displayName: 'Nova',
      accentColor: '#D99B52',
      explicitPetId: 'owl-coder',
      assignedPetId: 'owl-coder',
      assignedPetName: 'Owl Coder',
      isProcedural: false
    },
    {
      id: 'echo',
      displayName: 'Echo',
      accentColor: '#68AD7D',
      explicitPetId: null,
      assignedPetId: 'fox-pixel',
      assignedPetName: 'Pixel Fox',
      isProcedural: false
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
      phase: 'working',
      animation: 'running',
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
      bubbleText: 'Build finished and all tests are green! Ready for review.',
      bubbleKind: 'tts',
      bubbleFromTTS: true
    },
    {
      bot: 'echo',
      displayName: 'Echo',
      accentColor: '#68AD7D',
      petPackId: 'fox-pixel',
      phase: 'reviewing',
      animation: 'review',
      bubbleText: 'Done!',
      bubbleKind: 'done',
      bubbleFromTTS: false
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
  activeBots: []
}

const offlineSnapshot: StagePanelSnapshot = {
  stageOnline: false,
  visible: false,
  visibilityReason: 'stage_offline',
  enabled: true,
  dutyBot: null,
  spriteScale: 1.0,
  bubbleDurationSec: 7.0,
  language: 'en',
  trackAllWorkspaces: false,
  discoveredPetsCount: 0,
  usingProceduralFallback: true,
  ttsConfigured: false,
  ttsOnline: false,
  focusedBot: null,
  activeCount: 0,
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
