import Darwin
import Foundation
import SQLite3

// MARK: - Structured Orca Worker Models (Pure Core, Privacy-Minimal)

/// Represents one currently running Orca structured worker attributed to its reliable dispatching Bot.
/// Never carries prompt text, task specs, results, model names, or worktree paths.
public struct OrcaStructuredWorkerRecord: Equatable, Sendable {
    public let dispatchId: String
    /// Canonical Orca Bot slug (e.g. `"alpha"`), strictly validated via `BotIdNormalizer` and `BotRegistry`.
    public let botId: String
    /// Stable session identifier (`assignee_orca_session_id` when available, else `"worker:<dispatchId>"`).
    /// Aligning with `assignee_orca_session_id` allows `WindowTrackerCore.activeOrcaSessionIds`
    /// to fold nested coding-tool hooks running inside the worker without duplicating the underlying tool.
    public let sessionId: String
    /// Most recent observed activity timestamp in epoch milliseconds.
    public let occurredAtMs: Int64

    public init(
        dispatchId: String,
        botId: String,
        sessionId: String,
        occurredAtMs: Int64
    ) {
        self.dispatchId = dispatchId
        self.botId = botId
        self.sessionId = sessionId
        self.occurredAtMs = occurredAtMs
    }
}

/// Terminal classification for a previously active structured worker that left the running set.
public enum OrcaStructuredWorkerTerminalOutcome: String, Equatable, Sendable {
    /// Worker completed cleanly (`succeeded` / `completed`) -> triggers normal Bot post-task linger if last task.
    case succeeded
    /// Worker ended in failure (`failed`) -> triggers brief error indicator + linger if last task.
    case failed
    /// Worker was stopped, abandoned, went resting/idle waiting for input, expired its lease, or Orca exited -> immediate clean exit.
    case cancelledOrStopped
}

/// Snapshot returned by one read-only poll of local Orca orchestration metadata.
public struct OrcaStructuredWorkerPollResult: Equatable, Sendable {
    public let activeWorkers: [OrcaStructuredWorkerRecord]
    public let terminalOutcomesByDispatchId: [String: OrcaStructuredWorkerTerminalOutcome]
    public let transientReadError: Bool

    public init(
        activeWorkers: [OrcaStructuredWorkerRecord] = [],
        terminalOutcomesByDispatchId: [String: OrcaStructuredWorkerTerminalOutcome] = [:],
        transientReadError: Bool = false
    ) {
        self.activeWorkers = activeWorkers
        self.terminalOutcomesByDispatchId = terminalOutcomesByDispatchId
        self.transientReadError = transientReadError
    }
}

// MARK: - Poll Eligibility Gate, Epoch Fencing & Coalescing Coordinator

/// Thread-safe pure Core coordinator governing structured-worker background polling:
/// - Stops background reads whenever Stage is disabled, paused, stopping, or Orca is explicitly disconnected/uninstalled.
/// - Fences in-flight background polls with a monotonic `epoch` so stale results completing after
///   disconnect/pause/disable/stop are strictly rejected before touching `SessionStore`.
/// - Coalesces unchanged active-worker polls to eliminate unnecessary main-thread snapshot rebuilds
///   while preserving periodic TTL renewal (default every 30s) and immediate dispatch on enter/change/exit.
public final class OrcaStructuredWorkerPollGate: @unchecked Sendable {
    public static let defaultTTLRenewalIntervalMs: Int64 = 30_000

    public struct EligibilityUpdate: Equatable, Sendable {
        public let allowed: Bool
        public let transitionedToAllowed: Bool
        public let shouldClearDerived: Bool
        public let epoch: UInt64
    }

    public struct BackgroundPollTicket: Equatable, Sendable {
        public let epoch: UInt64
        public let previousDispatchIds: Set<String>
    }

    private struct WorkerIdentityKey: Equatable {
        let dispatchId: String
        let botId: String
        let sessionId: String
    }

    private let lock = NSLock()
    private let ttlRenewalIntervalMs: Int64

    private var isAllowed: Bool = false
    private var epoch: UInt64 = 0
    private var trackedDispatchIds: Set<String> = []
    private var lastDispatchedSignature: [WorkerIdentityKey] = []
    private var lastMainDispatchWallMs: Int64 = 0
    private var readAttemptCounter: Int = 0

    public init(ttlRenewalIntervalMs: Int64 = OrcaStructuredWorkerPollGate.defaultTTLRenewalIntervalMs) {
        self.ttlRenewalIntervalMs = max(1_000, ttlRenewalIntervalMs)
    }

