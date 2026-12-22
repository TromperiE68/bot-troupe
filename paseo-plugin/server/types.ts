/**
 * Real Paseo 0.22.2/0.22.3 (@getpaseo/plugin, @getpaseo/client, @getpaseo/protocol)
 * server hook & SDK types, plus optional M (main) eager `server.paseo` support and
 * Bot Troupe Stage Phase 1 adapter wire contracts.
 *
 * Zero external npm dependencies are required to type-check or run offline tests.
 */

export type PaseoUnsubscribe = () => void;
export type PluginCleanup = () => void | Promise<void>;

export interface PaseoPermissionRef {
  id: string;
}

export interface PaseoActiveTurn {
  turnId?: string | null;
  startedAt?: string | number | null;
}

export interface PaseoRuntimeInfo {
  provider?: string | null;
  sessionId?: string | null;
}

export interface PaseoAgentRecord {
  id: string;
  serverId?: string | null;
  workspaceId?: string | null;
  parentAgentId?: string | null;
  provider?: string | null;
  status?: "error" | "initializing" | "idle" | "running" | "closed" | string | null;
  internal?: boolean | null;
  archivedAt?: string | null;
  background?: boolean | null;
  labels?: Readonly<Record<string, string>> | null;
  activeTurn?: PaseoActiveTurn | null;
  pendingPermissions?: ReadonlyArray<PaseoPermissionRef> | null;
  runtimeInfo?: PaseoRuntimeInfo | null;
  lastSettledTurnId?: string | null;
  // Intentionally ignored sensitive/display fields (present in real Paseo records):
  title?: unknown;
  displayName?: unknown;
  cwd?: unknown;
  metadata?: unknown;
  prompt?: unknown;
  error?: unknown;
  lastError?: unknown;
}

export interface PaseoAgentListEntry {
  agent: PaseoAgentRecord;
}

export interface PaseoWorkspaceRecord {
  id: string;
  serverId?: string | null;
  internal?: boolean | null;
  background?: boolean | null;
  archivingAt?: string | null;
  archivedAt?: string | null;
  status?: string | null;
  title?: unknown;
  name?: unknown;
  cwd?: unknown;
  metadata?: unknown;
}

export interface PaseoPageInfo {
  nextCursor: string | null;
  prevCursor?: string | null;
  hasMore: boolean;
  totalCount?: number;
}

export interface PaseoListSync {
  generation: string;
  headSeq: number;
  mode: "snapshot" | "changes";
  reason?: string;
  removals?: ReadonlyArray<{ id: string; seq: number }>;
}

export type PaseoAgentUpdatePayload =
  | {
      kind: "upsert";
      agent: PaseoAgentRecord;
      subscriptionId?: string;
      generation?: string;
      seq?: number;
    }
  | {
      kind: "remove";
      agentId: string;
      subscriptionId?: string;
      generation?: string;
      seq?: number;
    };

export type PaseoWorkspaceUpdatePayload =
  | {
      kind: "upsert";
      workspace: PaseoWorkspaceRecord;
      subscriptionId?: string;
      generation?: string;
      seq?: number;
    }
  | {
      kind: "remove";
      id: string;
      subscriptionId?: string;
      generation?: string;
      seq?: number;
    };

export type PaseoSessionUpdateMessage =
  | {
      type: "agent_update";
      payload: PaseoAgentUpdatePayload;
    }
  | {
      type: "workspace_update";
      payload: PaseoWorkspaceUpdatePayload;
    }
  | {
      type: string;
      payload?: unknown;
    };

export interface PaseoSubscriptionObserver<TSnapshot> {
  snapshot(snapshot: TSnapshot): void;
  update(message: PaseoSessionUpdateMessage): void;
  error?(error: unknown): void;
}

export interface PaseoOwnedSubscription<TSnapshot> {
  readonly subscriptionId: string | null;
  readonly ready: Promise<TSnapshot>;
  subscribe(observer: PaseoSubscriptionObserver<TSnapshot>): PaseoUnsubscribe;
  release(): Promise<void>;
}

