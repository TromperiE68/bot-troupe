import {
  actorMapKey,
  canonicalizeProvider,
  deriveAgentIdDigest,
  deriveEventId,
  deriveProviderSessionDigest,
  deriveSessionId,
  deriveTurnId,
} from "./encoding.ts";
import { parseTimestampMs } from "./directory.ts";
import type {
  AdapterClaim,
  PaseoAgentArchiveAfterEvent,
  PaseoAgentCloseAfterEvent,
  PaseoAgentCreateAfterEvent,
  PaseoAgentPermissionAfterEvent,
  PaseoAgentTurnAfterEvent,
  PaseoAgentTurnBeforeEvent,
  ProfileIdentity,
  SanitizedAgentEntry,
  StageAgentState,
  StageEventOutcome,
  StageEventPayload,
} from "./types.ts";

export const HEARTBEAT_INTERVAL_MS = 60_000;
const DONE_LINGER_MS = 6_000;
const FAILED_LINGER_MS = 12_000;
const MAX_TOMBSTONES_PER_ACTOR = 256;
const MAX_SEQ_HISTORY_PER_ACTOR = 64;
const MAX_BUFFERED_HOOKS_PER_ACTOR = 16;
const MAX_BUFFERED_ACTORS = 128;
const HOOK_BUFFER_TTL_MS = 5_000;
const DEFAULT_SERVER_ID = "default";

interface BufferedHook {
  receivedAtMs: number;
  apply: () => void;
}

interface ActorState {
  key: string;
  serverId: string;
  agentId: string;
  sessionId: string;
  workspaceId: string | null;
  provider: string | null;
  providerSessionId: string | null;
  /** Internal only for Phase 2 — never emitted on Phase 1 wire payloads. */
  parentAgentId: string | null;
  parentServerId: string | null;
  directoryConfirmed: boolean;
  eligible: boolean;
  running: boolean;
  activeTurnToken: string | null;
  activeTurnId: string | null;
  activeTurnSeq: number;
  localGenerationCounter: number;
  lifecycleOrdinal: number;
  turnEpoch: number;
  pendingPermissions: Set<string>;
  tombstonedTurnTokens: Set<string>;
  tombstoneOrder: string[];
  lastSeqByTurnId: Map<string, number>;
  turnIdSeqOrder: string[];
  emittedState: StageAgentState | null;
  lastEmittedAtMs: number;
  lastTerminalState: "done" | "failed" | null;
  lastTerminalAtMs: number;
  lastCloseTurnEpoch: number;
}

export interface ReducerOptions {
  identity: ProfileIdentity;
  getConnectionId: () => string | null;
  isWorkspaceVisible: (serverId: string, workspaceId: string | null) => boolean;
  isSnapshotLoaded: () => boolean;
  isStreamLive: () => boolean;
  onEmit: (event: StageEventPayload) => void;
  now?: () => number;
}

/**
 * Pure deterministic Paseo lifecycle reducer.
 * - Tracks exact Set<string> of pending permission IDs.
 * - Never emits title, display_name, cwd, summary, prompts, error text, metadata, bot, or parent_session_id.
 * - Gates export on positive directory membership (briefly buffering short hook pairs while resolving).
 */
export class PaseoReducer {
  private readonly identity: ProfileIdentity;
  private readonly getConnectionId: () => string | null;
  private readonly isWorkspaceVisible: (serverId: string, workspaceId: string | null) => boolean;
  private readonly isSnapshotLoaded: () => boolean;
  private readonly isStreamLive: () => boolean;
  private readonly onEmit: (event: StageEventPayload) => void;
  private readonly now: () => number;

  private readonly actors = new Map<string, ActorState>();
  private readonly bufferedHooks = new Map<string, BufferedHook[]>();
  private streamLive = false;

  constructor(options: ReducerOptions) {
    this.identity = options.identity;
    this.getConnectionId = options.getConnectionId;
    this.isWorkspaceVisible = options.isWorkspaceVisible;
    this.isSnapshotLoaded = options.isSnapshotLoaded;
    this.isStreamLive = options.isStreamLive;
    this.onEmit = options.onEmit;
    this.now = options.now ?? (() => Date.now());
  }

  public setStreamLive(live: boolean): void {
    this.streamLive = live;
  }

  public getActorCount(): number {
    return this.actors.size;
  }