    public var currentEpoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    public var pollingAllowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAllowed
    }

    /// Number of background polls actually admitted (0 while paused/disabled/disconnected).
    public var readAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return readAttemptCounter
    }

    /// Recomputes polling eligibility from current Stage/Orca lifecycle state.
    /// Any transition to disallowed bumps `epoch` (fencing in-flight polls) and signals cleanup of derived sessions.
    @discardableResult
    public func updateEligibility(
        isStarted: Bool,
        enabled: Bool,
        paused: Bool,
        orcaExplicitlyDisconnected: Bool
    ) -> EligibilityUpdate {
        lock.lock()
        defer { lock.unlock() }

        let nextAllowed = isStarted && enabled && !paused && !orcaExplicitlyDisconnected
        let wasAllowed = isAllowed
        isAllowed = nextAllowed

        if !nextAllowed {
            let hadTracked = !trackedDispatchIds.isEmpty || !lastDispatchedSignature.isEmpty
            if wasAllowed || hadTracked {
                epoch &+= 1
            }
            trackedDispatchIds.removeAll()
            lastDispatchedSignature.removeAll()
            lastMainDispatchWallMs = 0
            return EligibilityUpdate(
                allowed: false,
                transitionedToAllowed: false,
                shouldClearDerived: wasAllowed || hadTracked,
                epoch: epoch
            )
        }

        if !wasAllowed {
            epoch &+= 1
            lastMainDispatchWallMs = 0
            return EligibilityUpdate(
                allowed: true,
                transitionedToAllowed: true,
                shouldClearDerived: false,
                epoch: epoch
            )
        }

        return EligibilityUpdate(
            allowed: true,
            transitionedToAllowed: false,
            shouldClearDerived: false,
            epoch: epoch
        )
    }

    /// Resets tracked/coalesced state and unconditionally bumps `epoch` during a full Stage reset,
    /// fencing any pre-reset in-flight background polls while immediately recomputing eligibility.
    /// Does NOT bypass `orcaExplicitlyDisconnected`: if Orca was explicitly disconnected/uninstalled,
    /// polling remains disallowed with zero background reads.
    @discardableResult
    public func resetAndSyncEligibility(
        isStarted: Bool,
        enabled: Bool,
        paused: Bool,
        orcaExplicitlyDisconnected: Bool
    ) -> EligibilityUpdate {
        lock.lock()
        defer { lock.unlock() }

        let nextAllowed = isStarted && enabled && !paused && !orcaExplicitlyDisconnected
        let hadState = isAllowed || !trackedDispatchIds.isEmpty || !lastDispatchedSignature.isEmpty
        isAllowed = nextAllowed
        epoch &+= 1
        trackedDispatchIds.removeAll()
        lastDispatchedSignature.removeAll()
        lastMainDispatchWallMs = 0

        return EligibilityUpdate(
            allowed: nextAllowed,
            transitionedToAllowed: nextAllowed,
            shouldClearDerived: !nextAllowed && hadState,
            epoch: epoch
        )
    }

    /// Attempts to begin a background poll. Returns `nil` (performing zero DB reads) when disallowed.
    public func beginBackgroundPoll() -> BackgroundPollTicket? {
        lock.lock()
        defer { lock.unlock() }
        guard isAllowed else { return nil }
        readAttemptCounter += 1
        return BackgroundPollTicket(epoch: epoch, previousDispatchIds: trackedDispatchIds)
    }

    /// Evaluates a completed background poll result under `capturedEpoch`.
    /// Returns `true` ONLY if the caller should dispatch reconciliation to the main thread.
    /// - Strictly rejects stale results if `capturedEpoch != epoch` or polling was disallowed while in-flight.
    /// - Coalesces unchanged active-worker polls between `ttlRenewalIntervalMs` ticks to avoid main-thread churn.
    public func commitBackgroundPoll(
        capturedEpoch: UInt64,
        result: OrcaStructuredWorkerPollResult,
        nowWallMs: Int64
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard isAllowed, capturedEpoch == epoch else {
            return false
        }
        if result.transientReadError {
            return false
        }

        let nextIds = Set(result.activeWorkers.map(\.dispatchId))
        let prevIds = trackedDispatchIds
        trackedDispatchIds = nextIds

        let nextSig = result.activeWorkers.map {
            WorkerIdentityKey(dispatchId: $0.dispatchId, botId: $0.botId, sessionId: $0.sessionId)
        }
        let stateChanged = (nextSig != lastDispatchedSignature)
            || !result.terminalOutcomesByDispatchId.isEmpty
            || (!prevIds.isEmpty && nextIds.isEmpty)

        if stateChanged {
            lastDispatchedSignature = nextSig
            lastMainDispatchWallMs = nowWallMs
            return true
        }

        // No change: skip main-thread dispatch unless an active worker needs periodic TTL renewal.
        if !nextSig.isEmpty && (nowWallMs - lastMainDispatchWallMs >= ttlRenewalIntervalMs) {
            lastMainDispatchWallMs = nowWallMs
            return true
        }

        return false
    }

    /// Clears tracked state when Orca process is no longer running (only if `capturedEpoch` still matches).
    /// Returns cancelled outcomes if any derived workers were previously tracked.
    public func handleOrcaNotRunning(capturedEpoch: UInt64) -> [String: OrcaStructuredWorkerTerminalOutcome]? {
        lock.lock()
        defer { lock.unlock() }

        guard isAllowed, capturedEpoch == epoch else { return nil }
        guard !trackedDispatchIds.isEmpty || !lastDispatchedSignature.isEmpty else { return nil }
        let cancelled = Dictionary(
            uniqueKeysWithValues: trackedDispatchIds.map { ($0, OrcaStructuredWorkerTerminalOutcome.cancelledOrStopped) }
        )
        trackedDispatchIds.removeAll()
        lastDispatchedSignature.removeAll()
        lastMainDispatchWallMs = 0
        return cancelled
    }

    /// Final fence checked on the main thread right before applying a reconciled snapshot.
    public func shouldApplyOnMainThread(capturedEpoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAllowed && capturedEpoch == epoch
    }
}

