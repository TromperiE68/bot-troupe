import { actorMapKey, canonicalizeProvider } from "./encoding.ts";
import type {
  PaseoAgentListResult,
  PaseoAgentRecord,
  PaseoAgentUpdatePayload,
  PaseoListParams,
  PaseoListSync,
  PaseoOwnedSubscription,
  PaseoSDK,
  PaseoSessionUpdateMessage,
  PaseoUnsubscribe,
  PaseoWorkspaceListResult,
  PaseoWorkspaceRecord,
  PaseoWorkspaceUpdatePayload,
  SanitizedAgentEntry,
  SanitizedWorkspaceEntry,
} from "./types.ts";

const DEFAULT_SERVER_ID = "default";
const PAGE_LIMIT = 100;
const MAX_PAGES = 32;
const MAX_BUFFERED_DELTAS = 2048;
const DEFAULT_RECONNECT_BASE_MS = 250;
const DEFAULT_RECONNECT_MAX_MS = 30_000;
const PARENT_AGENT_LABEL = "paseo.parent-agent-id";
const PARENT_SERVER_LABEL = "paseo.parent-server-id";
const INTERNAL_LABEL = "paseo.internal";

export interface DirectoryOptions {
  reconnectBaseMs?: number;
  reconnectMaxMs?: number;
  random?: () => number;
}

type CoalescedEntityDelta<T> =
  | { kind: "upsert"; entry: T }
  | { kind: "remove"; serverId: string; id: string };

interface CoalescedDeltaBuffer<T> {
  snapshot: {
    entries: T[];
    epochReset?: "replacement" | "rewind" | "restored";
    subscriptionId?: string | null;
  } | null;
  entries: Map<string, CoalescedEntityDelta<T>>;
}

interface RefreshBatch {
  subscribe: boolean;
  promise: Promise<boolean>;
  resolve: (ok: boolean) => void;
}

function createRefreshBatch(subscribe: boolean): RefreshBatch {
  let resolve!: (ok: boolean) => void;
  const promise = new Promise<boolean>((r) => {
    resolve = r;
  });
  return { subscribe, promise, resolve };
}

function wrapOnceRelease(subscription: { release(): Promise<void> }): PaseoUnsubscribe {
  let called = false;
  return () => {
    if (called) return;
    called = true;
    try {
      void subscription.release().catch(() => {
        // Best-effort cleanup of owned subscription.
      });
    } catch {
      // Best-effort cleanup of owned subscription.
    }
  };
}

function mapSyncEpochReset(sync?: PaseoListSync): "replacement" | "rewind" | undefined {
  if (!sync || sync.mode !== "snapshot") return undefined;
  if (sync.reason === "generation_changed") return "replacement";
  if (sync.reason === "cursor_expired" || sync.reason === "changes_too_large") return "rewind";
  return undefined;
}

function createDeltaBuffer<T>(): CoalescedDeltaBuffer<T> {
  return { snapshot: null, entries: new Map() };
}

function clearDeltaBuffer<T>(buffer: CoalescedDeltaBuffer<T>): void {
  buffer.snapshot = null;
  buffer.entries.clear();
}

function snapshotAndClearDeltaBuffer<T>(buffer: CoalescedDeltaBuffer<T>): CoalescedDeltaBuffer<T> {
  const copy: CoalescedDeltaBuffer<T> = {
    snapshot: buffer.snapshot,
    entries: new Map(buffer.entries),
  };
  clearDeltaBuffer(buffer);
  return copy;
}

export interface DirectoryCallbacks {
  onSnapshot(agents: ReadonlyArray<SanitizedAgentEntry>, meta: { epochReset?: "replacement" | "rewind" | "restored" }): void;
  onUpsert(agent: SanitizedAgentEntry): void;
  onRemove(serverId: string, agentId: string): void;
  onEpochReset(kind: "replacement" | "rewind" | "restored" | "gap"): void;
  onStreamStatus(connected: boolean): void;
}

/**
 * Extract only non-sensitive lifecycle fields from a raw Paseo agent record.
 * Forbidden text fields (title, displayName, cwd, metadata, prompt, error) are never copied.
 */
export function sanitizeAgentRecord(raw: PaseoAgentRecord): SanitizedAgentEntry | null {
  if (!raw || typeof raw.id !== "string" || raw.id.length === 0) {
    return null;
  }
  const serverId = typeof raw.serverId === "string" && raw.serverId.length > 0
    ? raw.serverId
    : DEFAULT_SERVER_ID;
  const workspaceId = typeof raw.workspaceId === "string" && raw.workspaceId.length > 0
    ? raw.workspaceId
    : null;
  const labels = raw.labels && typeof raw.labels === "object" ? raw.labels : null;
  const parentAgentId =
    (typeof raw.parentAgentId === "string" && raw.parentAgentId.length > 0 ? raw.parentAgentId : null) ??
    (labels && typeof labels[PARENT_AGENT_LABEL] === "string" && labels[PARENT_AGENT_LABEL].length > 0
      ? labels[PARENT_AGENT_LABEL]
      : null);
  const parentServerId = labels && typeof labels[PARENT_SERVER_LABEL] === "string" && labels[PARENT_SERVER_LABEL].length > 0
    ? labels[PARENT_SERVER_LABEL]
    : null;
  const internal = raw.internal === true || labels?.[INTERNAL_LABEL] === "true";
  const archived = typeof raw.archivedAt === "string" && raw.archivedAt.length > 0;
  const background = raw.background === true;

  const provider = canonicalizeProvider(raw.provider ?? raw.runtimeInfo?.provider ?? null);
  const rawSessionId = raw.runtimeInfo?.sessionId;
  const providerSessionId = typeof rawSessionId === "string" && rawSessionId.length > 0
    ? rawSessionId
    : null;

  const activeTurnId = typeof raw.activeTurn?.turnId === "string" && raw.activeTurn.turnId.length > 0
    ? raw.activeTurn.turnId
    : null;
  const activeTurnStartedAtMs = parseTimestampMs(raw.activeTurn?.startedAt);
  const lastSettledTurnId = typeof raw.lastSettledTurnId === "string" && raw.lastSettledTurnId.length > 0
    ? raw.lastSettledTurnId
    : null;

  const pendingPermissionIds = new Set<string>();
  if (Array.isArray(raw.pendingPermissions)) {
    for (const perm of raw.pendingPermissions) {
      if (perm && typeof perm === "object" && typeof perm.id === "string" && perm.id.length > 0) {
        pendingPermissionIds.add(perm.id);
      }
    }
  }

  const status = typeof raw.status === "string" && raw.status.length > 0
    ? raw.status
    : activeTurnId !== null
      ? "running"
      : "idle";

  return {
    serverId,
    agentId: raw.id,
    workspaceId,
    provider,
    providerSessionId,
    parentAgentId,
    parentServerId,
    internal,
    archived,
    background,
    status,
    activeTurnId,
    activeTurnStartedAtMs,
    lastSettledTurnId,
    pendingPermissionIds,
  };
}