  public getPendingPermissionCount(serverId: string, agentId: string): number {
    const actor = this.actors.get(actorMapKey(serverId, agentId));
    return actor ? actor.pendingPermissions.size : 0;
  }

  /** Internal relationship accessor kept in memory for Phase 2 (never sent over Phase 1 wire). */
  public getInternalParent(serverId: string, agentId: string): { serverId: string | null; agentId: string } | null {
    const actor = this.actors.get(actorMapKey(serverId, agentId));
    if (!actor || !actor.parentAgentId) return null;
    return { serverId: actor.parentServerId, agentId: actor.parentAgentId };
  }

  public getActiveSessionIds(): string[] {
    const ids: string[] = [];
    for (const actor of this.actors.values()) {
      if (actor.directoryConfirmed && actor.eligible && (actor.running || actor.pendingPermissions.size > 0)) {
        ids.push(actor.sessionId);
      }
    }
    return ids;
  }

  public getClaims(matchingKey: string): AdapterClaim[] {
    const claims: AdapterClaim[] = [];
    for (const actor of this.actors.values()) {
      if (!actor.directoryConfirmed || !actor.eligible) continue;
      if (!actor.running && actor.pendingPermissions.size === 0) continue;
      if (!actor.provider || !actor.providerSessionId) continue;
      claims.push({
        session_id: actor.sessionId,
        agent_id_digest: deriveAgentIdDigest(
          matchingKey,
          this.identity.instanceId,
          actor.serverId,
          actor.agentId,
        ),
        provider: actor.provider,
        provider_session_digest: deriveProviderSessionDigest(
          matchingKey,
          actor.provider,
          actor.providerSessionId,
        ),
        certified: false,
      });
    }
    return claims;
  }

  public onEpochReset(_kind: "replacement" | "rewind" | "restored" | "gap"): void {
    // Clear old generation baselines without emitting synthetic terminal celebrations.
    for (const actor of this.actors.values()) {
      actor.running = false;
      actor.activeTurnToken = null;
      actor.activeTurnId = null;
      actor.activeTurnSeq = 0;
      actor.pendingPermissions.clear();
      actor.tombstonedTurnTokens.clear();
      actor.tombstoneOrder.length = 0;
      actor.emittedState = null;
      actor.lastTerminalState = null;
      actor.lastTerminalAtMs = 0;
      actor.directoryConfirmed = false;
    }
    this.bufferedHooks.clear();
  }

  public onDirectorySnapshot(
    entries: ReadonlyArray<SanitizedAgentEntry>,
    meta: { epochReset?: "replacement" | "rewind" | "restored" } = {},
  ): void {
    if (meta.epochReset) {
      this.onEpochReset(meta.epochReset);
    }

    const seenKeys = new Set<string>();
    for (const entry of entries) {
      const key = actorMapKey(entry.serverId, entry.agentId);
      seenKeys.add(key);
      this.applyDirectoryEntry(entry, true);
    }

    // Clear actors absent from the full snapshot (respecting recent terminal linger).
    for (const [key, actor] of this.actors) {
      if (!seenKeys.has(key)) {
        this.clearRemovedActor(actor);
        this.actors.delete(key);
      }
    }

    // Drop any expired buffered hooks for actors still not present after a full snapshot.
    this.pruneBufferedHooks(true);
  }

  public onDirectoryUpsert(entry: SanitizedAgentEntry): void {
    this.applyDirectoryEntry(entry, false);
  }

  public onDirectoryRemove(serverId: string, agentId: string): void {
    const key = actorMapKey(serverId, agentId);
    this.bufferedHooks.delete(key);
    const actor = this.actors.get(key);
    if (!actor) return;
    this.clearRemovedActor(actor);
    this.actors.delete(key);
  }

  public onCreateAfter(event: PaseoAgentCreateAfterEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;
    const key = actorMapKey(serverId, agentId);
    const actor = this.ensureActor(serverId, agentId);

    const provider = canonicalizeProvider(event.agent?.provider ?? null);
    if (provider) actor.provider = provider;

    if (typeof event.agent?.workspaceId === "string" && event.agent.workspaceId.length > 0) {
      actor.workspaceId = event.agent.workspaceId;
    }

    if (typeof event.agent?.parentAgentId === "string" && event.agent.parentAgentId.length > 0) {
      actor.parentAgentId = event.agent.parentAgentId;
      actor.parentServerId = null;
    } else if (event.agent?.labels) {
      const parentId = event.agent.labels["paseo.parent-agent-id"];
      const parentServer = event.agent.labels["paseo.parent-server-id"];
      if (typeof parentId === "string" && parentId.length > 0) {
        actor.parentAgentId = parentId;
        actor.parentServerId = typeof parentServer === "string" && parentServer.length > 0 ? parentServer : null;
      }
    }

    // Never export background or internal agents.
    if (event.agent?.background === true || event.agent?.internal === true) {
      this.bufferedHooks.delete(key);
      actor.eligible = false;
    }
  }