// MARK: - Read-Only Local Orca Orchestration Observer

/// Fail-closed, strictly read-only SQLite3 reader for Orca's local structured worker metadata
/// (`orchestration.db` + `agent-session-domain.db`).
///
/// Privacy & safety invariants:
/// - Validates parent directory, primary `.db`, and existing `-wal`/`-shm` sidecars (regular non-symlink,
///   owner `getuid()`, non-group/world-writable `(st_mode & 0o022) == 0`).
/// - Never creates `-shm`/`-wal` in Orca's data directory and never uses `immutable=1` to ignore live WAL:
///   if a `.db` header declares WAL mode (bytes 18/19 == 2) while `-shm` is absent, fails closed without opening.
/// - Opens with `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI`, verifies `PRAGMA query_only = ON` succeeds and reads back `1`.
/// - Selects ONLY structural lifecycle columns and `json_extract` metadata (`launchDirectory`, `lease.claimStatus`,
///   `lease.leaseDeadlineAt`, `lastTurn.state`); NEVER reads task specs, prompts, replies, titles, errors, or chat models.
/// - Works generically for any Orca Bot count (`0..N`) and degrades silently to empty when Orca is absent.
public final class OrcaStructuredWorkerReader: @unchecked Sendable {
    /// Grace window past `leaseDeadlineAt` before treating an unrenewed live lease as dead/stale (15s).
    public static let defaultLeaseGraceMs: Int64 = 15_000
    /// Fallback freshness cap when a live session row has `leaseDeadlineAt == NULL` (180s = working TTL).
    public static let defaultMissingLeaseFreshnessMs: Int64 = 180_000
    /// Freshness window for a brand-new dispatch whose `agent_session_records` row has not flushed yet (20s).
    public static let defaultColdDispatchFreshnessMs: Int64 = 20_000
    /// Bounded TTL for coordinator session -> Bot slug cache (60s; positive hits also re-verify `bot.json`).
    public static let defaultCoordinatorCacheTTLMs: Int64 = 60_000
    /// Maximum depth when walking nested `creator_dispatch_id` chains to find the root dispatching Bot.
    private static let maxCreatorChainDepth: Int = 8

    public let orcaDataDir: URL
    public let botsDir: URL
    public let leaseGraceMs: Int64
    public let missingLeaseFreshnessMs: Int64
    public let coldDispatchFreshnessMs: Int64
    public let coordinatorCacheTTLMs: Int64

    private struct CachedCoordinatorEntry {
        let botSlug: String?
        let botJsonURL: URL?
        let cachedAtMs: Int64
    }

    private let cacheLock = NSLock()
    /// Bounded TTL cache: coordinator session ID -> resolved canonical Bot slug (or `nil` for non-Bot coordinators).
    private var coordinatorBotCache: [String: CachedCoordinatorEntry] = [:]

    public static func defaultOrcaDataDir(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("orca", isDirectory: true)
    }

    public static func defaultBotsDir(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent(".orca", isDirectory: true)
            .appendingPathComponent("bots", isDirectory: true)
    }

    public init(
        orcaDataDir: URL = OrcaStructuredWorkerReader.defaultOrcaDataDir(),
        botsDir: URL = OrcaStructuredWorkerReader.defaultBotsDir(),
        leaseGraceMs: Int64 = OrcaStructuredWorkerReader.defaultLeaseGraceMs,
        missingLeaseFreshnessMs: Int64 = OrcaStructuredWorkerReader.defaultMissingLeaseFreshnessMs,
        coldDispatchFreshnessMs: Int64 = OrcaStructuredWorkerReader.defaultColdDispatchFreshnessMs,
        coordinatorCacheTTLMs: Int64 = OrcaStructuredWorkerReader.defaultCoordinatorCacheTTLMs
    ) {
        self.orcaDataDir = orcaDataDir
        self.botsDir = botsDir
        self.leaseGraceMs = max(0, leaseGraceMs)
        self.missingLeaseFreshnessMs = max(0, missingLeaseFreshnessMs)
        self.coldDispatchFreshnessMs = max(0, coldDispatchFreshnessMs)
        self.coordinatorCacheTTLMs = max(1_000, coordinatorCacheTTLMs)
    }

