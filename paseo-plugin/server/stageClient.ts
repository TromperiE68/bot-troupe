import {
  closeSync,
  fstatSync,
  lstatSync,
  openSync,
  readFileSync,
  constants as fsConstants,
} from "node:fs";
import http from "node:http";
import { EventQueue, type QueuedEvent } from "./queue.ts";
import type {
  AdapterClaim,
  ProfileIdentity,
  RegisterRequest,
  RegisterResponse,
  ReleaseRequest,
  ReleaseResponse,
  RenewRequest,
  RenewResponse,
  StageEventPayload,
  StageEventResponse,
} from "./types.ts";

const LOOPBACK_HOST = "127.0.0.1";
const TOKEN_ALPHABET_RE = /^[0-9a-fA-F_-]+$/;
const DEFAULT_REQUEST_TIMEOUT_MS = 800;
const DEFAULT_RENEW_INTERVAL_MS = 10_000;
const BACKOFF_BASE_MS = 250;
const BACKOFF_MAX_MS = 5_000;
const OFFLINE_IDLE_MS = 30_000;
const MAX_NETWORK_RETRIES = 4;
const MAX_RESPONSE_BYTES = 64 * 1024;
const MAX_DIAG_OVERLAP_ITEMS = 8;

const KNOWN_DIAG_PROVIDERS = new Set([
  "claude-code",
  "codex",
  "opencode",
  "cursor",
  "gemini-cli",
  "deepseek-harness",
  "antigravity",
]);
const KNOWN_DIAG_OVERLAP_ACTIONS = new Set([
  "certified_overlap_active",
  "suppress_paseo_unverified_overlap",
  "allow_paseo_no_standalone_hook",
]);
const KNOWN_DIAG_REASONS = new Set([
  "provider_certified",
  "standalone_hook_installed_and_provider_unverified",
  "standalone_hook_status_unknown_and_provider_unverified",
  "standalone_hook_not_installed",
  "unverified_overlap_deferred_to_standalone",
  "standalone_turn_latched",
]);
const KNOWN_DIAG_CONFLICT_ERRORS = new Set([
  "unsupported_adapter",
  "missing_connection_id",
  "writer_conflict",
  "session_owner_conflict",
  "lease_expired",
  "lease_revoked",
]);
const KNOWN_DIAG_STATES = new Set(["working", "asking", "done", "failed", "idle"]);

function safeDiagEnum(value: unknown, allowlist: ReadonlySet<string>): string {
  return typeof value === "string" && allowlist.has(value) ? value : "unknown";
}

function safeDiagInt(value: unknown): string {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0
    ? String(value)
    : "unknown";
}

function formatOverlapDiagnosticsSummary(raw: unknown): string {
  if (!Array.isArray(raw) || raw.length === 0) {
    return "";
  }
  const items: string[] = [];
  let invalidCount = 0;
  for (const entry of raw) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      invalidCount += 1;
      continue;
    }
    const rec = entry as Record<string, unknown>;
    if (items.length < MAX_DIAG_OVERLAP_ITEMS) {
      const provider = safeDiagEnum(rec.provider, KNOWN_DIAG_PROVIDERS);
      const action = safeDiagEnum(rec.action, KNOWN_DIAG_OVERLAP_ACTIONS);
      items.push(`${provider}:${action}`);
    }
  }
  const parts = [`overlap_count=${raw.length}`];
  if (invalidCount > 0) {
    parts.push(`overlap_invalid=${invalidCount}`);
  }
  if (items.length > 0) {
    parts.push(`overlap=${items.join(",")}`);
  }
  return ` ${parts.join(" ")}`;
}

export interface StageClientStats {
  sent: number;
  accepted: number;
  rejectedAcceptedFalse: number;
  retried: number;
  discarded4xx: number;
  overflowDrops: number;
  resnapshots: number;
  authReloads: number;
  writerConflicts: number;
  sessionOwnerConflicts: number;
  leaseRevoked: number;
  leaseExpired: number;
  tokenRejected: number;
  redirectBlocked: number;
  offlineEvents: number;
}

