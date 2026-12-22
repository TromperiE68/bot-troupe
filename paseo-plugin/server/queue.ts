import type { StageEventPayload } from "./types.ts";

export interface QueuedEvent {
  payload: StageEventPayload;
  networkRetries: number;
  authReloaded: boolean;
}

export interface EventQueueOptions {
  maxPerActor?: number;
  maxGlobal?: number;
}

export interface EnqueueResult {
  overflowDrops: number;
}

const DEFAULT_MAX_PER_ACTOR = 32;
const DEFAULT_MAX_GLOBAL = 256;

/**
 * Isolated per-actor FIFO event queue with global cap, redundant `working` coalescing,
 * priority dequeue for `asking`/terminal events, and strict separation of the currently
 * in-flight item (and retry-parked item) from the evictable pending queues.
 *
 * Because the in-flight item is removed from pending queues on `takeNext()`, overflow
 * eviction can never drop the head being sent, and `completeInFlight(item)` only clears
 * that exact object reference without silently shifting a neighbor.
 */
export class EventQueue {
  private readonly maxPerActor: number;
  private readonly maxGlobal: number;
  private readonly perActorQueues = new Map<string, QueuedEvent[]>();
  private readonly rrOrder: string[] = [];
  private totalPending = 0;
  private inFlight: QueuedEvent | null = null;
  private retrySlot: QueuedEvent | null = null;

  constructor(options?: EventQueueOptions) {
    this.maxPerActor = options?.maxPerActor ?? DEFAULT_MAX_PER_ACTOR;
    this.maxGlobal = options?.maxGlobal ?? DEFAULT_MAX_GLOBAL;
  }

  /** Total count of pending, retry-parked, and in-flight events. */
  public size(): number {
    return this.totalPending + (this.retrySlot ? 1 : 0) + (this.inFlight ? 1 : 0);
  }

  /** Pending events awaiting dispatch (excluding in-flight). */
  public pendingCount(): number {
    return this.totalPending + (this.retrySlot ? 1 : 0);
  }

  public isEmpty(): boolean {
    return this.size() === 0;
  }

  public hasPending(): boolean {
    return this.pendingCount() > 0;
  }

  public getInFlight(): QueuedEvent | null {
    return this.inFlight;
  }

  /** Remaining evictable-free slots available before hitting `maxGlobal`. */
  public availableGlobalCapacity(): number {
    return Math.max(0, this.maxGlobal - this.totalPending);
  }

  public enqueue(payload: StageEventPayload): EnqueueResult {
    let overflowDrops = 0;
    const actorKey = payload.session_id;
    const existing = this.perActorQueues.get(actorKey);

    // Coalesce ONLY redundant consecutive pending `working` events for the same actor.
    if (payload.state === "working" && existing && existing.length > 0) {
      const tail = existing[existing.length - 1];
      if (tail && tail.payload.state === "working" && tail.payload.turn_id === payload.turn_id) {
        existing[existing.length - 1] = { payload, networkRetries: 0, authReloaded: false };
        return { overflowDrops };
      }
    }

    // Enforce per-actor cap on evictable pending items only (never touching inFlight/retrySlot).
    if (existing && existing.length >= this.maxPerActor) {
      const dropIdx = existing.findIndex((item) => item.payload.state === "working");
      if (dropIdx >= 0) {
        existing.splice(dropIdx, 1);
      } else {
        existing.shift();
      }
      this.totalPending -= 1;
      overflowDrops += 1;
      if (existing.length === 0) {
        this.perActorQueues.delete(actorKey);
        const rrIdx = this.rrOrder.indexOf(actorKey);
        if (rrIdx >= 0) this.rrOrder.splice(rrIdx, 1);
      }
    }

    // Enforce global cap across all pending queues only.
    while (this.totalPending >= this.maxGlobal) {
      if (!this.evictOneForOverflow()) break;
      overflowDrops += 1;
    }

    // Re-resolve target queue AFTER eviction so we never append to a detached array.
    let target = this.perActorQueues.get(actorKey);
    if (!target) {
      target = [];
      this.perActorQueues.set(actorKey, target);
      this.rrOrder.push(actorKey);
    }

    target.push({ payload, networkRetries: 0, authReloaded: false });
    this.totalPending += 1;
    return { overflowDrops };
  }