    public func clearCoordinatorCache() {
        cacheLock.lock()
        coordinatorBotCache.removeAll()
        cacheLock.unlock()
    }

    /// Polls local Orca orchestration metadata read-only and returns all genuinely running structured workers
    /// attributed to valid Orca Bots, plus terminal outcomes for any `previouslyTrackedDispatchIds` that ended.
    public func poll(
        previouslyTrackedDispatchIds: Set<String> = [],
        nowWallMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> OrcaStructuredWorkerPollResult {
        let orchURL = orcaDataDir.appendingPathComponent("orchestration.db", isDirectory: false)
        let asdURL = orcaDataDir.appendingPathComponent("agent-session-domain.db", isDirectory: false)

        guard Self.isTrustedDirectory(orcaDataDir),
              Self.isSafeReadOnlyDatabaseSet(at: orchURL),
              Self.isSafeReadOnlyDatabaseSet(at: asdURL) else {
            return OrcaStructuredWorkerPollResult(
                activeWorkers: [],
                terminalOutcomesByDispatchId: Dictionary(
                    uniqueKeysWithValues: previouslyTrackedDispatchIds.map { ($0, .cancelledOrStopped) }
                ),
                transientReadError: false
            )
        }

        let orchOpen = Self.openReadOnlyDatabase(at: orchURL)
        guard case .success(let orchDB) = orchOpen else {
            let busy = (orchOpen == .busy)
            return OrcaStructuredWorkerPollResult(
                activeWorkers: [],
                terminalOutcomesByDispatchId: [:],
                transientReadError: busy
            )
        }
        defer { sqlite3_close(orchDB) }

        let asdOpen = Self.openReadOnlyDatabase(at: asdURL)
        guard case .success(let asdDB) = asdOpen else {
            let busy = (asdOpen == .busy)
            return OrcaStructuredWorkerPollResult(
                activeWorkers: [],
                terminalOutcomesByDispatchId: [:],
                transientReadError: busy
            )
        }
        defer { sqlite3_close(asdDB) }

        let rawCandidatesResult = readCandidateDispatches(from: orchDB)
        guard case .success(let rawCandidates) = rawCandidatesResult else {
            let isBusy: Bool
            if case .busy = rawCandidatesResult {
                isBusy = true
            } else {
                isBusy = false
            }
            return OrcaStructuredWorkerPollResult(
                activeWorkers: [],
                terminalOutcomesByDispatchId: [:],
                transientReadError: isBusy
            )
        }

        var activeWorkers: [OrcaStructuredWorkerRecord] = []
        var activeDispatchIds = Set<String>()

        for row in rawCandidates {
            // Strict orchestration-side active predicate:
            // Excludes completed/failed/stopped/abandoned/settled/resting/gone historical rows.
            guard row.dispatchStatus == "dispatched",
                  row.completedAt == nil,
                  row.workerState == "ready",
                  row.workerStage == "input_accepted",
                  row.presence == "working",
                  row.dockSettlement == nil,
                  (row.dockState == nil || row.dockState == "ready") else {
                continue
            }

            // Strict worker session liveness & active-turn check (prevents unclosed idle terminals,
            // waiting-for-input settled workers, or NULL-lease stale rows from staying on stage permanently).
            if let assigneeSession = row.assigneeOrcaSessionId, !assigneeSession.isEmpty {
                switch readWorkerSessionLiveness(sessionId: assigneeSession, from: asdDB) {
                case .busy:
                    return OrcaStructuredWorkerPollResult(activeWorkers: [], terminalOutcomesByDispatchId: [:], transientReadError: true)
                case .found(let liveness):
                    guard liveness.claimStatus == "live",
                          liveness.lastTurnState == "open" else {
                        continue
                    }
                    if let deadline = liveness.leaseDeadlineAtMs {
                        if deadline + leaseGraceMs < nowWallMs {
                            continue
                        }
                    } else {
                        // Missing `leaseDeadlineAt`: fail-closed unless recent dispatch activity is within freshness cap.
                        guard let updatedMs = row.latestActivityMs,
                              nowWallMs - updatedMs <= missingLeaseFreshnessMs else {
                            continue
                        }
                    }
                case .missing:
                    // Brand-new dispatch whose session record has not flushed yet: allow only briefly.
                    guard let updatedMs = row.latestActivityMs,
                          nowWallMs - updatedMs <= coldDispatchFreshnessMs else {
                        continue
                    }
                }
            } else {
                // Dispatches without an assignee session ID must be very fresh to avoid orphaned rows.
                guard let updatedMs = row.latestActivityMs,
                      nowWallMs - updatedMs <= coldDispatchFreshnessMs else {
                    continue
                }
            }

            // Resolve reliable root dispatching Bot (walks nested `creator_dispatch_id` chains safely).
            guard let coordinatorSessionId = resolveRootCoordinatorSessionId(
                for: row,
                in: orchDB
            ) else {
                continue
            }

            guard let botSlug = resolveBotSlug(
                forCoordinatorSessionId: coordinatorSessionId,
                in: asdDB,
                nowWallMs: nowWallMs
            ) else {
                continue
            }

            let sessionId: String = {
                if let assignee = row.assigneeOrcaSessionId,
                   let sanitized = Self.sanitizeSessionToken(assignee) {
                    return sanitized
                }
                return "worker:\(row.dispatchId)"
            }()

            let occurredAtMs = min(nowWallMs, max(1, row.latestActivityMs ?? nowWallMs))
            activeWorkers.append(OrcaStructuredWorkerRecord(
                dispatchId: row.dispatchId,
                botId: botSlug,
                sessionId: sessionId,
                occurredAtMs: occurredAtMs
            ))
            activeDispatchIds.insert(row.dispatchId)
        }

        // Deterministic order for reproducible tests and snapshots.
        activeWorkers.sort { lhs, rhs in
            if lhs.botId != rhs.botId { return lhs.botId < rhs.botId }
            return lhs.dispatchId < rhs.dispatchId
        }

        // Classify terminal outcomes for any previously active dispatches that just left the running set.
        let endedIds = previouslyTrackedDispatchIds.subtracting(activeDispatchIds)
        var terminalOutcomes: [String: OrcaStructuredWorkerTerminalOutcome] = [:]
        if !endedIds.isEmpty {
            for dispatchId in endedIds.sorted() {
                terminalOutcomes[dispatchId] = classifyTerminalOutcome(dispatchId: dispatchId, in: orchDB)
            }
        }

        return OrcaStructuredWorkerPollResult(
            activeWorkers: activeWorkers,
            terminalOutcomesByDispatchId: terminalOutcomes,
            transientReadError: false
        )
    }

    // MARK: - Internal SQL & Resolution Helpers

    private struct CandidateDispatchRow {
        let dispatchId: String
        let dispatchStatus: String
        let completedAt: String?
        let creatorDispatchId: String?
        let creatorOrcaSessionId: String?
        let runCoordinatorOrcaSessionId: String?
        let assigneeOrcaSessionId: String?
        let workerState: String?
        let workerStage: String?
        let presence: String?
        let dockState: String?
        let dockSettlement: String?
        let latestActivityMs: Int64?
    }

    private struct WorkerSessionLiveness {
        let claimStatus: String?
        let leaseDeadlineAtMs: Int64?
        let lastTurnState: String?
    }

    private enum DBOpenResult: Equatable {
        case success(OpaquePointer)
        case busy
        case unavailable

        static func == (lhs: DBOpenResult, rhs: DBOpenResult) -> Bool {
            switch (lhs, rhs) {
            case (.busy, .busy), (.unavailable, .unavailable): return true
            case (.success(let a), .success(let b)): return a == b
            default: return false
            }
        }
    }

    private enum QueryResult<T> {
        case success(T)
        case busy
        case failed
    }

    private enum LivenessLookupResult {
        case found(WorkerSessionLiveness)
        case missing
        case busy
    }

    private static func isTrustedDirectory(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard st.st_uid == getuid() else { return false }
        guard (st.st_mode & 0o022) == 0 else { return false }
        return true
    }

    private static func isTrustedReadableRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        guard st.st_uid == getuid() else { return false }
        guard (st.st_mode & 0o022) == 0 else { return false }
        return true
    }