export interface StageClientOptions {
  port: number;
  tokenPath: string;
  identity: ProfileIdentity;
  writerNonce: string;
  getActiveSessionIds: () => string[];
  getClaims: (matchingKey: string) => AdapterClaim[];
  /** Pull-based resnapshot source for bounded cursor-based recovery. */
  getResnapshotEvents: () => StageEventPayload[];
  onLeaseRevoked?: () => void;
  /** Optional safe diagnostic logger (never receives tokens, IDs, paths, or payloads). */
  onDiagnostic?: (message: string) => void;
  requestTimeoutMs?: number;
  renewIntervalMs?: number;
  backoffBaseMs?: number;
  backoffMaxMs?: number;
  offlineIdleMs?: number;
  random?: () => number;
}

interface HttpResult {
  status: number;
  bodyText: string;
  json: Record<string, unknown> | null;
  tokenUsed?: string;
}

/**
 * Validates and reads the Stage bearer token file.
 * Strictly requires: regular file (NO symlink), single link, owned by current UID,
 * private permissions (mode & 0o077 === 0), size 1..512, valid token alphabet.
 * Never includes token bytes or file contents in errors or logs.
 */
export function readValidatedToken(tokenPath: string): { ok: true; token: string } | { ok: false; reason: string } {
  if (!tokenPath || typeof tokenPath !== "string") {
    return { ok: false, reason: "invalid_path" };
  }
  let lst;
  try {
    lst = lstatSync(tokenPath);
  } catch {
    return { ok: false, reason: "unreadable" };
  }
  if (!lst.isFile()) {
    // Rejects symlinks, directories, FIFOs, sockets, devices.
    return { ok: false, reason: "not_regular_file" };
  }
  const myUid = typeof process.getuid === "function" ? process.getuid() : null;
  if (myUid !== null && lst.uid !== myUid) {
    return { ok: false, reason: "wrong_owner" };
  }
  if ((lst.mode & 0o077) !== 0) {
    return { ok: false, reason: "insecure_permissions" };
  }

  let fd: number;
  try {
    const flags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0) | (fsConstants.O_NONBLOCK ?? 0);
    fd = openSync(tokenPath, flags);
  } catch {
    return { ok: false, reason: "open_failed" };
  }

  try {
    const st = fstatSync(fd);
    if (!st.isFile() || st.nlink !== 1) {
      return { ok: false, reason: "not_regular_file" };
    }
    if (myUid !== null && st.uid !== myUid) {
      return { ok: false, reason: "wrong_owner" };
    }
    if ((st.mode & 0o077) !== 0) {
      return { ok: false, reason: "insecure_permissions" };
    }
    if (st.size <= 0 || st.size > 512) {
      return { ok: false, reason: "invalid_size" };
    }
    const raw = readFileSync(fd, "utf8");
    const trimmed = raw.trim();
    if (trimmed.length < 32 || trimmed.length > 256) {
      return { ok: false, reason: "invalid_format" };
    }
    if (!TOKEN_ALPHABET_RE.test(trimmed)) {
      return { ok: false, reason: "invalid_format" };
    }
    return { ok: true, token: trimmed };
  } catch {
    return { ok: false, reason: "read_failed" };
  } finally {
    closeSync(fd);
  }
}

/**
 * Loopback-only HTTP adapter client for Bot Troupe Stage.
 * Manages register/renew/release leases, bounded per-actor FIFO + global cap,
 * coalescing of redundant `working` events, 401 token reload, and 409 error differentiation.
 */
export class StageClient {
  private readonly port: number;
  private readonly tokenPath: string;
  private readonly identity: ProfileIdentity;
  private readonly writerNonce: string;
  private readonly getActiveSessionIds: () => string[];
  private readonly getClaims: (matchingKey: string) => AdapterClaim[];
  private readonly getResnapshotEvents: () => StageEventPayload[];
  private readonly onLeaseRevoked?: () => void;
  private readonly onDiagnostic?: (message: string) => void;
  private readonly requestTimeoutMs: number;
  private readonly defaultRenewIntervalMs: number;
  private readonly backoffBaseMs: number;
  private readonly backoffMaxMs: number;
  private readonly offlineIdleMs: number;
  private readonly random: () => number;