export function sanitizeWorkspaceRecord(raw: PaseoWorkspaceRecord): SanitizedWorkspaceEntry | null {
  if (!raw || typeof raw.id !== "string" || raw.id.length === 0) {
    return null;
  }
  const serverId = typeof raw.serverId === "string" && raw.serverId.length > 0
    ? raw.serverId
    : DEFAULT_SERVER_ID;
  return {
    serverId,
    workspaceId: raw.id,
    background: raw.background === true || raw.internal === true,
    archived:
      (typeof raw.archivingAt === "string" && raw.archivingAt.length > 0) ||
      (typeof raw.archivedAt === "string" && raw.archivedAt.length > 0),
  };
}

export function parseTimestampMs(value: string | number | null | undefined): number | null {
  if (typeof value === "number" && Number.isFinite(value) && value > 0) {
    return Math.floor(value);
  }
  if (typeof value === "string" && value.length > 0) {
    const parsed = Date.parse(value);
    if (Number.isFinite(parsed) && parsed > 0) {
      return Math.floor(parsed);
    }
  }
  return null;
}

/**
 * Dual-version Paseo SDK directory & workspace reconciler.
 * - Eagerly attaches when `server.paseo` is present at activation (M / main).
 * - Lazily attaches once on first hook carrying `context.paseo` (R / v0.22.2).
 * - Cleans up only its own subscriptions on dispose() and never disposes the host API.
 */
export class PaseoDirectory {
  private readonly callbacks: DirectoryCallbacks;
  private readonly reconnectBaseMs: number;
  private readonly reconnectMaxMs: number;
  private readonly random: () => number;

  private readonly agents = new Map<string, SanitizedAgentEntry>();
  private readonly workspaces = new Map<string, SanitizedWorkspaceEntry>();
  private sdk: PaseoSDK | null = null;
  private attached = false;
  private disposed = false;
  private snapshotLoaded = false;
  private hasActiveAgentSubscription = false;
  private agentSubscriptionUsesLegacy = false;
  private agentSubscriptionHandle: PaseoOwnedSubscription<PaseoAgentListResult> | null = null;
  private agentSubscriptionId: string | null = null;
  private agentSubscriptionEpoch = 0;
  private agentSubscriptionUnsub: PaseoUnsubscribe | null = null;
  private agentSubscriptionRelease: PaseoUnsubscribe | null = null;
  private agentPaginationRecoveryInFlight = false;

  private hasActiveWorkspaceSubscription = false;
  private workspaceSubscriptionRequired = false;
  private workspaceSubscriptionHandle: PaseoOwnedSubscription<PaseoWorkspaceListResult> | null = null;
  private workspaceSubscriptionId: string | null = null;
  private workspaceSubscriptionEpoch = 0;
  private workspaceSubscriptionUnsub: PaseoUnsubscribe | null = null;
  private workspaceSubscriptionRelease: PaseoUnsubscribe | null = null;
  private workspacePaginationRecoveryInFlight = false;

  private subscriptionDisconnected = false;
  private streamConnected = false;
  private lastNotifiedStreamStatus: boolean | null = null;
  private initPromise: Promise<void> | null = null;
  private bootstrapEpoch = 0;
  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectAttempt = 0;
  private errorCount = 0;

  private agentRefreshGeneration = 0;
  private agentFetchLoopToken = 0;
  private agentFetchRunning = false;
  private pendingAgentRefresh: RefreshBatch | null = null;
  private bufferingAgentDeltas = false;
  private readonly agentDeltaBuffer: CoalescedDeltaBuffer<SanitizedAgentEntry> = createDeltaBuffer();
  private agentFetchInvalidated = false;

  private workspaceRefreshGeneration = 0;
  private workspaceFetchLoopToken = 0;
  private workspaceFetchRunning = false;
  private pendingWorkspaceRefresh: RefreshBatch | null = null;
  private bufferingWorkspaceDeltas = false;
  private readonly workspaceDeltaBuffer: CoalescedDeltaBuffer<SanitizedWorkspaceEntry> = createDeltaBuffer();
  private workspaceFetchInvalidated = false;

  constructor(callbacks: DirectoryCallbacks, options?: DirectoryOptions) {
    this.callbacks = callbacks;
    this.reconnectBaseMs = options?.reconnectBaseMs ?? DEFAULT_RECONNECT_BASE_MS;
    this.reconnectMaxMs = options?.reconnectMaxMs ?? DEFAULT_RECONNECT_MAX_MS;
    this.random = options?.random ?? Math.random;
  }

  public isAttached(): boolean {
    return this.attached;
  }

  public isSnapshotLoaded(): boolean {
    return this.snapshotLoaded;
  }

  public isStreamConnected(): boolean {
    return this.streamConnected && this.computeStreamConnected();
  }

  public hasActiveSubscription(): boolean {
    return this.hasActiveAgentSubscription;
  }

  private setStreamConnected(connected: boolean): void {
    if (this.lastNotifiedStreamStatus === connected && this.streamConnected === connected) {
      return;
    }
    this.streamConnected = connected;
    this.lastNotifiedStreamStatus = connected;
    this.callbacks.onStreamStatus(connected);
  }

  private isAgentHandleLive(): boolean {
    if (!this.hasActiveAgentSubscription || this.subscriptionDisconnected || this.agentPaginationRecoveryInFlight) {
      return false;
    }
    if (this.agentSubscriptionHandle !== null) {
      const liveId = this.agentSubscriptionHandle.subscriptionId;
      return typeof liveId === "string" && liveId.length > 0 && liveId === this.agentSubscriptionId;
    }
    return this.agentSubscriptionUsesLegacy;
  }

  private isWorkspaceHandleLive(): boolean {
    if (this.workspacePaginationRecoveryInFlight) {
      return false;
    }
    if (this.workspaceSubscriptionHandle !== null) {
      const liveId = this.workspaceSubscriptionHandle.subscriptionId;
      return typeof liveId === "string" && liveId.length > 0 && liveId === this.workspaceSubscriptionId;
    }
    if (this.workspaceSubscriptionRequired && !this.hasActiveWorkspaceSubscription) {
      return false;
    }
    return true;
  }

  private computeStreamConnected(): boolean {
    return this.isAgentHandleLive() && this.isWorkspaceHandleLive();
  }

