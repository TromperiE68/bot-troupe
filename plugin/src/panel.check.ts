import { defineCheck } from 'orca/testing'
import type { StagePanelSnapshot } from './protocol'

const runningSnapshot: StagePanelSnapshot = {
  stageOnline: true,
  errorKind: null,
  runtimeState: 'running',
  language: 'en',
  connectedHarnessCount: 3,
  totalActiveSessions: 2,
  hasAnyAsking: false,
  orcaSplitNamedBots: true,
  orcaConnectionState: 'connected'
}

const pausedAskingSnapshot: StagePanelSnapshot = {
  stageOnline: true,
  errorKind: null,
  runtimeState: 'running',
  language: 'zh',
  connectedHarnessCount: 2,
  totalActiveSessions: 1,
  hasAnyAsking: true,
  orcaSplitNamedBots: false,
  orcaConnectionState: 'pending_handshake'
}

const authErrorSnapshot: StagePanelSnapshot = {
  stageOnline: false,
  errorKind: 'auth_failed',
  runtimeState: 'disabled',
  language: 'en',
  connectedHarnessCount: 0,
  totalActiveSessions: 0,
  hasAnyAsking: false,
  orcaSplitNamedBots: true,
  orcaConnectionState: 'error'
}

const portConflictSnapshot: StagePanelSnapshot = {
  stageOnline: false,
  errorKind: 'port_conflict',
  runtimeState: 'disabled',
  language: 'en',
  connectedHarnessCount: 0,
  totalActiveSessions: 0,
  hasAnyAsking: false,
  orcaSplitNamedBots: true,
  orcaConnectionState: 'not_connected'
}

const incompatibleSnapshot: StagePanelSnapshot = {
  stageOnline: false,
  errorKind: 'incompatible',
  runtimeState: 'disabled',
  language: 'en',
  connectedHarnessCount: 0,
  totalActiveSessions: 0,
  hasAnyAsking: false,
  orcaSplitNamedBots: true,
  orcaConnectionState: 'not_connected'
}

export default defineCheck({
  runningStage: {
    requests: {
      'stage.status': () => runningSnapshot
    }
  },
  askingMergedZhStage: {
    requests: {
      'stage.status': () => pausedAskingSnapshot
    }
  },
  authErrorStage: {
    requests: {
      'stage.status': () => authErrorSnapshot
    }
  },
  portConflictStage: {
    requests: {
      'stage.status': () => portConflictSnapshot
    }
  },
  incompatibleStage: {
    requests: {
      'stage.status': () => incompatibleSnapshot
    }
  }
})