  private readonly stats: StageClientStats = {
    sent: 0,
    accepted: 0,
    rejectedAcceptedFalse: 0,
    retried: 0,
    discarded4xx: 0,
    overflowDrops: 0,
    resnapshots: 0,
    authReloads: 0,
    writerConflicts: 0,
    sessionOwnerConflicts: 0,
    leaseRevoked: 0,
    leaseExpired: 0,
    tokenRejected: 0,
    redirectBlocked: 0,
    offlineEvents: 0,
  };

  private cachedToken: string | null = null;
  private connectionId: string | null = null;
  private matchingKey: string | null = null;
  private serverEpoch: string | null = null;
  private renewIntervalMs: number;
  private leaseState: "idle" | "registered" | "conflict" | "revoked" | "stopped" = "idle";
  private stopped = false;
  private lifecycleEpoch = 0;

  private readonly queue = new EventQueue();

  private renewTimer: ReturnType<typeof setInterval> | null = null;
  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private flushInFlight = false;
  private registerPromise: Promise<boolean> | null = null;
  private backoffAttempt = 0;
  private needsResnapshotAfterFlush = false;
  private recoveryEvents: StageEventPayload[] | null = null;
  private recoveryCursor = 0;
  private pendingOfflineRegisterResnapshot = false;

  constructor(options: StageClientOptions) {
    this.port = options.port;
    this.tokenPath = options.tokenPath;
    this.identity = options.identity;
    this.writerNonce = options.writerNonce;
    this.getActiveSessionIds = options.getActiveSessionIds;
    this.getClaims = options.getClaims;
    this.getResnapshotEvents = options.getResnapshotEvents;
    this.onLeaseRevoked = options.onLeaseRevoked;
    this.onDiagnostic = options.onDiagnostic;
    this.requestTimeoutMs = options.requestTimeoutMs ?? DEFAULT_REQUEST_TIMEOUT_MS;
    this.defaultRenewIntervalMs = options.renewIntervalMs ?? DEFAULT_RENEW_INTERVAL_MS;
    this.renewIntervalMs = this.defaultRenewIntervalMs;
    this.backoffBaseMs = options.backoffBaseMs ?? BACKOFF_BASE_MS;
    this.backoffMaxMs = options.backoffMaxMs ?? BACKOFF_MAX_MS;
    this.offlineIdleMs = options.offlineIdleMs ?? OFFLINE_IDLE_MS;
    this.random = options.random ?? Math.random;
  }

  public getConnectionId(): string | null {
    return !this.stopped && this.leaseState === "registered" ? this.connectionId : null;
  }

  public getMatchingKey(): string | null {
    return this.matchingKey;
  }

  public getServerEpoch(): string | null {
    return this.serverEpoch;
  }

  public getLeaseState(): "idle" | "registered" | "conflict" | "revoked" | "stopped" {
    return this.leaseState;
  }

  public getStats(): StageClientStats {
    return { ...this.stats };
  }

  public getQueuedCount(): number {
    return this.queue.size();
  }

  public async start(): Promise<boolean> {
    if (this.stopped || this.leaseState === "stopped" || this.leaseState === "revoked" || this.leaseState === "conflict") {
      return false;
    }
    return this.register(false);
  }

  public async register(isRenewalAfterExpiry: boolean): Promise<boolean> {
    if (this.stopped || this.leaseState === "stopped" || this.leaseState === "revoked") {
      return false;
    }
    if (this.registerPromise) {
      return this.registerPromise;
    }
    const promise = this.doRegister(isRenewalAfterExpiry).finally(() => {
      if (this.registerPromise === promise) {
        this.registerPromise = null;
      }
    });
    this.registerPromise = promise;
    return promise;
  }