  public onTurnBefore(event: PaseoAgentTurnBeforeEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;

    this.runOrBuffer(serverId, agentId, () => {
      const actor = this.actors.get(actorMapKey(serverId, agentId));
      if (!actor || !actor.directoryConfirmed || !actor.eligible) return;

      const provider = canonicalizeProvider(event.agent?.provider ?? actor.provider);
      if (provider) actor.provider = provider;

      const rawTurnId = typeof event.turnId === "string" && event.turnId.length > 0 ? event.turnId : null;
      if (rawTurnId && actor.tombstonedTurnTokens.has(rawTurnId)) {
        // Ignore stale replay of an already-ended turn.
        return;
      }

      const startedAtMs = parseTimestampMs(event.startedAt);
      const occurredAtMs = this.now();
      // Reuse token if same active turn is already open; otherwise start a fresh turn/generation.
      if (!actor.running || (rawTurnId !== null && rawTurnId !== actor.activeTurnToken)) {
        actor.turnEpoch += 1;
        actor.activeTurnToken = rawTurnId ?? this.nextLocalGeneration(actor);
        actor.activeTurnId = deriveTurnId(this.identity.profileKey, actor.sessionId, actor.activeTurnToken);
        actor.activeTurnSeq = actor.lastSeqByTurnId.get(actor.activeTurnId) ?? 0;
        actor.running = true;
        actor.lastTerminalState = null;
        actor.lastTerminalAtMs = 0;
      } else if (startedAtMs !== null && actor.emittedState === "working") {
        // Already working in the same turn; avoid duplicate working emission.
        return;
      }

      const targetState: StageAgentState = actor.pendingPermissions.size > 0 ? "asking" : "working";
      this.emitTurnEvent(actor, targetState, undefined, occurredAtMs);
    });
  }

  public onTurnAfter(event: PaseoAgentTurnAfterEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;

    this.runOrBuffer(serverId, agentId, () => {
      const actor = this.actors.get(actorMapKey(serverId, agentId));
      if (!actor || !actor.directoryConfirmed || !actor.eligible) return;

      const provider = canonicalizeProvider(event.agent?.provider ?? actor.provider);
      if (provider) actor.provider = provider;

      const rawTurnId = typeof event.turnId === "string" && event.turnId.length > 0 ? event.turnId : null;
      if (rawTurnId && actor.tombstonedTurnTokens.has(rawTurnId)) {
        return;
      }

      // If a turnId is provided and doesn't match the currently running turn, ignore stale ending.
      if (
        rawTurnId !== null &&
        actor.running &&
        actor.activeTurnToken !== null &&
        actor.activeTurnToken !== rawTurnId
      ) {
        this.tombstoneTurn(actor, rawTurnId);
        return;
      }

      const turnToken = rawTurnId ?? actor.activeTurnToken ?? this.nextLocalGeneration(actor);
      if (actor.tombstonedTurnTokens.has(turnToken)) {
        return;
      }

      actor.activeTurnToken = turnToken;
      actor.activeTurnId = deriveTurnId(this.identity.profileKey, actor.sessionId, turnToken);

      const kind = typeof event.outcome?.kind === "string" ? event.outcome.kind.toLowerCase() : "";
      let state: StageAgentState;
      let outcome: StageEventOutcome | undefined;

      if (kind === "completed") {
        state = "done";
        outcome = "success";
      } else if (kind === "failed") {
        state = "failed";
        outcome = "failure";
      } else if (kind === "canceled" || kind === "cancelled") {
        // Cancellation MUST map to idle/cancellation, never done!
        state = "idle";
        outcome = "cancellation";
      } else {
        // Ambiguous outcome: omit uncertain outcome and transition to idle only if not actively running.
        state = "idle";
        outcome = undefined;
      }

      const occurredAtMs = this.now();
      this.emitTurnEvent(actor, state, outcome, occurredAtMs);

      this.tombstoneTurn(actor, turnToken);
      actor.running = false;
      actor.activeTurnToken = null;
      actor.pendingPermissions.clear();
      if (state === "done" || state === "failed") {
        actor.lastTerminalState = state;
        actor.lastTerminalAtMs = occurredAtMs;
      } else {
        actor.lastTerminalState = null;
        actor.lastTerminalAtMs = 0;
      }
    });
  }