  public getErrorCount(): number {
    return this.errorCount;
  }

  public getAgentDeltaBufferSize(): number {
    return this.agentDeltaBuffer.entries.size;
  }

  public getWorkspaceDeltaBufferSize(): number {
    return this.workspaceDeltaBuffer.entries.size;
  }

  /** Number of pending coalesced refresh batches (bounded at 0 or 1 per category). */
  public getPendingRefreshBatchCount(): number {
    return (this.pendingAgentRefresh ? 1 : 0) + (this.pendingWorkspaceRefresh ? 1 : 0);
  }

  public getAgent(serverId: string, agentId: string): SanitizedAgentEntry | null {
    return this.agents.get(actorMapKey(serverId, agentId)) ?? null;
  }

  public isWorkspaceVisible(serverId: string, workspaceId: string | null): boolean {
    if (!workspaceId) return true;
    const ws = this.workspaces.get(actorMapKey(serverId, workspaceId));
    if (!ws) return true;
    return !ws.background && !ws.archived;
  }

  /**
   * Attach to the Paseo SDK once (idempotent). Safe for both eager (M) and lazy (R) paths.
   */
  public attachIfNeeded(sdk: PaseoSDK | undefined | null): Promise<void> {
    if (this.disposed || !sdk) {
      return Promise.resolve();
    }
    this.sdk = sdk;
    if (this.initPromise) {
      return this.initPromise;
    }
    // Respect an active backoff retry timer instead of letting hooks hammer reconnect immediately.
    if (this.retryTimer !== null) {
      return Promise.resolve();
    }
    this.attached = true;
    this.initPromise = this.bootstrap(sdk);
    return this.initPromise;
  }

  /**
   * Re-fetch full directory & workspace snapshots after gap, reconnect, or 409 lease expiry.
   */
  public async refreshAll(): Promise<void> {
    if (this.disposed || !this.sdk) return;
    const sdk = this.sdk;
    await this.requestWorkspaceRefresh(sdk, false);
    if (this.disposed) return;
    await this.requestAgentRefresh(sdk, false);
  }

  /**
   * Refresh agent directory after a permission hint without tearing down subscriptions.
   */
  public async refreshAgentsHint(): Promise<void> {
    if (this.disposed || !this.sdk) return;
    await this.requestAgentRefresh(this.sdk, false);
  }

  /**
   * Fire-and-forget permission hint refresh: allocates ZERO Promises and attaches ZERO
   * `.catch()` handlers when a refresh batch is already pending (prevents O(N) heap growth).
   */
  public scheduleAgentsRefreshHint(): void {
    if (this.disposed || !this.sdk || this.pendingAgentRefresh !== null) return;
    this.safeFire(this.requestAgentRefresh(this.sdk, false));
  }

  /**
   * Fire-and-forget workspace refresh coalesced without retaining per-caller Promise chains.
   */
  public scheduleWorkspacesRefreshHint(): void {
    if (this.disposed || !this.sdk || this.pendingWorkspaceRefresh !== null) return;
    this.safeFire(this.requestWorkspaceRefresh(this.sdk, false));
  }