  public async renewOnce(): Promise<boolean> {
    if (this.stopped || this.leaseState !== "registered" || !this.connectionId) {
      return false;
    }
    const epoch = this.lifecycleEpoch;
    const body: RenewRequest = {
      v: 1,
      source: "paseo",
      instance_id: this.identity.instanceId,
      connection_id: this.connectionId,
      writer_nonce: this.writerNonce,
      active_session_ids: this.getActiveSessionIds(),
      claims: this.matchingKey ? this.getClaims(this.matchingKey) : [],
    };
    const res = await this.postWithAuthRetry("/adapters/renew", body, false);
    if (this.stopped || this.lifecycleEpoch !== epoch) {
      return false;
    }
    if (!res) {
      this.stats.offlineEvents += 1;
      return false;
    }
    if (res.status === 200 && res.json && res.json.ok === true) {
      const typed = res.json as unknown as RenewResponse;
      if (typeof typed.lease_duration_ms === "number" && typed.lease_duration_ms > 0) {
        this.backoffAttempt = 0;
      }
      const diagSummary = formatOverlapDiagnosticsSummary(typed.overlap_diagnostics);
      this.onDiagnostic?.(
        `renew ok=true generation=${safeDiagInt(typed.generation)} dropped=${safeDiagInt(typed.reconciled_dropped)}${diagSummary}`,
      );
      return true;
    }
    if (res.status === 409) {
      this.onDiagnostic?.(`renew conflict=${safeDiagEnum(res.json?.error, KNOWN_DIAG_CONFLICT_ERRORS)}`);
      this.handle409(res.json);
      return false;
    }
    this.onDiagnostic?.(`renew failed status=${safeDiagInt(res.status)}`);
    return false;
  }

  public enqueue(payload: StageEventPayload): void {
    if (this.stopped || this.leaseState === "stopped" || this.leaseState === "revoked" || this.leaseState === "conflict") {
      return;
    }
    const { overflowDrops } = this.queue.enqueue(payload);
    if (overflowDrops > 0) {
      this.stats.overflowDrops += overflowDrops;
      this.needsResnapshotAfterFlush = true;
    }
    this.scheduleFlush();
  }

  public async flush(): Promise<void> {
    if (this.flushInFlight) return;
    if (this.stopped || this.leaseState === "stopped" || this.leaseState === "revoked" || this.leaseState === "conflict") {
      return;
    }
    const epoch = this.lifecycleEpoch;
    this.flushInFlight = true;
    let triggerResnapshot = false;
    try {
      while (this.queue.hasPending()) {
        if (this.stopped || this.lifecycleEpoch !== epoch || this.leaseState === "stopped" || this.leaseState === "revoked" || this.leaseState === "conflict") {
          break;
        }
        if (this.leaseState !== "registered" || !this.connectionId) {
          const ok = await this.register(false);
          if (this.stopped || this.lifecycleEpoch !== epoch) {
            break;
          }
          if (!ok) {
            this.scheduleRetry(this.computeBackoffMs(true));
            break;
          }
        }

        const item = this.queue.takeNext();
        if (!item) break;

        // Ensure stale events from an expired lease are dropped, never relabeled.
        if (item.payload.connection_id !== this.connectionId) {
          this.queue.completeInFlight(item);
          continue;
        }

        const result = await this.sendEventOnce(item, epoch);
        if (this.stopped || this.lifecycleEpoch !== epoch) {
          this.queue.completeInFlight(item);
          break;
        }

        if (result === "done") {
          this.queue.completeInFlight(item);
          this.backoffAttempt = 0;
        } else if (result === "retry_same_id") {
          item.networkRetries += 1;
          this.stats.retried += 1;
          if (item.networkRetries > MAX_NETWORK_RETRIES) {
            this.queue.completeInFlight(item);
            this.needsResnapshotAfterFlush = true;
            this.scheduleRetry(this.computeBackoffMs(true));
          } else {
            this.queue.requeueInFlightForRetry(item);
            this.scheduleRetry(this.computeBackoffMs(false));
          }
          break;
        } else if (result === "retry_auth") {
          this.queue.requeueInFlightForRetry(item);
          this.scheduleRetry(this.computeBackoffMs(false));
          break;
        } else {
          this.queue.completeInFlight(item);
          break;
        }
      }

      if (
        this.needsResnapshotAfterFlush &&
        this.queue.isEmpty() &&
        !this.stopped &&
        this.lifecycleEpoch === epoch &&
        this.leaseState === "registered"
      ) {
        this.needsResnapshotAfterFlush = false;
        this.stats.resnapshots += 1;
        triggerResnapshot = true;
      }
    } finally {
      this.flushInFlight = false;
    }

    // Clear flushInFlight BEFORE starting recovery so batched recovery events
    // are scheduled and flushed without requiring another external trigger.
    if (triggerResnapshot && !this.stopped && this.lifecycleEpoch === epoch && this.leaseState === "registered") {
      this.startResnapshotRecovery();
    } else if (
      this.recoveryEvents !== null &&
      !this.stopped &&
      this.lifecycleEpoch === epoch &&
      this.leaseState === "registered" &&
      this.retryTimer === null
    ) {
      this.drainRecoveryBatch();
    }
    if (
      !this.stopped &&
      !this.flushInFlight &&
      this.retryTimer === null &&
      this.leaseState === "registered" &&
      this.queue.hasPending()
    ) {
      this.scheduleFlush();
    }
  }