    /// Validates a SQLite database and its WAL/SHM sidecars before calling `sqlite3_open_v2`:
    /// 1. Primary `.db` must be a trusted regular non-symlink file owned by `getuid()` with `(st_mode & 0o022) == 0`.
    /// 2. Any existing `-wal` or `-shm` sidecar must ALSO pass the same trust checks.
    /// 3. If the `.db` header indicates WAL mode (format bytes 18 or 19 == 2), `-shm` MUST already exist on disk
    ///    so opening with `mode=ro` (without `immutable=1`) reads live online WAL without ever creating a `-shm`
    ///    file inside Orca's data directory.
    public static func isSafeReadOnlyDatabaseSet(at dbURL: URL) -> Bool {
        guard isTrustedReadableRegularFile(dbURL) else { return false }

        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm", isDirectory: false)

        var walStat = stat()
        let walExists = (lstat(walURL.path, &walStat) == 0)
        if walExists {
            guard (walStat.st_mode & S_IFMT) == S_IFREG,
                  walStat.st_uid == getuid(),
                  (walStat.st_mode & 0o022) == 0 else {
                return false
            }
        }

        var shmStat = stat()
        let shmExists = (lstat(shmURL.path, &shmStat) == 0)
        if shmExists {
            guard (shmStat.st_mode & S_IFMT) == S_IFREG,
                  shmStat.st_uid == getuid(),
                  (shmStat.st_mode & 0o022) == 0 else {
                return false
            }
        }

        guard let isWAL = readSQLiteHeaderIsWALMode(at: dbURL) else {
            return false
        }
        if isWAL && !shmExists {
            // Do not open WAL-mode DB without an existing `-shm` sidecar (prevents SQLite from creating `-shm`
            // in Orca's directory while avoiding `immutable=1` which would ignore an active online WAL).
            return false
        }

        return true
    }