export interface PaseoAgentListResult {
  requestId?: string;
  subscriptionId?: string | null;
  entries: ReadonlyArray<PaseoAgentListEntry>;
  pageInfo: PaseoPageInfo;
  sync?: PaseoListSync;
  subscription?: PaseoOwnedSubscription<PaseoAgentListResult>;
}

export interface PaseoWorkspaceListResult {
  requestId?: string;
  subscriptionId?: string | null;
  entries: ReadonlyArray<PaseoWorkspaceRecord>;
  pageInfo: PaseoPageInfo;
  sync?: PaseoListSync;
  subscription?: PaseoOwnedSubscription<PaseoWorkspaceListResult>;
}

export interface PaseoListParams {
  page?: {
    limit: number;
    cursor?: string;
  };
  subscribe?: Record<string, never>;
  includeBackground?: boolean;
  filter?: Record<string, unknown>;
}

export interface PaseoAgentsAPI {
  list(params?: PaseoListParams): Promise<PaseoAgentListResult> | PaseoAgentListResult;
  subscribe?(listener: (update: PaseoAgentUpdatePayload) => void): PaseoUnsubscribe;
}

export interface PaseoWorkspacesAPI {
  list(params?: PaseoListParams): Promise<PaseoWorkspaceListResult> | PaseoWorkspaceListResult;
  subscribe?(listener: (update: PaseoWorkspaceUpdatePayload) => void): PaseoUnsubscribe;
}

export interface PaseoSDK {
  agents: PaseoAgentsAPI;
  workspaces?: PaseoWorkspacesAPI;
}

export type PaseoTurnOutcomeKind =
  | "completed"
  | "failed"
  | "canceled"
  | "cancelled"
  | string;

export interface PaseoTurnOutcome {
  kind: PaseoTurnOutcomeKind;
  error?: unknown;
  message?: unknown;
}

/** Matches @getpaseo/plugin/server PluginHookAgent in Paseo 0.22.2/0.22.3. */
export interface PaseoHookAgent {
  id: string;
  workspaceId: string | null;
  parentAgentId: string | null;
  provider: string;
  cwd?: unknown;
  title?: unknown;
  readonly background: boolean;
  metadata?: unknown;
  // Optional fields if provided by future or multi-server hosts:
  serverId?: string | null;
  internal?: boolean | null;
  labels?: Readonly<Record<string, string>> | null;
}

export interface PaseoAgentCreateAfterEvent {
  agent: PaseoHookAgent;
}

export interface PaseoAgentTurnBeforeEvent {
  agent: PaseoHookAgent;
  turnId: string | null;
  startedAt?: string | number | null;
  prompt?: unknown;
  text?: unknown;
}

export interface PaseoAgentTurnAfterEvent {
  agent: PaseoHookAgent;
  turnId: string | null;
  outcome: PaseoTurnOutcome;
  error?: unknown;
  summary?: unknown;
}

export interface PaseoAgentPermissionAfterEvent {
  agent: PaseoHookAgent;
  requestId: string;
  resolution?: unknown;
}

export interface PaseoAgentCloseAfterEvent {
  agent: PaseoHookAgent;
  turnId?: string | null;
  reason?: unknown;
}

export interface PaseoAgentArchiveAfterEvent {
  agent: PaseoHookAgent;
  archivedAt: string;
}

export interface PaseoHookContext {
  /** Present on Paseo 0.22.2/0.22.3 lazily on notification hooks. */
  paseo?: PaseoSDK;
  signal?: AbortSignal;
}

export type PaseoNotificationHookMap = {
  "agent.create.after": PaseoAgentCreateAfterEvent;
  "agent.turn.before": PaseoAgentTurnBeforeEvent;
  "agent.turn.after": PaseoAgentTurnAfterEvent;
  "agent.permission.after": PaseoAgentPermissionAfterEvent;
  "agent.close.after": PaseoAgentCloseAfterEvent;
  "agent.archive.after": PaseoAgentArchiveAfterEvent;
};