  private startResnapshotRecovery(): void {
    // Replace any active recovery cursor cleanly instead of stacking duplicate snapshots.
    const snapshot = this.getResnapshotEvents();
    this.recoveryEvents = snapshot.length > 0 ? snapshot : null;
    this.recoveryCursor = 0;
    this.drainRecoveryBatch();
  }

  private drainRecoveryBatch(): void {
    if (!this.recoveryEvents || this.stopped || this.leaseState !== "registered") {
      return;
    }
    let slots = this.queue.availableGlobalCapacity();
    while (slots > 0 && this.recoveryCursor < this.recoveryEvents.length) {
      const event = this.recoveryEvents[this.recoveryCursor];
      this.recoveryCursor += 1;
      if (!event) continue;
      // Enqueue directly on EventQueue so recovery batches NEVER trigger recursive overflow resnapshots.
      this.queue.enqueue(event);
      slots -= 1;
    }
    if (this.recoveryCursor >= this.recoveryEvents.length) {
      this.recoveryEvents = null;
      this.recoveryCursor = 0;
    }
  }

  public async shutdown(): Promise<void> {
    if (this.stopped || this.leaseState === "stopped") return;
    const prevConn = this.connectionId;
    const wasRegistered = this.leaseState === "registered" && prevConn !== null;
    const releaseToken = this.cachedToken;
    this.stopped = true;
    this.lifecycleEpoch += 1;
    this.leaseState = "stopped";
    this.stopTimers();
    this.recoveryEvents = null;
    this.recoveryCursor = 0;
    this.needsResnapshotAfterFlush = false;
    this.queue.clear();
    this.connectionId = null;
    this.matchingKey = null;
    this.cachedToken = null;

    if (wasRegistered && prevConn) {
      await this.sendBestEffortRelease(prevConn, releaseToken);
    }
  }

  private async sendBestEffortRelease(connectionId: string, tokenOverride: string | null): Promise<void> {
    let token = tokenOverride;
    if (!token) {
      const read = readValidatedToken(this.tokenPath);
      if (!read.ok) return;
      token = read.token;
    }
    const body: ReleaseRequest = {
      v: 1,
      source: "paseo",
      instance_id: this.identity.instanceId,
      connection_id: connectionId,
      writer_nonce: this.writerNonce,
    };
    const res = await this.rawLoopbackPost("/adapters/release", body, token);
    if (res && res.status === 200) {
      const _typed = res.json as unknown as ReleaseResponse | null;
      this.onDiagnostic?.(`release ok=true cleared=${safeDiagInt(_typed?.cleared_sessions)}`);
    } else {
      this.onDiagnostic?.(`release status=${res ? safeDiagInt(res.status) : "offline"}`);
    }
  }