  public onPermissionAfter(event: PaseoAgentPermissionAfterEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;

    this.runOrBuffer(serverId, agentId, () => {
      const actor = this.actors.get(actorMapKey(serverId, agentId));
      if (!actor || !actor.directoryConfirmed || !actor.eligible) return;

      const permId = typeof event.requestId === "string" && event.requestId.length > 0
        ? event.requestId
        : null;
      if (permId !== null) {
        actor.pendingPermissions.delete(permId);
      }

      // MUST stay `asking` while ANY other permission ID remains pending!
      if (actor.pendingPermissions.size > 0) {
        if (actor.emittedState !== "asking") {
          this.emitTurnEvent(actor, "asking", undefined, this.now());
        }
        return;
      }

      // Return to `working` ONLY when pendingPermissions is empty AND active/running confirmed.
      if (actor.running) {
        if (actor.emittedState !== "working") {
          this.emitTurnEvent(actor, "working", undefined, this.now());
        }
      }
    });
  }

  public onCloseAfter(event: PaseoAgentCloseAfterEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;

    this.runOrBuffer(serverId, agentId, () => {
      const actor = this.actors.get(actorMapKey(serverId, agentId));
      if (!actor || !actor.directoryConfirmed || !actor.eligible) return;

      const rawTurnId = typeof event.turnId === "string" && event.turnId.length > 0 ? event.turnId : null;
      // Suppress stale close targeting an already-tombstoned or non-current turn after resume.
      if (rawTurnId !== null) {
        if (actor.tombstonedTurnTokens.has(rawTurnId)) return;
        if (actor.running && actor.activeTurnToken !== null && actor.activeTurnToken !== rawTurnId) {
          return;
        }
      } else if (actor.turnEpoch > 0 && actor.lastCloseTurnEpoch === actor.turnEpoch && !actor.running) {
        return;
      }

      actor.lastCloseTurnEpoch = actor.turnEpoch;
      const wasActive = actor.running || actor.pendingPermissions.size > 0;
      actor.running = false;
      actor.pendingPermissions.clear();
      if (actor.activeTurnToken) {
        this.tombstoneTurn(actor, actor.activeTurnToken);
        actor.activeTurnToken = null;
      }

      if (this.isWithinTerminalLinger(actor)) {
        return;
      }
      if (wasActive || actor.emittedState === "working" || actor.emittedState === "asking") {
        this.emitLifecycleIdle(actor, this.now());
      }
    });
  }

  public onArchiveAfter(event: PaseoAgentArchiveAfterEvent): void {
    const serverId = this.normalizeServerId(event.agent?.serverId);
    const agentId = event.agent?.id;
    if (!agentId) return;

    const key = actorMapKey(serverId, agentId);
    this.bufferedHooks.delete(key);
    const actor = this.actors.get(key);
    if (!actor) return;

    const wasActive = actor.running || actor.pendingPermissions.size > 0;
    actor.eligible = false;
    actor.running = false;
    actor.pendingPermissions.clear();
    if (actor.activeTurnToken) {
      this.tombstoneTurn(actor, actor.activeTurnToken);
      actor.activeTurnToken = null;
    }

    if (this.isWithinTerminalLinger(actor)) {
      return;
    }
    if (wasActive || actor.emittedState === "working" || actor.emittedState === "asking") {
      this.emitLifecycleIdle(actor, this.now());
    }
  }

  /**
   * Emits 60s keepalive heartbeats ONLY for confirmed live working/asking actors
   * when the directory stream is confirmed connected.
   */
  public emitHeartbeats(): void {
    if (!this.streamLive || !this.isStreamLive()) {
      return;
    }
    const nowMs = this.now();
    for (const actor of this.actors.values()) {
      if (!actor.directoryConfirmed || !actor.eligible) continue;
      const effectiveState: StageAgentState | null = actor.pendingPermissions.size > 0
        ? "asking"
        : actor.running
          ? "working"
          : null;
      if (!effectiveState) continue;
      if (nowMs - actor.lastEmittedAtMs >= HEARTBEAT_INTERVAL_MS) {
        this.emitTurnEvent(actor, effectiveState, undefined, nowMs);
      }
    }
  }