  /**
   * Release only owned subscriptions. Never disposes the host Paseo SDK.
   */
  public dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.bootstrapEpoch += 1;
    this.clearRetryTimer();
    this.teardownAgentSubscription();
    this.teardownWorkspaceSubscription();
    this.subscriptionDisconnected = false;
    this.attached = false;
    this.initPromise = null;
    this.setStreamConnected(false);
  }

  private releaseAgentSubscriptionHandles(): void {
    this.agentSubscriptionEpoch += 1;
    this.agentPaginationRecoveryInFlight = false;
    this.hasActiveAgentSubscription = false;
    this.agentSubscriptionUsesLegacy = false;
    this.agentSubscriptionId = null;

    const unsub = this.agentSubscriptionUnsub;
    const release = this.agentSubscriptionRelease;
    this.agentSubscriptionUnsub = null;
    this.agentSubscriptionRelease = null;
    this.agentSubscriptionHandle = null;

    if (typeof unsub === "function") {
      try {
        unsub();
      } catch {
        // Best-effort cleanup of owned listener.
      }
    }
    if (typeof release === "function") {
      try {
        release();
      } catch {
        // Best-effort cleanup of owned subscription.
      }
    }
  }

  private teardownAgentSubscription(): void {
    this.agentRefreshGeneration += 1;
    this.agentFetchLoopToken += 1;
    this.settlePendingBatch("agent", false);
    this.agentFetchRunning = false;
    this.bufferingAgentDeltas = false;
    clearDeltaBuffer(this.agentDeltaBuffer);
    this.agentFetchInvalidated = false;
    this.releaseAgentSubscriptionHandles();
  }

  private releaseWorkspaceSubscriptionHandles(): void {
    this.workspaceSubscriptionEpoch += 1;
    this.workspacePaginationRecoveryInFlight = false;
    this.hasActiveWorkspaceSubscription = false;
    this.workspaceSubscriptionId = null;

    const unsub = this.workspaceSubscriptionUnsub;
    const release = this.workspaceSubscriptionRelease;
    this.workspaceSubscriptionUnsub = null;
    this.workspaceSubscriptionRelease = null;
    this.workspaceSubscriptionHandle = null;

    if (typeof unsub === "function") {
      try {
        unsub();
      } catch {
        // Best-effort cleanup of owned listener.
      }
    }
    if (typeof release === "function") {
      try {
        release();
      } catch {
        // Best-effort cleanup of owned subscription.
      }
    }
  }

  private teardownWorkspaceSubscription(): void {
    this.workspaceRefreshGeneration += 1;
    this.workspaceFetchLoopToken += 1;
    this.settlePendingBatch("workspace", false);
    this.workspaceFetchRunning = false;
    this.bufferingWorkspaceDeltas = false;
    clearDeltaBuffer(this.workspaceDeltaBuffer);
    this.workspaceFetchInvalidated = false;
    this.releaseWorkspaceSubscriptionHandles();
  }

  private handleAgentSubscriptionError(epoch: number): void {
    if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
    this.bootstrapEpoch += 1;
    this.teardownAgentSubscription();
    this.subscriptionDisconnected = true;
    this.setStreamConnected(false);
    this.attached = false;
    this.initPromise = null;
    this.recordSafeError();
    this.scheduleReconnect();
  }

  private handleWorkspaceSubscriptionError(epoch: number): void {
    if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
    this.bootstrapEpoch += 1;
    this.teardownWorkspaceSubscription();
    this.setStreamConnected(false);
    this.attached = false;
    this.initPromise = null;
    this.recordSafeError();
    this.scheduleReconnect();
  }

  private safeFire(promise: Promise<unknown>): void {
    void promise.catch(() => {
      this.recordSafeError();
    });
  }

  private recordSafeError(): void {
    this.errorCount += 1;
  }

  private clearRetryTimer(): void {
    if (this.retryTimer !== null) {
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
    }
  }

  private scheduleReconnect(): void {
    if (this.disposed || this.retryTimer !== null || !this.sdk) {
      return;
    }
    const exp = Math.min(this.reconnectMaxMs, this.reconnectBaseMs * Math.pow(2, this.reconnectAttempt));
    this.reconnectAttempt = Math.min(this.reconnectAttempt + 1, 10);
    const jitter = 0.75 + this.random() * 0.5;
    const delayMs = Math.min(this.reconnectMaxMs, Math.max(5, Math.floor(exp * jitter)));

    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;
      if (this.disposed || !this.sdk) return;
      const needsResubscribe = !this.hasActiveAgentSubscription ||
        (this.workspaceSubscriptionRequired && !this.hasActiveWorkspaceSubscription);
      if (needsResubscribe && !this.initPromise) {
        this.safeFire(this.attachIfNeeded(this.sdk));
      } else {
        this.safeFire(this.refreshAll());
      }
    }, delayMs);
    if (typeof this.retryTimer.unref === "function") {
      this.retryTimer.unref();
    }
  }

  private async bootstrap(sdk: PaseoSDK): Promise<void> {
    const epoch = ++this.bootstrapEpoch;
    const needsWorkspace = Boolean(sdk.workspaces && typeof sdk.workspaces.list === "function") &&
      !this.hasActiveWorkspaceSubscription;
    const wsOk = needsWorkspace ? await this.requestWorkspaceRefresh(sdk, true) : true;
    if (this.disposed || epoch !== this.bootstrapEpoch) return;

    const needsAgent = Boolean(sdk.agents && typeof sdk.agents.list === "function") &&
      !this.hasActiveAgentSubscription;
    const agOk = wsOk ? (needsAgent ? await this.requestAgentRefresh(sdk, true) : true) : false;
    if (this.disposed || epoch !== this.bootstrapEpoch) return;

    if (wsOk && agOk) {
      this.reconnectAttempt = 0;
      return;
    }
    if (!wsOk || (!agOk && needsWorkspace)) {
      this.teardownWorkspaceSubscription();
    }
    if (!agOk && needsAgent) {
      this.teardownAgentSubscription();
    }
    this.setStreamConnected(this.computeStreamConnected());
    this.attached = false;
    this.initPromise = null;
    this.scheduleReconnect();
  }

  private settlePendingBatch(kind: "agent" | "workspace", ok: boolean): void {
    if (kind === "agent") {
      const batch = this.pendingAgentRefresh;
      this.pendingAgentRefresh = null;
      batch?.resolve(ok);
    } else {
      const batch = this.pendingWorkspaceRefresh;
      this.pendingWorkspaceRefresh = null;
      batch?.resolve(ok);
    }
  }

  private requestWorkspaceRefresh(sdk: PaseoSDK, subscribe: boolean): Promise<boolean> {
    if (this.disposed) return Promise.resolve(false);
    let batch = this.pendingWorkspaceRefresh;
    if (batch) {
      batch.subscribe = batch.subscribe || subscribe;
    } else {
      batch = createRefreshBatch(subscribe);
      this.pendingWorkspaceRefresh = batch;
    }
    const returnPromise = batch.promise;
    if (this.workspaceFetchRunning) {
      return returnPromise;
    }
    const loopToken = ++this.workspaceFetchLoopToken;
    this.workspaceFetchRunning = true;
    void (async () => {
      try {
        while (!this.disposed && loopToken === this.workspaceFetchLoopToken && this.pendingWorkspaceRefresh !== null) {
          const current = this.pendingWorkspaceRefresh;
          this.pendingWorkspaceRefresh = null;
          const doSub = current.subscribe;
          try {
            await this.runWorkspaceSnapshotFetch(sdk, doSub);
            current.resolve(!this.disposed && loopToken === this.workspaceFetchLoopToken);
          } catch {
            current.resolve(false);
            if (this.disposed || loopToken !== this.workspaceFetchLoopToken) {
              if (this.disposed && loopToken === this.workspaceFetchLoopToken) {
                this.settlePendingBatch("workspace", false);
              }
              return;
            }
            this.recordSafeError();
            this.scheduleReconnect();
            if (doSub) {
              // Never let coalesced plain refreshes mask a failed subscription bootstrap.
              this.settlePendingBatch("workspace", false);
              return;
            }
          }
        }
        if (this.disposed && loopToken === this.workspaceFetchLoopToken) {
          this.settlePendingBatch("workspace", false);
        }
      } finally {
        if (loopToken === this.workspaceFetchLoopToken) {
          this.workspaceFetchRunning = false;
        }
      }
    })();
    return returnPromise;
  }

  private requestAgentRefresh(sdk: PaseoSDK, subscribe: boolean): Promise<boolean> {
    if (this.disposed) return Promise.resolve(false);
    let batch = this.pendingAgentRefresh;
    if (batch) {
      batch.subscribe = batch.subscribe || subscribe;
    } else {
      batch = createRefreshBatch(subscribe);
      this.pendingAgentRefresh = batch;
    }
    const returnPromise = batch.promise;
    if (this.agentFetchRunning) {
      return returnPromise;
    }
    const loopToken = ++this.agentFetchLoopToken;
    this.agentFetchRunning = true;
    void (async () => {
      try {
        while (!this.disposed && loopToken === this.agentFetchLoopToken && this.pendingAgentRefresh !== null) {
          const current = this.pendingAgentRefresh;
          this.pendingAgentRefresh = null;
          const doSub = current.subscribe;
          try {
            await this.runAgentSnapshotFetch(sdk, doSub);
            current.resolve(!this.disposed && loopToken === this.agentFetchLoopToken);
            if (!this.disposed && loopToken === this.agentFetchLoopToken) {
              this.reconnectAttempt = 0;
            }
          } catch {
            current.resolve(false);
            if (this.disposed || loopToken !== this.agentFetchLoopToken) {
              if (this.disposed && loopToken === this.agentFetchLoopToken) {
                this.settlePendingBatch("agent", false);
              }
              return;
            }
            this.recordSafeError();
            this.setStreamConnected(false);
            this.scheduleReconnect();
            if (doSub) {
              // Never let coalesced plain refreshes mask a failed subscription bootstrap.
              this.settlePendingBatch("agent", false);
              return;
            }
          }
        }
        if (this.disposed && loopToken === this.agentFetchLoopToken) {
          this.settlePendingBatch("agent", false);
        }
      } finally {
        if (loopToken === this.agentFetchLoopToken) {
          this.agentFetchRunning = false;
        }
      }
    })();
    return returnPromise;
  }

  private recordAgentDelta(delta: CoalescedEntityDelta<SanitizedAgentEntry>): void {
    const key = delta.kind === "upsert"
      ? actorMapKey(delta.entry.serverId, delta.entry.agentId)
      : actorMapKey(delta.serverId, delta.id);
    this.agentDeltaBuffer.entries.set(key, delta);
    if (this.agentDeltaBuffer.entries.size > MAX_BUFFERED_DELTAS) {
      clearDeltaBuffer(this.agentDeltaBuffer);
      this.agentFetchInvalidated = true;
      this.recordSafeError();
      if (this.sdk) {
        this.safeFire(this.requestAgentRefresh(this.sdk, false));
      }
    }
  }

  private recordWorkspaceDelta(delta: CoalescedEntityDelta<SanitizedWorkspaceEntry>): void {
    const key = delta.kind === "upsert"
      ? actorMapKey(delta.entry.serverId, delta.entry.workspaceId)
      : actorMapKey(delta.serverId, delta.id);
    this.workspaceDeltaBuffer.entries.set(key, delta);
    if (this.workspaceDeltaBuffer.entries.size > MAX_BUFFERED_DELTAS) {
      clearDeltaBuffer(this.workspaceDeltaBuffer);
      this.workspaceFetchInvalidated = true;
      this.recordSafeError();
      if (this.sdk) {
        this.safeFire(this.requestWorkspaceRefresh(this.sdk, false));
      }
    }
  }

  private async runWorkspaceSnapshotFetch(sdk: PaseoSDK, subscribe: boolean): Promise<void> {
    if (!sdk.workspaces || typeof sdk.workspaces.list !== "function") {
      return;
    }
    const gen = ++this.workspaceRefreshGeneration;
    const preserveBuffer = this.workspaceFetchInvalidated;
    this.workspaceFetchInvalidated = false;
    this.bufferingWorkspaceDeltas = true;
    if (!preserveBuffer) {
      clearDeltaBuffer(this.workspaceDeltaBuffer);
    }

    const collected: SanitizedWorkspaceEntry[] = [];
    let cursor: string | undefined;
    let firstPage = true;
    let targetSubId: string | null = this.workspaceSubscriptionHandle?.subscriptionId ?? null;

    try {
      for (let page = 0; page < MAX_PAGES; page++) {
        if (this.disposed || gen !== this.workspaceRefreshGeneration) return;
        const params: PaseoListParams = {
          includeBackground: true,
          page: cursor ? { limit: PAGE_LIMIT, cursor } : { limit: PAGE_LIMIT },
        };
        if (subscribe && firstPage) params.subscribe = {};

        const result = await sdk.workspaces.list(params);
        if (this.disposed || gen !== this.workspaceRefreshGeneration) {
          if (result.subscription) {
            wrapOnceRelease(result.subscription)();
          }
          return;
        }

        if (subscribe && firstPage) {
          this.attachWorkspaceSubscription(sdk, result);
          if (this.disposed || gen !== this.workspaceRefreshGeneration) {
            return;
          }
          targetSubId = this.workspaceSubscriptionHandle?.subscriptionId ?? null;
        }

        const list = Array.isArray(result.entries) ? result.entries : [];
        for (const raw of list) {
          const sanitized = sanitizeWorkspaceRecord(raw);
          if (sanitized) {
            collected.push(sanitized);
          }
        }

        firstPage = false;
        const nextCursor = result.pageInfo?.hasMore ? result.pageInfo.nextCursor : null;
        if (typeof nextCursor === "string" && nextCursor.length > 0) {
          cursor = nextCursor;
        } else {
          break;
        }
      }

      if (this.disposed || gen !== this.workspaceRefreshGeneration) return;
      if (this.workspaceFetchInvalidated) {
        return;
      }
      const buffered = snapshotAndClearDeltaBuffer(this.workspaceDeltaBuffer);
      this.bufferingWorkspaceDeltas = false;
      this.workspacePaginationRecoveryInFlight = false;

      const reconciled = new Map<string, SanitizedWorkspaceEntry>();
      if (buffered.snapshot) {
        for (const entry of buffered.snapshot.entries) {
          reconciled.set(actorMapKey(entry.serverId, entry.workspaceId), entry);
        }
        if (buffered.snapshot.subscriptionId !== undefined) {
          targetSubId = buffered.snapshot.subscriptionId;
        }
      } else {
        for (const entry of collected) {
          reconciled.set(actorMapKey(entry.serverId, entry.workspaceId), entry);
        }
      }
      for (const delta of buffered.entries.values()) {
        if (delta.kind === "upsert") {
          reconciled.set(actorMapKey(delta.entry.serverId, delta.entry.workspaceId), delta.entry);
        } else if (delta.kind === "remove") {
          reconciled.delete(actorMapKey(delta.serverId, delta.id));
        }
      }
      this.applyWorkspaceSnapshot([...reconciled.values()]);
      if (this.workspaceSubscriptionHandle !== null) {
        const liveId = this.workspaceSubscriptionHandle.subscriptionId;
        if (typeof targetSubId === "string" && targetSubId.length > 0 && liveId === targetSubId) {
          this.workspaceSubscriptionId = targetSubId;
        }
      }
      this.setStreamConnected(this.computeStreamConnected());
    } catch (err) {
      if (gen === this.workspaceRefreshGeneration) {
        const buffered = snapshotAndClearDeltaBuffer(this.workspaceDeltaBuffer);
        this.bufferingWorkspaceDeltas = false;
        if (!this.disposed) {
          this.replayWorkspaceDeltasDirect(buffered);
        }
      }
      throw err;
    } finally {
      if (gen === this.workspaceRefreshGeneration && !this.workspaceFetchInvalidated && this.bufferingWorkspaceDeltas) {
        this.bufferingWorkspaceDeltas = false;
        clearDeltaBuffer(this.workspaceDeltaBuffer);
      }
    }
  }

  private async runAgentSnapshotFetch(sdk: PaseoSDK, subscribe: boolean): Promise<void> {
    if (!sdk.agents || typeof sdk.agents.list !== "function") {
      return;
    }
    const gen = ++this.agentRefreshGeneration;
    const preserveBuffer = this.agentFetchInvalidated;
    this.agentFetchInvalidated = false;
    this.bufferingAgentDeltas = true;
    if (!preserveBuffer) {
      clearDeltaBuffer(this.agentDeltaBuffer);
    }

    const collected: SanitizedAgentEntry[] = [];
    let cursor: string | undefined;
    let firstPage = true;
    let epochReset: "replacement" | "rewind" | "restored" | undefined;
    let targetSubId: string | null = this.agentSubscriptionHandle?.subscriptionId ?? null;

    try {
      for (let page = 0; page < MAX_PAGES; page++) {
        if (this.disposed || gen !== this.agentRefreshGeneration) return;
        const params: PaseoListParams = {
          page: cursor ? { limit: PAGE_LIMIT, cursor } : { limit: PAGE_LIMIT },
        };
        if (subscribe && firstPage) params.subscribe = {};

        const result = await sdk.agents.list(params);
        if (this.disposed || gen !== this.agentRefreshGeneration) {
          if (result.subscription) {
            wrapOnceRelease(result.subscription)();
          }
          return;
        }

        if (firstPage) {
          epochReset = mapSyncEpochReset(result.sync);
        }

        if (subscribe && firstPage) {
          this.attachAgentSubscription(sdk, result);
          if (this.disposed || gen !== this.agentRefreshGeneration) {
            return;
          }
          targetSubId = this.agentSubscriptionHandle?.subscriptionId ?? null;
        }

        const list = Array.isArray(result.entries) ? result.entries : [];
        for (const entry of list) {
          const raw = entry && typeof entry === "object" && "agent" in entry ? entry.agent : null;
          if (!raw) continue;
          const sanitized = sanitizeAgentRecord(raw);
          if (sanitized) {
            collected.push(sanitized);
          }
        }

        firstPage = false;
        const nextCursor = result.pageInfo?.hasMore ? result.pageInfo.nextCursor : null;
        if (typeof nextCursor === "string" && nextCursor.length > 0) {
          cursor = nextCursor;
        } else {
          break;
        }
      }

      if (this.disposed || gen !== this.agentRefreshGeneration) return;
      // If a bare epochReset/gap or delta-buffer overflow arrived mid-fetch, discard the
      // stale pre-reset pages and let the serialized loop immediately re-fetch cleanly.
      if (this.agentFetchInvalidated) {
        return;
      }

      const buffered = snapshotAndClearDeltaBuffer(this.agentDeltaBuffer);
      this.bufferingAgentDeltas = false;
      this.agentPaginationRecoveryInFlight = false;

      const reconciled = new Map<string, SanitizedAgentEntry>();
      if (buffered.snapshot) {
        for (const entry of buffered.snapshot.entries) {
          reconciled.set(actorMapKey(entry.serverId, entry.agentId), entry);
        }
        if (buffered.snapshot.epochReset) {
          epochReset = buffered.snapshot.epochReset;
        }
        if (buffered.snapshot.subscriptionId !== undefined) {
          targetSubId = buffered.snapshot.subscriptionId;
        }
      } else {
        for (const entry of collected) {
          reconciled.set(actorMapKey(entry.serverId, entry.agentId), entry);
        }
      }
      for (const delta of buffered.entries.values()) {
        if (delta.kind === "upsert") {
          reconciled.set(actorMapKey(delta.entry.serverId, delta.entry.agentId), delta.entry);
        } else if (delta.kind === "remove") {
          reconciled.delete(actorMapKey(delta.serverId, delta.id));
        }
      }

      if (this.agentSubscriptionHandle !== null) {
        const liveId = this.agentSubscriptionHandle.subscriptionId;
        if (typeof targetSubId === "string" && targetSubId.length > 0 && liveId === targetSubId) {
          this.agentSubscriptionId = targetSubId;
        }
      }
      // Only mark stream live when active owned handles match reconciled subscription IDs.
      this.setStreamConnected(this.computeStreamConnected());
      this.applyAgentSnapshot([...reconciled.values()], epochReset);
    } catch (err) {
      if (gen === this.agentRefreshGeneration) {
        const buffered = snapshotAndClearDeltaBuffer(this.agentDeltaBuffer);
        this.bufferingAgentDeltas = false;
        if (!this.disposed) {
          this.replayAgentDeltasDirect(buffered);
        }
      }
      throw err;
    } finally {
      if (gen === this.agentRefreshGeneration && !this.agentFetchInvalidated && this.bufferingAgentDeltas) {
        this.bufferingAgentDeltas = false;
        clearDeltaBuffer(this.agentDeltaBuffer);
      }
    }
  }

  private replayAgentDeltasDirect(buffer: CoalescedDeltaBuffer<SanitizedAgentEntry>): void {
    if (buffer.snapshot) {
      this.applyAgentSnapshot(buffer.snapshot.entries, buffer.snapshot.epochReset);
    }
    for (const delta of buffer.entries.values()) {
      if (delta.kind === "upsert") {
        this.agents.set(actorMapKey(delta.entry.serverId, delta.entry.agentId), delta.entry);
        this.callbacks.onUpsert(delta.entry);
      } else if (delta.kind === "remove") {
        this.agents.delete(actorMapKey(delta.serverId, delta.id));
        this.callbacks.onRemove(delta.serverId, delta.id);
      }
    }
  }

  private replayWorkspaceDeltasDirect(buffer: CoalescedDeltaBuffer<SanitizedWorkspaceEntry>): void {
    if (buffer.snapshot) {
      this.applyWorkspaceSnapshot(buffer.snapshot.entries);
    }
    for (const delta of buffer.entries.values()) {
      if (delta.kind === "upsert") {
        this.workspaces.set(actorMapKey(delta.entry.serverId, delta.entry.workspaceId), delta.entry);
        this.reconcileAgentsInWorkspace(delta.entry.serverId, delta.entry.workspaceId);
      } else if (delta.kind === "remove") {
        this.workspaces.delete(actorMapKey(delta.serverId, delta.id));
        this.reconcileAgentsInWorkspace(delta.serverId, delta.id);
      }
    }
  }

  private attachAgentSubscription(sdk: PaseoSDK, result: PaseoAgentListResult): boolean {
    const subscription: PaseoOwnedSubscription<PaseoAgentListResult> | undefined = result.subscription;
    const initialRequestId = result.requestId;
    let sawInitialSnapshot = false;

    this.releaseAgentSubscriptionHandles();
    const epoch = this.agentSubscriptionEpoch;
    const prevDisconnected = this.subscriptionDisconnected;
    this.hasActiveAgentSubscription = true;
    this.subscriptionDisconnected = false;

    // Register owned subscription release (once-only) BEFORE calling subscribe()
    // so both synchronous error callbacks and thrown errors clean up with zero leaks.
    if (subscription && typeof subscription.release === "function") {
      this.agentSubscriptionHandle = subscription;
      this.agentSubscriptionRelease = wrapOnceRelease(subscription);
    }

    let subscribed = false;
    try {
      if (subscription && typeof subscription.subscribe === "function") {
        const unsub = subscription.subscribe({
          snapshot: (snap) => {
            if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
            if (!sawInitialSnapshot && initialRequestId !== undefined && snap.requestId === initialRequestId) {
              sawInitialSnapshot = true;
              return;
            }
            sawInitialSnapshot = true;
            this.handleAgentSnapshotPush(sdk, snap, epoch);
          },
          update: (message: PaseoSessionUpdateMessage) => {
            if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
            if (message.type === "agent_update" && message.payload && typeof message.payload === "object") {
              this.handleAgentUpdatePayload(message.payload as PaseoAgentUpdatePayload, epoch);
            }
          },
          error: () => {
            this.handleAgentSubscriptionError(epoch);
          },
        });
        if (this.disposed || epoch !== this.agentSubscriptionEpoch) {
          if (typeof unsub === "function") {
            try {
              unsub();
            } catch {
              // Best-effort cleanup of superseded listener.
            }
          }
          return false;
        }
        this.agentSubscriptionUnsub = typeof unsub === "function" ? unsub : null;
        this.agentSubscriptionUsesLegacy = false;
        subscribed = true;
      } else if (typeof sdk.agents.subscribe === "function") {
        const unsub = sdk.agents.subscribe((payload) => {
          if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
          this.handleAgentUpdatePayload(payload, epoch);
        });
        if (this.disposed || epoch !== this.agentSubscriptionEpoch) {
          if (typeof unsub === "function") {
            try {
              unsub();
            } catch {
              // Best-effort cleanup of superseded listener.
            }
          }
          return false;
        }
        this.agentSubscriptionUnsub = typeof unsub === "function" ? unsub : null;
        this.agentSubscriptionUsesLegacy = true;
        subscribed = true;
      }
    } catch (err) {
      if (epoch === this.agentSubscriptionEpoch) {
        this.releaseAgentSubscriptionHandles();
        this.subscriptionDisconnected = prevDisconnected;
        this.setStreamConnected(this.computeStreamConnected());
      }
      throw err;
    }

    if (!subscribed && epoch === this.agentSubscriptionEpoch) {
      this.releaseAgentSubscriptionHandles();
      this.subscriptionDisconnected = prevDisconnected;
      this.setStreamConnected(this.computeStreamConnected());
    }
    return subscribed;
  }

  private attachWorkspaceSubscription(sdk: PaseoSDK, result: PaseoWorkspaceListResult): boolean {
    const subscription: PaseoOwnedSubscription<PaseoWorkspaceListResult> | undefined = result.subscription;
    const initialRequestId = result.requestId;
    let sawInitialSnapshot = false;

    this.releaseWorkspaceSubscriptionHandles();
    const epoch = this.workspaceSubscriptionEpoch;

    if (subscription && typeof subscription.release === "function") {
      this.workspaceSubscriptionHandle = subscription;
      this.workspaceSubscriptionRelease = wrapOnceRelease(subscription);
    }

    let subscribed = false;
    try {
      if (subscription && typeof subscription.subscribe === "function") {
        const unsub = subscription.subscribe({
          snapshot: (snap) => {
            if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
            if (!sawInitialSnapshot && initialRequestId !== undefined && snap.requestId === initialRequestId) {
              sawInitialSnapshot = true;
              return;
            }
            sawInitialSnapshot = true;
            this.handleWorkspaceSnapshotPush(sdk, snap, epoch);
          },
          update: (message: PaseoSessionUpdateMessage) => {
            if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
            if (message.type === "workspace_update" && message.payload && typeof message.payload === "object") {
              this.handleWorkspaceUpdatePayload(message.payload as PaseoWorkspaceUpdatePayload, epoch);
            }
          },
          error: () => {
            this.handleWorkspaceSubscriptionError(epoch);
          },
        });
        if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) {
          if (typeof unsub === "function") {
            try {
              unsub();
            } catch {
              // Best-effort cleanup of superseded listener.
            }
          }
          return false;
        }
        this.workspaceSubscriptionUnsub = typeof unsub === "function" ? unsub : null;
        this.hasActiveWorkspaceSubscription = true;
        this.workspaceSubscriptionRequired = true;
        subscribed = true;
      } else if (sdk.workspaces && typeof sdk.workspaces.subscribe === "function") {
        const unsub = sdk.workspaces.subscribe((payload) => {
          if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
          this.handleWorkspaceUpdatePayload(payload, epoch);
        });
        if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) {
          if (typeof unsub === "function") {
            try {
              unsub();
            } catch {
              // Best-effort cleanup of superseded listener.
            }
          }
          return false;
        }
        this.workspaceSubscriptionUnsub = typeof unsub === "function" ? unsub : null;
        this.hasActiveWorkspaceSubscription = true;
        this.workspaceSubscriptionRequired = true;
        subscribed = true;
      }
    } catch (err) {
      if (epoch === this.workspaceSubscriptionEpoch) {
        this.releaseWorkspaceSubscriptionHandles();
      }
      throw err;
    }

    if (!subscribed && epoch === this.workspaceSubscriptionEpoch) {
      this.releaseWorkspaceSubscriptionHandles();
    }
    return subscribed;
  }

  private handleAgentSnapshotPush(sdk: PaseoSDK, snap: PaseoAgentListResult, epoch: number): void {
    if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
    const entries = Array.isArray(snap.entries) ? snap.entries : [];
    const sanitized: SanitizedAgentEntry[] = [];
    for (const item of entries) {
      const raw = item && typeof item === "object" && "agent" in item ? item.agent : null;
      if (!raw) continue;
      const entry = sanitizeAgentRecord(raw);
      if (entry) sanitized.push(entry);
    }
    // Only treat genuine sync reset reasons as epoch resets; ordinary reconnect snapshots reconcile in place.
    const epochReset = mapSyncEpochReset(snap.sync);
    const liveId = this.agentSubscriptionHandle?.subscriptionId ?? null;
    const snapSubId = typeof snap.subscriptionId === "string" && snap.subscriptionId.length > 0
      ? snap.subscriptionId
      : liveId;

    if (snap.pageInfo?.hasMore) {
      this.agentSubscriptionId = null;
      this.agentPaginationRecoveryInFlight = true;
      this.setStreamConnected(false);
      if (epochReset) {
        this.callbacks.onEpochReset(epochReset);
      }
      if (this.bufferingAgentDeltas) {
        clearDeltaBuffer(this.agentDeltaBuffer);
        this.agentFetchInvalidated = true;
      }
      this.safeFire(this.requestAgentRefresh(sdk, false));
      return;
    }

    if (this.bufferingAgentDeltas) {
      this.agentDeltaBuffer.entries.clear();
      this.agentDeltaBuffer.snapshot = {
        entries: sanitized,
        epochReset,
        subscriptionId: snapSubId,
      };
      return;
    }

    this.agentPaginationRecoveryInFlight = false;
    this.subscriptionDisconnected = false;
    if (this.agentSubscriptionHandle !== null) {
      if (typeof snapSubId === "string" && snapSubId.length > 0 && liveId === snapSubId) {
        this.agentSubscriptionId = snapSubId;
      } else {
        this.agentSubscriptionId = null;
      }
    }
    this.applyAgentSnapshot(sanitized, epochReset);
    this.setStreamConnected(this.computeStreamConnected());
  }

  private handleAgentUpdatePayload(payload: PaseoAgentUpdatePayload, epoch: number): void {
    if (this.disposed || epoch !== this.agentSubscriptionEpoch) return;
    if (payload.kind === "upsert") {
      const entry = sanitizeAgentRecord(payload.agent);
      if (!entry) return;
      if (this.bufferingAgentDeltas) {
        this.recordAgentDelta({ kind: "upsert", entry });
      } else {
        this.agents.set(actorMapKey(entry.serverId, entry.agentId), entry);
        this.callbacks.onUpsert(entry);
      }
      this.setStreamConnected(this.computeStreamConnected());
      return;
    }
    if (payload.kind === "remove") {
      const serverId = DEFAULT_SERVER_ID;
      if (typeof payload.agentId !== "string" || payload.agentId.length === 0) return;
      if (this.bufferingAgentDeltas) {
        this.recordAgentDelta({ kind: "remove", serverId, id: payload.agentId });
      } else {
        this.agents.delete(actorMapKey(serverId, payload.agentId));
        this.callbacks.onRemove(serverId, payload.agentId);
      }
    }
  }

  private handleWorkspaceSnapshotPush(sdk: PaseoSDK, snap: PaseoWorkspaceListResult, epoch: number): void {
    if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
    const liveId = this.workspaceSubscriptionHandle?.subscriptionId ?? null;
    const snapSubId = typeof snap.subscriptionId === "string" && snap.subscriptionId.length > 0
      ? snap.subscriptionId
      : liveId;

    if (snap.pageInfo?.hasMore) {
      this.workspaceSubscriptionId = null;
      this.workspacePaginationRecoveryInFlight = true;
      this.setStreamConnected(false);
      if (this.bufferingWorkspaceDeltas) {
        clearDeltaBuffer(this.workspaceDeltaBuffer);
        this.workspaceFetchInvalidated = true;
      }
      this.safeFire(this.requestWorkspaceRefresh(sdk, false));
      return;
    }
    const entries: SanitizedWorkspaceEntry[] = [];
    for (const raw of Array.isArray(snap.entries) ? snap.entries : []) {
      const sanitized = sanitizeWorkspaceRecord(raw);
      if (sanitized) entries.push(sanitized);
    }
    if (this.bufferingWorkspaceDeltas) {
      this.workspaceDeltaBuffer.entries.clear();
      this.workspaceDeltaBuffer.snapshot = {
        entries,
        subscriptionId: snapSubId,
      };
      return;
    }
    this.workspacePaginationRecoveryInFlight = false;
    if (this.workspaceSubscriptionHandle !== null) {
      if (typeof snapSubId === "string" && snapSubId.length > 0 && liveId === snapSubId) {
        this.workspaceSubscriptionId = snapSubId;
      } else {
        this.workspaceSubscriptionId = null;
      }
    }
    this.applyWorkspaceSnapshot(entries);
    this.setStreamConnected(this.computeStreamConnected());
  }

  private handleWorkspaceUpdatePayload(payload: PaseoWorkspaceUpdatePayload, epoch: number): void {
    if (this.disposed || epoch !== this.workspaceSubscriptionEpoch) return;
    if (payload.kind === "upsert") {
      const entry = sanitizeWorkspaceRecord(payload.workspace);
      if (!entry) return;
      if (this.bufferingWorkspaceDeltas) {
        this.recordWorkspaceDelta({ kind: "upsert", entry });
      } else {
        this.workspaces.set(actorMapKey(entry.serverId, entry.workspaceId), entry);
        this.reconcileAgentsInWorkspace(entry.serverId, entry.workspaceId);
      }
      return;
    }
    if (payload.kind === "remove") {
      const serverId = DEFAULT_SERVER_ID;
      if (typeof payload.id !== "string" || payload.id.length === 0) return;
      if (this.bufferingWorkspaceDeltas) {
        this.recordWorkspaceDelta({ kind: "remove", serverId, id: payload.id });
      } else {
        this.workspaces.delete(actorMapKey(serverId, payload.id));
        this.reconcileAgentsInWorkspace(serverId, payload.id);
      }
    }
  }

  private applyWorkspaceSnapshot(entries: ReadonlyArray<SanitizedWorkspaceEntry>): void {
    const prev = new Map(this.workspaces);
    this.workspaces.clear();
    for (const entry of entries) {
      this.workspaces.set(actorMapKey(entry.serverId, entry.workspaceId), entry);
    }
    const touched = new Set<string>();
    for (const [k, ws] of prev) {
      const next = this.workspaces.get(k);
      if (!next || next.background !== ws.background || next.archived !== ws.archived) {
        touched.add(k);
      }
    }
    for (const [k] of this.workspaces) {
      if (!prev.has(k)) {
        touched.add(k);
      }
    }
    for (const k of touched) {
      const ws = this.workspaces.get(k) ?? prev.get(k);
      if (ws) {
        this.reconcileAgentsInWorkspace(ws.serverId, ws.workspaceId);
      }
    }
  }

  private reconcileAgentsInWorkspace(serverId: string, workspaceId: string): void {
    for (const agent of this.agents.values()) {
      if (agent.serverId === serverId && agent.workspaceId === workspaceId) {
        this.callbacks.onUpsert(agent);
      }
    }
  }

  private applyAgentSnapshot(
    entries: ReadonlyArray<SanitizedAgentEntry>,
    epochReset?: "replacement" | "rewind" | "restored",
  ): void {
    this.agents.clear();
    for (const entry of entries) {
      this.agents.set(actorMapKey(entry.serverId, entry.agentId), entry);
    }
    this.snapshotLoaded = true;
    this.callbacks.onSnapshot(entries, { epochReset });
  }
}