  private async doRegister(isRenewalAfterExpiry: boolean): Promise<boolean> {
    if (this.stopped || this.leaseState === "stopped" || this.leaseState === "revoked") {
      return false;
    }
    const epoch = this.lifecycleEpoch;
    const tokenHint = this.cachedToken;
    const body: RegisterRequest = {
      v: 1,
      source: "paseo",
      instance_id: this.identity.instanceId,
      writer_nonce: this.writerNonce,
      capabilities: ["directory_v1", "hooks_v1"],
    };
    const res = await this.postWithAuthRetry("/adapters/register", body, false);

    // If shutdown() (or a newer lease epoch) happened while register was in flight:
    // never resurrect state or timers, and immediately release any late connection_id.
    if (this.stopped || this.lifecycleEpoch !== epoch) {
      if (res && res.status === 200 && res.json && res.json.ok === true) {
        const lateConnId = res.json.connection_id;
        if (typeof lateConnId === "string" && lateConnId.length > 0) {
          void this.sendBestEffortRelease(lateConnId, res.tokenUsed ?? tokenHint).catch(() => {});
        }
      }
      return false;
    }

    if (!res) {
      this.stats.offlineEvents += 1;
      this.pendingOfflineRegisterResnapshot = this.pendingOfflineRegisterResnapshot || isRenewalAfterExpiry;
      this.scheduleRetry(this.offlineIdleMs);
      return false;
    }
    if (res.status === 409) {
      const errCode = typeof res.json?.error === "string" ? res.json.error : "";
      if (errCode === "writer_conflict") {
        this.lifecycleEpoch += 1;
        this.stats.writerConflicts += 1;
        this.leaseState = "conflict";
        this.stopTimers();
        return false;
      }
      if (errCode === "lease_revoked") {
        this.lifecycleEpoch += 1;
        this.stats.leaseRevoked += 1;
        this.leaseState = "revoked";
        this.stopTimers();
        this.onLeaseRevoked?.();
        return false;
      }
      return false;
    }
    if (res.status === 429 || res.status >= 500) {
      this.scheduleRetry(this.computeBackoffMs(false));
      return false;
    }
    if (res.status !== 200 || !res.json || res.json.ok !== true) {
      return false;
    }

    const typed = res.json as unknown as RegisterResponse;
    if (typeof typed.connection_id !== "string" || typed.connection_id.length === 0) {
      return false;
    }

    this.connectionId = typed.connection_id;
    this.matchingKey = typeof typed.matching_key === "string" && typed.matching_key.length > 0
      ? typed.matching_key
      : null;
    this.serverEpoch = typeof typed.server_epoch === "string" ? typed.server_epoch : null;
    this.renewIntervalMs = typeof typed.renew_interval_ms === "number" && typed.renew_interval_ms >= 1000
      ? typed.renew_interval_ms
      : this.defaultRenewIntervalMs;
    this.leaseState = "registered";
    this.backoffAttempt = 0;
    this.onDiagnostic?.(
      `register ok=true generation=${safeDiagInt(typed.generation)} renew_interval_ms=${safeDiagInt(this.renewIntervalMs)}`,
    );
    this.startRenewTimer();

    const shouldResnapshot = isRenewalAfterExpiry || this.pendingOfflineRegisterResnapshot;
    this.pendingOfflineRegisterResnapshot = false;
    if (shouldResnapshot) {
      this.stats.resnapshots += 1;
      this.startResnapshotRecovery();
      if (this.queue.hasPending() && !this.flushInFlight && this.retryTimer === null) {
        this.scheduleFlush();
      }
    }
    return true;
  }

  private async sendEventOnce(
    item: QueuedEvent,
    epoch: number,
  ): Promise<"done" | "retry_same_id" | "retry_auth" | "stop_for_lease"> {
    this.stats.sent += 1;
    const res = await this.postWithAuthRetry("/event", item.payload, item.authReloaded);
    if (this.stopped || this.lifecycleEpoch !== epoch) {
      return "stop_for_lease";
    }
    if (!res) {
      this.stats.offlineEvents += 1;
      return "retry_same_id";
    }
    if (res.status === 200) {
      const parsed = res.json as unknown as StageEventResponse | null;
      if (parsed && parsed.accepted === false) {
        this.stats.rejectedAcceptedFalse += 1;
        this.onDiagnostic?.(
          `event state=${safeDiagEnum(item.payload.state, KNOWN_DIAG_STATES)} accepted=false reason=${safeDiagEnum(parsed.reason, KNOWN_DIAG_REASONS)}`,
        );
      } else {
        this.stats.accepted += 1;
        this.onDiagnostic?.(
          `event state=${safeDiagEnum(item.payload.state, KNOWN_DIAG_STATES)}${item.payload.outcome ? ` outcome=${item.payload.outcome}` : ""} accepted=true`,
        );
      }
      return "done";
    }
    if (res.status === 401) {
      // Token reload already attempted inside postWithAuthRetry.
      item.authReloaded = true;
      return "retry_auth";
    }
    if (res.status === 409) {
      const code = typeof res.json?.error === "string" ? res.json.error : "";
      if (code === "session_owner_conflict") {
        // Drop ONLY this single conflicting event; keep the lease and other actors' queues intact.
        this.stats.sessionOwnerConflicts += 1;
        return "done";
      }
      this.handle409(res.json);
      return "stop_for_lease";
    }
    if (res.status === 429 || res.status >= 500) {
      return "retry_same_id";
    }
    if (res.status >= 300 && res.status < 400) {
      this.stats.redirectBlocked += 1;
      return "done";
    }
    if (res.status >= 400 && res.status < 500) {
      this.stats.discarded4xx += 1;
      return "done";
    }
    return "done";
  }