    /// Reads the first 20 bytes of a SQLite database strictly read-only (`O_RDONLY | O_NOFOLLOW`)
    /// and reports whether header format bytes 18/19 declare WAL mode (`2`).
    private static func readSQLiteHeaderIsWALMode(at dbURL: URL) -> Bool? {
        let fd = open(dbURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var buf = [UInt8](repeating: 0, count: 20)
        let n = read(fd, &buf, 20)
        if n == 0 {
            // Empty 0-byte file (fail-closed later as empty schema, non-WAL)
            return false
        }
        guard n == 20 else { return nil }
        let magic: [UInt8] = Array("SQLite format 3\0".utf8)
        guard Array(buf[0..<16]) == magic else { return nil }
        return (buf[18] == 2 || buf[19] == 2)
    }

    private static func openReadOnlyDatabase(at url: URL) -> DBOpenResult {
        let encodedPath = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        let uri = "file:\(encodedPath)?mode=ro"
        var db: OpaquePointer? = nil
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(uri, &db, flags, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            return (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) ? .busy : .unavailable
        }
        sqlite3_busy_timeout(handle, 200)

        // Enforce and verify `PRAGMA query_only = ON` fail-closed.
        let pragmaRc = sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)
        guard pragmaRc == SQLITE_OK, verifyQueryOnlyEnabled(handle) else {
            sqlite3_close(handle)
            return (pragmaRc == SQLITE_BUSY || pragmaRc == SQLITE_LOCKED) ? .busy : .unavailable
        }
        return .success(handle)
    }

    private static func verifyQueryOnlyEnabled(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, "PRAGMA query_only;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int(stmt, 0) == 1
    }