export type PaseoNotificationHookName = keyof PaseoNotificationHookMap;

export type PaseoHookHandler<K extends PaseoNotificationHookName> = (
  event: PaseoNotificationHookMap[K],
  context: PaseoHookContext,
) => void | Promise<void>;

export interface PaseoPluginSettings {
  port?: number;
  tokenPath?: string;
}

/** Matches @getpaseo/plugin/server PluginServerContext in Paseo 0.22.2/0.22.3. */
export interface PaseoServerContext {
  addHook<K extends PaseoNotificationHookName>(
    name: K,
    handler: PaseoHookHandler<K>,
  ): PaseoUnsubscribe;
  /** Optional eager SDK handle when running on Paseo main (absent on 0.22.2/0.22.3). */
  paseo?: PaseoSDK;
}

export interface ResolvedBridgeConfig {
  port: number;
  tokenPath: string;
  dataDir: string;
}

export interface ProfileIdentity {
  instanceId: string;
  profileKey: string;
}

export interface SanitizedAgentEntry {
  serverId: string;
  agentId: string;
  workspaceId: string | null;
  provider: string | null;
  providerSessionId: string | null;
  parentAgentId: string | null;
  parentServerId: string | null;
  internal: boolean;
  archived: boolean;
  background: boolean;
  status: string;
  activeTurnId: string | null;
  activeTurnStartedAtMs: number | null;
  lastSettledTurnId: string | null;
  pendingPermissionIds: ReadonlySet<string>;
}

export interface SanitizedWorkspaceEntry {
  serverId: string;
  workspaceId: string;
  background: boolean;
  archived: boolean;
}

export type StageAgentState = "working" | "asking" | "done" | "failed" | "idle";
export type StageEventOutcome = "success" | "failure" | "cancellation";

/** Strict Phase 1 Paseo POST /event v2 payload allowlist. */
export interface StageEventPayload {
  v: 2;
  type: "agent.status";
  source: "paseo";
  harness: "paseo";
  connection_id: string;
  session_id: string;
  turn_id?: string;
  seq?: number;
  event_id: string;
  occurred_at_ms: number;
  state: StageAgentState;
  outcome?: StageEventOutcome;
  adapter_provider?: string;
}

export interface StageEventResponse {
  ok: boolean;
  accepted?: boolean;
  error?: string;
  reason?: string;
  suppressed?: string;
}

export interface AdapterClaim {
  session_id: string;
  agent_id_digest: string;
  provider: string;
  provider_session_digest: string;
  certified: boolean;
}

export interface OverlapDiagnostic {
  provider: string;
  action: string;
  reason: string;
}

export interface RegisterRequest {
  v: 1;
  source: "paseo";
  instance_id: string;
  writer_nonce: string;
  capabilities: string[];
}

export interface RegisterResponse {
  ok: boolean;
  v?: number;
  source?: string;
  instance_id?: string;
  connection_id?: string;
  generation?: number;
  lease_duration_ms?: number;
  renew_interval_ms?: number;
  server_epoch?: string;
  matching_key?: string;
  supported_features?: string[];
  error?: string;
}

export interface RenewRequest {
  v: 1;
  source: "paseo";
  instance_id: string;
  connection_id: string;
  writer_nonce: string;
  active_session_ids: string[];
  claims: AdapterClaim[];
}

export interface RenewResponse {
  ok: boolean;
  connection_id?: string;
  generation?: number;
  lease_duration_ms?: number;
  reconciled_dropped?: number;
  overlap_diagnostics?: OverlapDiagnostic[];
  error?: string;
}

export interface ReleaseRequest {
  v: 1;
  source: "paseo";
  instance_id: string;
  connection_id: string;
  writer_nonce: string;
}

export interface ReleaseResponse {
  ok: boolean;
  revoked?: boolean;
  cleared_sessions?: number;
  error?: string;
}