  private handle409(json: Record<string, unknown> | null): void {
    if (this.stopped) return;
    const code = typeof json?.error === "string" ? json.error : "";
    if (code === "writer_conflict") {
      this.lifecycleEpoch += 1;
      this.stats.writerConflicts += 1;
      this.leaseState = "conflict";
      this.stopTimers();
      this.recoveryEvents = null;
      this.recoveryCursor = 0;
      this.needsResnapshotAfterFlush = false;
      this.queue.clear();
      return;
    }
    if (code === "lease_revoked") {
      this.lifecycleEpoch += 1;
      this.stats.leaseRevoked += 1;
      this.leaseState = "revoked";
      this.connectionId = null;
      this.stopTimers();
      this.recoveryEvents = null;
      this.recoveryCursor = 0;
      this.needsResnapshotAfterFlush = false;
      this.queue.clear();
      this.onLeaseRevoked?.();
      return;
    }
    if (code === "session_owner_conflict") {
      this.stats.sessionOwnerConflicts += 1;
      return;
    }
    if (code === "lease_expired" || code === "missing_connection_id") {
      // Drop stale queued events (never relabel!), clear connection_id,
      // re-register ONLY own expired lease, and trigger resnapshot.
      this.lifecycleEpoch += 1;
      this.stats.leaseExpired += 1;
      this.connectionId = null;
      this.leaseState = "idle";
      this.stopRenewTimer();
      this.recoveryEvents = null;
      this.recoveryCursor = 0;
      this.needsResnapshotAfterFlush = false;
      this.queue.clear();
      void this.register(true).catch(() => {});
      return;
    }
    // Unknown 409 code: discard without tearing down the lease or triggering a re-register loop.
    this.stats.discarded4xx += 1;
  }

  private async postWithAuthRetry(
    path: string,
    payload: unknown,
    alreadyReloaded: boolean,
  ): Promise<HttpResult | null> {
    let token = this.cachedToken;
    if (!token) {
      const read = readValidatedToken(this.tokenPath);
      if (!read.ok) {
        this.stats.tokenRejected += 1;
        return null;
      }
      token = read.token;
      if (!this.stopped) {
        this.cachedToken = token;
      }
    }

    const first = await this.rawLoopbackPost(path, payload, token);
    if (!first) return null;
    first.tokenUsed = token;
    if (first.status >= 300 && first.status < 400) {
      this.stats.redirectBlocked += 1;
      return first;
    }
    if (first.status !== 401 || alreadyReloaded || this.stopped) {
      return first;
    }

    // On 401, re-read token file ONCE. Retry immediately only if token changed.
    this.stats.authReloads += 1;
    const reloaded = readValidatedToken(this.tokenPath);
    if (!reloaded.ok) {
      this.stats.tokenRejected += 1;
      if (!this.stopped) {
        this.cachedToken = null;
      }
      return first;
    }
    if (reloaded.token === token) {
      return first;
    }
    if (!this.stopped) {
      this.cachedToken = reloaded.token;
    }
    const second = await this.rawLoopbackPost(path, payload, reloaded.token);
    if (second) {
      second.tokenUsed = reloaded.token;
    }
    return second;
  }