  /**
   * Dequeue the next item to send and park it in `inFlight` (outside all pending queues).
   * Returns `null` if another item is already in flight or nothing is pending.
   */
  public takeNext(): QueuedEvent | null {
    if (this.inFlight !== null) {
      return null;
    }

    if (this.retrySlot !== null) {
      const item = this.retrySlot;
      this.retrySlot = null;
      this.inFlight = item;
      return item;
    }

    // Priority pass: find any actor whose head is terminal or `asking`.
    for (const key of this.rrOrder) {
      const q = this.perActorQueues.get(key);
      const head = q?.[0];
      if (head && head.payload.state !== "working") {
        const item = this.shiftActor(key);
        if (item) {
          this.inFlight = item;
          return item;
        }
      }
    }

    // Normal round-robin pass.
    for (const key of this.rrOrder) {
      const q = this.perActorQueues.get(key);
      const head = q?.[0];
      if (head) {
        const item = this.shiftActor(key);
        if (item) {
          this.inFlight = item;
          return item;
        }
      }
    }

    return null;
  }

  /**
   * Confirm completion (or permanent discard) of the exact in-flight item reference.
   * Never shifts or affects any queued neighbor.
   */
  public completeInFlight(item: QueuedEvent): boolean {
    if (this.inFlight !== item) {
      return false;
    }
    this.inFlight = null;
    return true;
  }

  /**
   * Park the exact in-flight item for retry preserving its original `event_id` and
   * retry counters, without displacing or dropping any queued neighbor.
   */
  public requeueInFlightForRetry(item: QueuedEvent): boolean {
    if (this.inFlight !== item) {
      return false;
    }
    this.inFlight = null;
    this.retrySlot = item;
    return true;
  }

  public clear(): void {
    this.perActorQueues.clear();
    this.rrOrder.length = 0;
    this.totalPending = 0;
    this.inFlight = null;
    this.retrySlot = null;
  }

  private shiftActor(actorKey: string): QueuedEvent | null {
    const q = this.perActorQueues.get(actorKey);
    if (!q || q.length === 0) return null;
    const item = q.shift() ?? null;
    if (item !== null) {
      this.totalPending -= 1;
    }
    const idx = this.rrOrder.indexOf(actorKey);
    if (idx >= 0) {
      this.rrOrder.splice(idx, 1);
    }
    if (q.length === 0) {
      this.perActorQueues.delete(actorKey);
    } else {
      this.rrOrder.push(actorKey);
    }
    return item;
  }

  private evictOneForOverflow(): boolean {
    // First try to evict the oldest pending `working` event across queues.
    for (const key of this.rrOrder) {
      const q = this.perActorQueues.get(key);
      if (!q) continue;
      const idx = q.findIndex((item) => item.payload.state === "working");
      if (idx >= 0) {
        q.splice(idx, 1);
        this.totalPending -= 1;
        if (q.length === 0) {
          this.perActorQueues.delete(key);
          const rrIdx = this.rrOrder.indexOf(key);
          if (rrIdx >= 0) this.rrOrder.splice(rrIdx, 1);
        }
        return true;
      }
    }
    // Otherwise drop the oldest pending item from the longest queue.
    let longestKey: string | null = null;
    let longestLen = 0;
    for (const [k, q] of this.perActorQueues) {
      if (q.length > longestLen) {
        longestLen = q.length;
        longestKey = k;
      }
    }
    if (!longestKey) return false;
    return this.shiftActor(longestKey) !== null;
  }
}