  /**
   * Build live working/asking payloads for all confirmed eligible actors after a lease
   * re-registration or overflow recovery without emitting directly into the queue.
   * Never replays settled done/failed celebrations.
   */
  public buildResnapshotEvents(): StageEventPayload[] {
    if (!this.streamLive || !this.isStreamLive()) {
      return [];
    }
    const nowMs = this.now();
    const events: StageEventPayload[] = [];
    for (const actor of this.actors.values()) {
      if (!actor.directoryConfirmed || !actor.eligible) continue;
      const state: StageAgentState | null = actor.pendingPermissions.size > 0
        ? "asking"
        : actor.running
          ? "working"
          : null;
      if (!state) continue;
      const payload = this.buildTurnEventPayload(actor, state, undefined, nowMs);
      if (payload) {
        events.push(payload);
      }
    }
    return events;
  }

  private applyDirectoryEntry(entry: SanitizedAgentEntry, isSnapshot: boolean): void {
    const actor = this.ensureActor(entry.serverId, entry.agentId);
    const wasEligible = actor.directoryConfirmed && actor.eligible;
    const eligible = !entry.internal &&
      !entry.archived &&
      !entry.background &&
      this.isWorkspaceVisible(entry.serverId, entry.workspaceId);

    actor.workspaceId = entry.workspaceId;
    actor.provider = entry.provider;
    actor.providerSessionId = entry.providerSessionId;
    actor.parentAgentId = entry.parentAgentId;
    actor.parentServerId = entry.parentServerId;
    actor.directoryConfirmed = true;
    actor.eligible = eligible;

    if (entry.lastSettledTurnId) {
      this.tombstoneTurn(actor, entry.lastSettledTurnId);
    }

    if (!eligible) {
      this.bufferedHooks.delete(actor.key);
      if (wasActiveOrDisplayed(actor) && wasEligible && !this.isWithinTerminalLinger(actor)) {
        this.emitLifecycleIdle(actor, this.now());
      }
      actor.running = false;
      actor.pendingPermissions.clear();
      actor.activeTurnToken = null;
      return;
    }

    // Reconcile pending permission set exactly.
    actor.pendingPermissions = new Set(entry.pendingPermissionIds);

    const isRunning = entry.status === "running" || entry.activeTurnId !== null;
    if (isRunning) {
      const turnToken = entry.activeTurnId ?? actor.activeTurnToken ?? this.nextLocalGeneration(actor);
      if (!actor.tombstonedTurnTokens.has(turnToken)) {
        if (!actor.running || (entry.activeTurnId !== null && entry.activeTurnId !== actor.activeTurnToken)) {
          actor.turnEpoch += 1;
          actor.activeTurnToken = turnToken;
          actor.activeTurnId = deriveTurnId(this.identity.profileKey, actor.sessionId, turnToken);
          actor.activeTurnSeq = actor.lastSeqByTurnId.get(actor.activeTurnId) ?? 0;
        }
        actor.running = true;
        actor.lastTerminalState = null;
        actor.lastTerminalAtMs = 0;
      }
    } else if (!isSnapshot || entry.status === "idle" || entry.status === "closed") {
      // Directory confirms actor is no longer running.
      actor.running = false;
    }

    // Flush any short hook pairs buffered while waiting for positive directory membership.
    this.flushBufferedHooks(actor.key);

    // Emit reconciled live state (NEVER replay settled done/failed from directory snapshots).
    if (actor.pendingPermissions.size > 0) {
      if (actor.emittedState !== "asking") {
        this.emitTurnEvent(actor, "asking", undefined, this.now());
      }
    } else if (actor.running) {
      if (actor.emittedState !== "working") {
        this.emitTurnEvent(actor, "working", undefined, this.now());
      }
    } else if (
      (actor.emittedState === "working" || actor.emittedState === "asking") &&
      !this.isWithinTerminalLinger(actor)
    ) {
      this.emitLifecycleIdle(actor, this.now());
    }
  }