  private rawLoopbackPost(path: string, payload: unknown, token: string): Promise<HttpResult | null> {
    return new Promise((resolve) => {
      const bodyBuffer = Buffer.from(JSON.stringify(payload), "utf8");
      let settled = false;
      const done = (val: HttpResult | null): void => {
        if (!settled) {
          settled = true;
          resolve(val);
        }
      };

      const req = http.request(
        {
          hostname: LOOPBACK_HOST,
          port: this.port,
          path,
          method: "POST",
          headers: {
            "Host": `${LOOPBACK_HOST}:${this.port}`,
            "Content-Type": "application/json",
            "Content-Length": String(bodyBuffer.byteLength),
            "Authorization": `Bearer ${token}`,
            "Connection": "close",
          },
          timeout: this.requestTimeoutMs,
          agent: false,
        },
        (res) => {
          const chunks: Buffer[] = [];
          let totalBytes = 0;
          res.on("data", (chunk: Buffer) => {
            totalBytes += chunk.byteLength;
            if (totalBytes <= MAX_RESPONSE_BYTES) {
              chunks.push(chunk);
            }
          });
          res.on("end", () => {
            const bodyText = Buffer.concat(chunks).toString("utf8");
            let json: Record<string, unknown> | null = null;
            if (bodyText.length > 0) {
              try {
                const parsed: unknown = JSON.parse(bodyText);
                if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
                  json = parsed as Record<string, unknown>;
                }
              } catch {
                json = null;
              }
            }
            done({
              status: res.statusCode ?? 0,
              bodyText,
              json,
            });
          });
          res.on("error", () => done(null));
        },
      );

      req.on("timeout", () => {
        req.destroy();
        done(null);
      });
      req.on("error", () => done(null));
      req.write(bodyBuffer);
      req.end();
    });
  }

  private scheduleFlush(): void {
    if (this.stopped || this.flushInFlight || this.retryTimer !== null) return;
    queueMicrotask(() => {
      if (
        !this.stopped &&
        !this.flushInFlight &&
        this.retryTimer === null &&
        this.queue.hasPending()
      ) {
        void this.flush().catch(() => {});
      }
    });
  }

  private scheduleRetry(delayMs: number): void {
    if (
      this.stopped ||
      this.retryTimer !== null ||
      this.leaseState === "stopped" ||
      this.leaseState === "revoked" ||
      this.leaseState === "conflict"
    ) {
      return;
    }
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;
      if (
        this.stopped ||
        this.leaseState === "stopped" ||
        this.leaseState === "revoked" ||
        this.leaseState === "conflict"
      ) {
        return;
      }
      if (this.queue.hasPending()) {
        void this.flush().catch(() => {});
      } else if (this.leaseState === "idle") {
        void this.register(true).catch(() => {});
      }
    }, delayMs);
    if (typeof this.retryTimer.unref === "function") {
      this.retryTimer.unref();
    }
  }

  private computeBackoffMs(offline: boolean): number {
    if (offline) {
      return this.offlineIdleMs;
    }
    const exp = Math.min(this.backoffMaxMs, this.backoffBaseMs * Math.pow(2, this.backoffAttempt));
    this.backoffAttempt = Math.min(this.backoffAttempt + 1, 10);
    const jitter = 0.75 + this.random() * 0.5;
    return Math.min(this.backoffMaxMs, Math.max(10, Math.floor(exp * jitter)));
  }

  private startRenewTimer(): void {
    if (this.stopped || this.leaseState !== "registered") return;
    this.stopRenewTimer();
    this.renewTimer = setInterval(() => {
      if (this.stopped || this.leaseState !== "registered") return;
      void this.renewOnce().catch(() => {});
    }, this.renewIntervalMs);
    if (typeof this.renewTimer.unref === "function") {
      this.renewTimer.unref();
    }
  }

  private stopRenewTimer(): void {
    if (this.renewTimer !== null) {
      clearInterval(this.renewTimer);
      this.renewTimer = null;
    }
  }

  private stopTimers(): void {
    this.stopRenewTimer();
    if (this.retryTimer !== null) {
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
    }
  }
}