    private func readCandidateDispatches(from db: OpaquePointer) -> QueryResult<[CandidateDispatchRow]> {
        let sql = """
            SELECT dc.id,
                   dc.status,
                   dc.completed_at,
                   dc.creator_dispatch_id,
                   dc.creator_orca_session_id,
                   r.coordinator_orca_session_id,
                   dc.assignee_orca_session_id,
                   wd.state,
                   wd.stage,
                   wp.presence,
                   wdf.state,
                   wdf.settlement,
                   wdf.changed_at,
                   wd.updated_at,
                   wp.updated_at,
                   dc.dispatched_at
            FROM dispatch_contexts dc
            LEFT JOIN runs r ON r.id = dc.run_id
            LEFT JOIN worker_dispatches wd ON wd.dispatch_id = dc.id
            LEFT JOIN worker_presence wp ON wp.dispatch_id = dc.id
            LEFT JOIN worker_dock_facts wdf ON wdf.dispatch_id = dc.id
            WHERE dc.status = 'dispatched'
              AND dc.completed_at IS NULL
            """
        var stmt: OpaquePointer? = nil
        let prepRc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRc == SQLITE_OK, let stmt else {
            return (prepRc == SQLITE_BUSY || prepRc == SQLITE_LOCKED) ? .busy : .failed
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [CandidateDispatchRow] = []
        while true {
            let stepRc = sqlite3_step(stmt)
            if stepRc == SQLITE_ROW {
                guard let dispatchId = Self.columnText(stmt, 0),
                      let status = Self.columnText(stmt, 1) else {
                    continue
                }
                let dockChangedMs = Self.columnInt64(stmt, 12)
                let wdUpdatedMs = Self.parseTimestampMs(Self.columnText(stmt, 13))
                let wpUpdatedMs = Self.parseTimestampMs(Self.columnText(stmt, 14))
                let dispatchedMs = Self.parseTimestampMs(Self.columnText(stmt, 15))
                let latestMs = [dockChangedMs, wdUpdatedMs, wpUpdatedMs, dispatchedMs].compactMap { $0 }.max()

                rows.append(CandidateDispatchRow(
                    dispatchId: dispatchId,
                    dispatchStatus: status,
                    completedAt: Self.columnText(stmt, 2),
                    creatorDispatchId: Self.columnText(stmt, 3),
                    creatorOrcaSessionId: Self.columnText(stmt, 4),
                    runCoordinatorOrcaSessionId: Self.columnText(stmt, 5),
                    assigneeOrcaSessionId: Self.columnText(stmt, 6),
                    workerState: Self.columnText(stmt, 7),
                    workerStage: Self.columnText(stmt, 8),
                    presence: Self.columnText(stmt, 9),
                    dockState: Self.columnText(stmt, 10),
                    dockSettlement: Self.columnText(stmt, 11),
                    latestActivityMs: latestMs
                ))
            } else if stepRc == SQLITE_DONE {
                return .success(rows)
            } else if stepRc == SQLITE_BUSY || stepRc == SQLITE_LOCKED {
                return .busy
            } else {
                return .failed
            }
        }
    }

    private func resolveRootCoordinatorSessionId(
        for row: CandidateDispatchRow,
        in orchDB: OpaquePointer
    ) -> String? {
        var currentCreatorDispatchId = row.creatorDispatchId
        var currentCreatorSessionId = row.creatorOrcaSessionId
        var currentRunCoordinatorSessionId = row.runCoordinatorOrcaSessionId
        var visited: Set<String> = [row.dispatchId]

        var depth = 0
        while let parentDispatchId = currentCreatorDispatchId,
              !parentDispatchId.isEmpty,
              depth < Self.maxCreatorChainDepth,
              !visited.contains(parentDispatchId) {
            visited.insert(parentDispatchId)
            depth += 1
            guard let parent = fetchParentDispatchLink(dispatchId: parentDispatchId, in: orchDB) else {
                break
            }
            currentCreatorDispatchId = parent.creatorDispatchId
            if let cs = parent.creatorOrcaSessionId, !cs.isEmpty {
                currentCreatorSessionId = cs
            }
            if let rs = parent.runCoordinatorOrcaSessionId, !rs.isEmpty {
                currentRunCoordinatorSessionId = rs
            }
        }

        if let cs = currentCreatorSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !cs.isEmpty {
            return cs
        }
        if let rs = currentRunCoordinatorSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !rs.isEmpty {
            return rs
        }
        return nil
    }

    private func fetchParentDispatchLink(
        dispatchId: String,
        in db: OpaquePointer
    ) -> (creatorDispatchId: String?, creatorOrcaSessionId: String?, runCoordinatorOrcaSessionId: String?)? {
        let sql = """
            SELECT dc.creator_dispatch_id, dc.creator_orca_session_id, r.coordinator_orca_session_id
            FROM dispatch_contexts dc
            LEFT JOIN runs r ON r.id = dc.run_id
            WHERE dc.id = ?1
            LIMIT 1
            """
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, dispatchId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (
            creatorDispatchId: Self.columnText(stmt, 0),
            creatorOrcaSessionId: Self.columnText(stmt, 1),
            runCoordinatorOrcaSessionId: Self.columnText(stmt, 2)
        )
    }

    private func readWorkerSessionLiveness(
        sessionId: String,
        from db: OpaquePointer
    ) -> LivenessLookupResult {
        let sql = """
            SELECT json_extract(record_json, '$.lease.claimStatus'),
                   json_extract(record_json, '$.lease.leaseDeadlineAt'),
                   json_extract(record_json, '$.lastTurn.state')
            FROM agent_session_records
            WHERE session_id = ?1
            LIMIT 1
            """
        var stmt: OpaquePointer? = nil
        let prepRc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRc == SQLITE_OK, let stmt else {
            return (prepRc == SQLITE_BUSY || prepRc == SQLITE_LOCKED) ? .busy : .missing
        }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, sessionId)
        let stepRc = sqlite3_step(stmt)
        if stepRc == SQLITE_ROW {
            return .found(WorkerSessionLiveness(
                claimStatus: Self.columnText(stmt, 0),
                leaseDeadlineAtMs: Self.columnInt64(stmt, 1),
                lastTurnState: Self.columnText(stmt, 2)
            ))
        }
        if stepRc == SQLITE_BUSY || stepRc == SQLITE_LOCKED {
            return .busy
        }
        return .missing
    }

    private func resolveBotSlug(
        forCoordinatorSessionId sessionId: String,
        in asdDB: OpaquePointer,
        nowWallMs: Int64
    ) -> String? {
        cacheLock.lock()
        if let cached = coordinatorBotCache[sessionId] {
            let ageMs = nowWallMs - cached.cachedAtMs
            let withinTTL = (ageMs >= 0 && ageMs < coordinatorCacheTTLMs)
            cacheLock.unlock()
            if withinTTL {
                if let slug = cached.botSlug {
                    // Always re-verify `bot.json` and bot dir trust on positive hit so deletions/revocations take effect immediately.
                    if let jsonURL = cached.botJsonURL,
                       Self.isTrustedDirectory(jsonURL.deletingLastPathComponent()),
                       Self.isTrustedReadableRegularFile(jsonURL) {
                        return slug
                    }
                    // Invalidated: evict and re-resolve below.
                    cacheLock.lock()
                    coordinatorBotCache.removeValue(forKey: sessionId)
                    cacheLock.unlock()
                } else {
                    return nil
                }
            } else {
                cacheLock.lock()
                coordinatorBotCache.removeValue(forKey: sessionId)
                cacheLock.unlock()
            }
        } else {
            cacheLock.unlock()
        }

        // Privacy-strict: extract ONLY `$.launchDirectory` in SQL; never read models, prompts, or replies.
        let sql = """
            SELECT json_extract(record_json, '$.launchDirectory')
            FROM agent_session_records
            WHERE session_id = ?1
            LIMIT 1
            """
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(asdDB, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, sessionId)
        let stepRc = sqlite3_step(stmt)
        guard stepRc == SQLITE_ROW else {
            return nil
        }
        let launchDir = Self.columnText(stmt, 0)
        let resolved = extractValidatedBotIdentity(fromLaunchDirectory: launchDir)

        cacheLock.lock()
        if coordinatorBotCache.count >= 256 {
            // Evict expired entries first, then oldest half to stay bounded.
            coordinatorBotCache = coordinatorBotCache.filter {
                let age = nowWallMs - $0.value.cachedAtMs
                return age >= 0 && age < coordinatorCacheTTLMs
            }
            if coordinatorBotCache.count >= 256 {
                coordinatorBotCache.removeAll()
            }
        }
        coordinatorBotCache[sessionId] = CachedCoordinatorEntry(
            botSlug: resolved?.slug,
            botJsonURL: resolved?.botJsonURL,
            cachedAtMs: nowWallMs
        )
        cacheLock.unlock()
        return resolved?.slug
    }