  private clearRemovedActor(actor: ActorState): void {
    const wasActive = actor.running || actor.pendingPermissions.size > 0;
    actor.running = false;
    actor.pendingPermissions.clear();
    actor.activeTurnToken = null;
    if (!actor.directoryConfirmed || !actor.eligible) return;
    if (this.isWithinTerminalLinger(actor)) return;
    if (wasActive || actor.emittedState === "working" || actor.emittedState === "asking") {
      this.emitLifecycleIdle(actor, this.now());
    }
  }

  private ensureActor(serverId: string, agentId: string): ActorState {
    const key = actorMapKey(serverId, agentId);
    let actor = this.actors.get(key);
    if (!actor) {
      actor = {
        key,
        serverId,
        agentId,
        sessionId: deriveSessionId(this.identity.profileKey, this.identity.instanceId, serverId, agentId),
        workspaceId: null,
        provider: null,
        providerSessionId: null,
        parentAgentId: null,
        parentServerId: null,
        directoryConfirmed: false,
        eligible: false,
        running: false,
        activeTurnToken: null,
        activeTurnId: null,
        activeTurnSeq: 0,
        localGenerationCounter: 0,
        lifecycleOrdinal: 0,
        turnEpoch: 0,
        pendingPermissions: new Set<string>(),
        tombstonedTurnTokens: new Set<string>(),
        tombstoneOrder: [],
        lastSeqByTurnId: new Map<string, number>(),
        turnIdSeqOrder: [],
        emittedState: null,
        lastEmittedAtMs: 0,
        lastTerminalState: null,
        lastTerminalAtMs: 0,
        lastCloseTurnEpoch: 0,
      };
      this.actors.set(key, actor);
    }
    return actor;
  }

  private runOrBuffer(serverId: string, agentId: string, apply: () => void): void {
    const key = actorMapKey(serverId, agentId);
    const actor = this.actors.get(key);
    if (actor && actor.directoryConfirmed) {
      if (actor.eligible) {
        apply();
      }
      return;
    }

    // Drop unknown scope promptly once snapshot is loaded and buffer TTL would just delay;
    // still briefly buffer newly created actors whose directory upsert races the first hook.
    this.pruneBufferedHooks(false);
    let queue = this.bufferedHooks.get(key);
    if (!queue) {
      if (this.bufferedHooks.size >= MAX_BUFFERED_ACTORS) {
        return;
      }
      queue = [];
      this.bufferedHooks.set(key, queue);
    }
    if (queue.length >= MAX_BUFFERED_HOOKS_PER_ACTOR) {
      queue.shift();
    }
    queue.push({ receivedAtMs: this.now(), apply });
  }

  private flushBufferedHooks(key: string): void {
    const queue = this.bufferedHooks.get(key);
    if (!queue) return;
    this.bufferedHooks.delete(key);
    const nowMs = this.now();
    for (const item of queue) {
      if (nowMs - item.receivedAtMs <= HOOK_BUFFER_TTL_MS) {
        item.apply();
      }
    }
  }

  private pruneBufferedHooks(dropUnconfirmedAfterSnapshot: boolean): void {
    const nowMs = this.now();
    for (const [key, queue] of this.bufferedHooks) {
      const fresh = queue.filter((item) => nowMs - item.receivedAtMs <= HOOK_BUFFER_TTL_MS);
      if (fresh.length === 0) {
        this.bufferedHooks.delete(key);
        continue;
      }
      if (dropUnconfirmedAfterSnapshot && this.isSnapshotLoaded()) {
        const actor = this.actors.get(key);
        if (!actor || !actor.directoryConfirmed || !actor.eligible) {
          this.bufferedHooks.delete(key);
          continue;
        }
      }
      this.bufferedHooks.set(key, fresh);
    }
  }

  private nextLocalGeneration(actor: ActorState): string {
    actor.localGenerationCounter += 1;
    return `gen:${actor.localGenerationCounter}`;
  }

  private tombstoneTurn(actor: ActorState, token: string): void {
    if (actor.tombstonedTurnTokens.has(token)) return;
    actor.tombstonedTurnTokens.add(token);
    actor.tombstoneOrder.push(token);
    while (actor.tombstoneOrder.length > MAX_TOMBSTONES_PER_ACTOR) {
      const oldest = actor.tombstoneOrder.shift();
      if (oldest !== undefined) {
        actor.tombstonedTurnTokens.delete(oldest);
      }
    }
  }

  private isWithinTerminalLinger(actor: ActorState): boolean {
    if (!actor.lastTerminalState || actor.lastTerminalAtMs <= 0) return false;
    const elapsed = this.now() - actor.lastTerminalAtMs;
    const ttl = actor.lastTerminalState === "failed" ? FAILED_LINGER_MS : DONE_LINGER_MS;
    return elapsed >= 0 && elapsed < ttl;
  }

  private buildTurnEventPayload(
    actor: ActorState,
    state: StageAgentState,
    outcome: StageEventOutcome | undefined,
    occurredAtMs: number,
  ): StageEventPayload | null {
    const connectionId = this.getConnectionId();
    if (!connectionId) return null;

    if (!actor.activeTurnToken) {
      actor.activeTurnToken = this.nextLocalGeneration(actor);
    }
    if (!actor.activeTurnId) {
      actor.activeTurnId = deriveTurnId(this.identity.profileKey, actor.sessionId, actor.activeTurnToken);
    }
    const prevWireSeq = actor.lastSeqByTurnId.get(actor.activeTurnId) ?? 0;
    const seq = Math.max(actor.activeTurnSeq, prevWireSeq) + 1;
    actor.activeTurnSeq = seq;
    this.recordWireTurnSeq(actor, actor.activeTurnId, seq);
    const transition = outcome ? `${state}:${outcome}` : state;
    const eventId = deriveEventId(
      this.identity.profileKey,
      actor.sessionId,
      actor.activeTurnId,
      transition,
      seq,
    );

    const payload: StageEventPayload = {
      v: 2,
      type: "agent.status",
      source: "paseo",
      harness: "paseo",
      connection_id: connectionId,
      session_id: actor.sessionId,
      turn_id: actor.activeTurnId,
      seq,
      event_id: eventId,
      occurred_at_ms: occurredAtMs,
      state,
    };
    if (outcome !== undefined) {
      payload.outcome = outcome;
    }
    if (actor.provider !== null) {
      payload.adapter_provider = actor.provider;
    }

    actor.emittedState = state;
    actor.lastEmittedAtMs = occurredAtMs;
    return payload;
  }

  private recordWireTurnSeq(actor: ActorState, turnId: string, seq: number): void {
    if (!actor.lastSeqByTurnId.has(turnId)) {
      actor.turnIdSeqOrder.push(turnId);
    }
    actor.lastSeqByTurnId.set(turnId, seq);
    while (actor.turnIdSeqOrder.length > MAX_SEQ_HISTORY_PER_ACTOR) {
      const oldest = actor.turnIdSeqOrder.shift();
      if (oldest !== undefined) {
        actor.lastSeqByTurnId.delete(oldest);
      }
    }
  }

  private emitTurnEvent(
    actor: ActorState,
    state: StageAgentState,
    outcome: StageEventOutcome | undefined,
    occurredAtMs: number,
  ): void {
    const payload = this.buildTurnEventPayload(actor, state, outcome, occurredAtMs);
    if (payload) {
      this.onEmit(payload);
    }
  }

  private emitLifecycleIdle(actor: ActorState, occurredAtMs: number): void {
    const connectionId = this.getConnectionId();
    if (!connectionId) return;

    actor.lifecycleOrdinal += 1;
    const syntheticTurnId = actor.activeTurnId ?? deriveTurnId(this.identity.profileKey, actor.sessionId, `lifecycle:${actor.lifecycleOrdinal}`);
    const eventId = deriveEventId(
      this.identity.profileKey,
      actor.sessionId,
      syntheticTurnId,
      "idle:close",
      actor.lifecycleOrdinal,
    );

    const payload: StageEventPayload = {
      v: 2,
      type: "agent.status",
      source: "paseo",
      harness: "paseo",
      connection_id: connectionId,
      session_id: actor.sessionId,
      event_id: eventId,
      occurred_at_ms: occurredAtMs,
      state: "idle",
    };
    if (actor.provider !== null) {
      payload.adapter_provider = actor.provider;
    }

    actor.emittedState = "idle";
    actor.lastEmittedAtMs = occurredAtMs;
    this.onEmit(payload);
  }

  private normalizeServerId(raw: string | null | undefined): string {
    return typeof raw === "string" && raw.length > 0 ? raw : DEFAULT_SERVER_ID;
  }
}

function wasActiveOrDisplayed(actor: ActorState): boolean {
  return actor.running ||
    actor.pendingPermissions.size > 0 ||
    actor.emittedState === "working" ||
    actor.emittedState === "asking";
}