    /// Validates that `launchDirectory` points directly to `<botsDir>/<slug>` (with trusted directory & `bot.json`)
    /// after symlink-safe canonicalization, returning the canonical persistable Bot slug, or `nil` for non-Bot directories and `group-*`.
    public func extractValidatedBotSlug(fromLaunchDirectory rawPath: String?) -> String? {
        extractValidatedBotIdentity(fromLaunchDirectory: rawPath)?.slug
    }

    private func extractValidatedBotIdentity(fromLaunchDirectory rawPath: String?) -> (slug: String, botJsonURL: URL)? {
        guard let rawPath else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let rawTargetURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        // Reject leaf symlinks or untrusted bot directories before canonical comparison.
        guard Self.isTrustedDirectory(botsDir),
              Self.isTrustedDirectory(rawTargetURL) else {
            return nil
        }

        let resolvedBase = botsDir.resolvingSymlinksInPath().standardizedFileURL
        let resolvedTarget = rawTargetURL.resolvingSymlinksInPath().standardizedFileURL
        let baseComponents = resolvedBase.pathComponents
        let targetComponents = resolvedTarget.pathComponents

        guard targetComponents.count == baseComponents.count + 1,
              Array(targetComponents.prefix(baseComponents.count)) == baseComponents else {
            return nil
        }

        let rawSlug = targetComponents[baseComponents.count]
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawSlug),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return nil
        }

        let botJsonURL = resolvedTarget.appendingPathComponent("bot.json", isDirectory: false)
        guard Self.isTrustedReadableRegularFile(botJsonURL) else {
            return nil
        }
        return (slug: slug, botJsonURL: botJsonURL)
    }

    private func classifyTerminalOutcome(
        dispatchId: String,
        in db: OpaquePointer
    ) -> OrcaStructuredWorkerTerminalOutcome {
        let sql = """
            SELECT dc.status, wd.state, wdf.state, wp.presence
            FROM dispatch_contexts dc
            LEFT JOIN worker_dispatches wd ON wd.dispatch_id = dc.id
            LEFT JOIN worker_dock_facts wdf ON wdf.dispatch_id = dc.id
            LEFT JOIN worker_presence wp ON wp.dispatch_id = dc.id
            WHERE dc.id = ?1
            LIMIT 1
            """
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return .cancelledOrStopped
        }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, dispatchId)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return .cancelledOrStopped
        }

        let dcStatus = Self.columnText(stmt, 0)?.lowercased()
        let wdState = Self.columnText(stmt, 1)?.lowercased()
        let dockState = Self.columnText(stmt, 2)?.lowercased()

        if wdState == "succeeded" || dockState == "succeeded" || dcStatus == "completed" {
            return .succeeded
        }
        if wdState == "stopped" || wdState == "abandoned" || dockState == "stopped" || dockState == "abandoned" {
            return .cancelledOrStopped
        }
        if wdState == "failed" || dockState == "failed" || dcStatus == "failed" {
            return .failed
        }
        return .cancelledOrStopped
    }

    // MARK: - SQLite Value & Cached Timestamp Utilities

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let formatterLock = NSLock()
    private static let isoFracFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let sqliteUtcFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private static func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        value.withCString { cstr in
            _ = sqlite3_bind_text(stmt, index, cstr, -1, sqliteTransient)
        }
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private static func columnInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_int64(stmt, index)
    }

    private static func sanitizeSessionToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128, trimmed.lowercased() != "default" else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "/" || scalar == "\\" || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }
        return SessionKey.normalizeOrcaSessionHandle(trimmed)
    }

    static func parseTimestampMs(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let numeric = Int64(trimmed), numeric > 1_000_000_000_000 {
            return numeric
        }
        formatterLock.lock()
        defer { formatterLock.unlock() }
        if let d = isoFracFormatter.date(from: trimmed) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        if let d = isoPlainFormatter.date(from: trimmed) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        if let d = sqliteUtcFormatter.date(from: trimmed) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        return nil
    }
}
