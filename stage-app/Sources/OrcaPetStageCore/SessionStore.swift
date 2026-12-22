import Darwin
import Foundation

// MARK: - Injectable Sleep-Aware Clock

/// Atomic snapshot of wall time and sleep-advancing continuous time.
/// - `wallMs`: Unix epoch milliseconds (used for wire timestamps, handshake comparison, and transport age).
/// - `continuousMs`: Monotonic milliseconds that keep advancing during macOS sleep (used for TTLs, dedup, tombstones, and parent buffering).
/// - `uptimeMs`: Optional uptime milliseconds that pause during sleep (used to detect sleep gaps on wake/sweep).
public struct SessionClockReading: Equatable, Sendable {
    public let wallMs: Int64
    public let continuousMs: Int64
    public let uptimeMs: Int64?

    public init(wallMs: Int64, continuousMs: Int64, uptimeMs: Int64? = nil) {
        self.wallMs = wallMs
        self.continuousMs = continuousMs
        self.uptimeMs = uptimeMs
    }
}

public protocol SessionClock: AnyObject, Sendable {
    func now() -> SessionClockReading
}

/// Production macOS clock using `mach_continuous_time()` (advances during sleep) and `CLOCK_UPTIME_RAW` (pauses during sleep).
public final class SystemSessionClock: SessionClock, @unchecked Sendable {
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = UInt64(max(1, info.numer))
        self.timebaseDenom = UInt64(max(1, info.denom))
    }

    public func now() -> SessionClockReading {
        let wallMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let ticks = mach_continuous_time()
        let continuousNs = Self.ticksToNanoseconds(ticks, numer: timebaseNumer, denom: timebaseDenom)
        let continuousMs = Int64(min(continuousNs / 1_000_000, UInt64(Int64.max)))
        let uptimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let uptimeMs = Int64(min(uptimeNs / 1_000_000, UInt64(Int64.max)))
        return SessionClockReading(wallMs: wallMs, continuousMs: continuousMs, uptimeMs: uptimeMs)
    }

    private static func ticksToNanoseconds(_ ticks: UInt64, numer: UInt64, denom: UInt64) -> UInt64 {
        if numer == denom {
            return ticks
        }
        // Avoid UInt64 overflow on long-running hosts without relying on external math libraries.
        let quotient = ticks / denom
        let remainder = ticks % denom
        let qProd = quotient.multipliedReportingOverflow(by: numer)
        if qProd.overflow {
            return UInt64.max
        }
        let rProd = remainder.multipliedReportingOverflow(by: numer)
        let rNs = rProd.overflow ? (remainder / denom) * numer : (rProd.partialValue / denom)
        let sum = qProd.partialValue.addingReportingOverflow(rNs)
        return sum.overflow ? UInt64.max : sum.partialValue
    }
}

/// Deterministic thread-safe clock for offline unit tests (supports sleep simulation and NTP wall jumps).
public final class ManualSessionClock: SessionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var reading: SessionClockReading

    public init(
        wallMs: Int64 = 1_766_179_000_000,
        continuousMs: Int64 = 1_000_000,
        uptimeMs: Int64? = 1_000_000
    ) {
        self.reading = SessionClockReading(wallMs: wallMs, continuousMs: continuousMs, uptimeMs: uptimeMs)
    }

    public func now() -> SessionClockReading {
        lock.lock()
        defer { lock.unlock() }
        return reading
    }

    public func set(_ newReading: SessionClockReading) {
        lock.lock()
        reading = newReading
        lock.unlock()
    }

    /// Advances wall, continuous, and uptime clocks together.
    public func advance(ms deltaMs: Int64) {
        lock.lock()
        let nextWall = SessionMath.saturatingAdd(reading.wallMs, deltaMs)
        let nextCont = SessionMath.saturatingAdd(reading.continuousMs, deltaMs)
        let nextUp = reading.uptimeMs.map { SessionMath.saturatingAdd($0, deltaMs) }
        reading = SessionClockReading(wallMs: nextWall, continuousMs: nextCont, uptimeMs: nextUp)
        lock.unlock()
    }

    /// Simulates macOS sleep: wall and continuous clocks advance while uptime pauses.
    public func sleep(ms durationMs: Int64) {
        lock.lock()
        let nextWall = SessionMath.saturatingAdd(reading.wallMs, durationMs)
        let nextCont = SessionMath.saturatingAdd(reading.continuousMs, durationMs)
        reading = SessionClockReading(wallMs: nextWall, continuousMs: nextCont, uptimeMs: reading.uptimeMs)
        lock.unlock()
    }

    /// Simulates an NTP or manual wall-clock jump without disturbing continuous/uptime clocks.
    public func jumpWallClock(toMs wallMs: Int64) {
        lock.lock()
        reading = SessionClockReading(wallMs: wallMs, continuousMs: reading.continuousMs, uptimeMs: reading.uptimeMs)
        lock.unlock()
    }
}

// MARK: - Limits & Configuration

public struct SessionStoreLimits: Equatable, Sendable {
    public let maxActiveSessions: Int
    public let maxDedupEntriesPerHarness: Int
    public let maxDedupEntriesTotal: Int
    public let maxTombstones: Int
    public let maxFoldedChildren: Int
    public let maxPendingParentBuffer: Int
    public let maxSupersededConnectionIds: Int
    public let maxInteractions: Int
    public let maxSpeechOverlays: Int
    public let dedupRetentionMs: Int64
    public let fingerprintDedupWindowMs: Int64
    public let tombstoneRetentionMs: Int64
    public let parentBufferWindowMs: Int64
    public let maxFutureSkewMs: Int64
    public let maxEventAgeMs: Int64
    public let bubbleBasenameMaxLength: Int
    public let menuBarMaxVisibleSessions: Int
    public let sleepGapThresholdMs: Int64

    public static let `default` = SessionStoreLimits()

    public init(
        maxActiveSessions: Int = 512,
        maxDedupEntriesPerHarness: Int = SessionAggregationPolicy.maxDedupEntriesPerHarness,
        maxDedupEntriesTotal: Int = 4096,
        maxTombstones: Int = 4096,
        maxFoldedChildren: Int = 512,
        maxPendingParentBuffer: Int = 128,
        maxSupersededConnectionIds: Int = 256,
        maxInteractions: Int = 64,
        maxSpeechOverlays: Int = 64,
        dedupRetentionMs: Int64 = Int64((SessionAggregationPolicy.eventDedupWindowSec * 1000.0).rounded()),
        fingerprintDedupWindowMs: Int64 = 2_000,
        tombstoneRetentionMs: Int64 = 600_000,
        parentBufferWindowMs: Int64 = 500,
        maxFutureSkewMs: Int64 = SessionAggregationPolicy.maxFutureSkewMs,
        maxEventAgeMs: Int64 = SessionAggregationPolicy.maxEventAgeMs,
        bubbleBasenameMaxLength: Int = BasenameSanitizer.defaultBubbleMaxLength,
        menuBarMaxVisibleSessions: Int = SessionAggregationPolicy.menuBarMaxVisibleSessions,
        sleepGapThresholdMs: Int64 = 1_000
    ) {
        self.maxActiveSessions = max(1, maxActiveSessions)
        self.maxDedupEntriesPerHarness = max(1, maxDedupEntriesPerHarness)
        self.maxDedupEntriesTotal = max(1, maxDedupEntriesTotal)
        self.maxTombstones = max(1, maxTombstones)
        self.maxFoldedChildren = max(1, maxFoldedChildren)
        self.maxPendingParentBuffer = max(1, maxPendingParentBuffer)
        self.maxSupersededConnectionIds = max(1, maxSupersededConnectionIds)
        self.maxInteractions = max(1, maxInteractions)
        self.maxSpeechOverlays = max(1, maxSpeechOverlays)
        self.dedupRetentionMs = max(1_000, dedupRetentionMs)
        self.fingerprintDedupWindowMs = max(100, fingerprintDedupWindowMs)
        self.tombstoneRetentionMs = max(1_000, tombstoneRetentionMs)
        self.parentBufferWindowMs = max(0, parentBufferWindowMs)
        self.maxFutureSkewMs = max(0, maxFutureSkewMs)
        self.maxEventAgeMs = max(1_000, maxEventAgeMs)
        self.bubbleBasenameMaxLength = max(1, bubbleBasenameMaxLength)
        self.menuBarMaxVisibleSessions = max(1, menuBarMaxVisibleSessions)
        self.sleepGapThresholdMs = max(100, sleepGapThresholdMs)
    }
}

// MARK: - Snapshot Projection Context (Read-Only Metadata from App/ConfigStore)

public struct PetPackAssignment: Equatable, Sendable {
    public let packId: String
    public let displayName: String
    public let isProcedural: Bool

    public init(packId: String, displayName: String, isProcedural: Bool) {
        self.packId = packId
        self.displayName = displayName
        self.isProcedural = isProcedural
    }
}

public struct SnapshotContext: Equatable, Sendable {
    public let runtimeState: StageRuntimeState
    public let pausedUntilMs: Int64?
    public let visible: Bool
    public let visibilityReason: String
    public let language: StageLanguage
    public let detectedHarnesses: Set<HarnessID>
    public let selectedPetPackIds: [HarnessID: String]
    public let assignedPetPacks: [HarnessID: PetPackAssignment]
    public let proxyBotIds: [HarnessID: String]
    public let pinnedHarnesses: Set<HarnessID>
    public let hiddenTargets: Set<PetTarget>
    public let anchoredTargets: Set<PetTarget>
    public let peekEdges: [PetTarget: PeekEdge]
    public let orcaBotDisplayNames: [String: String]
    public let orcaBotAccentColors: [String: String]
    public let orcaBotAssignedPacks: [String: PetPackAssignment]
    public let diagnostics: DiagnosticsSummary

    public static let `default` = SnapshotContext()

    public init(
        runtimeState: StageRuntimeState = .running,
        pausedUntilMs: Int64? = nil,
        visible: Bool = true,
        visibilityReason: String = "active",
        language: StageLanguage = .en,
        detectedHarnesses: Set<HarnessID> = [],
        selectedPetPackIds: [HarnessID: String] = [:],
        assignedPetPacks: [HarnessID: PetPackAssignment] = [:],
        proxyBotIds: [HarnessID: String] = [:],
        pinnedHarnesses: Set<HarnessID> = [],
        hiddenTargets: Set<PetTarget> = [],
        anchoredTargets: Set<PetTarget> = [],
        peekEdges: [PetTarget: PeekEdge] = [:],
        orcaBotDisplayNames: [String: String] = [:],
        orcaBotAccentColors: [String: String] = [:],
        orcaBotAssignedPacks: [String: PetPackAssignment] = [:],
        diagnostics: DiagnosticsSummary = DiagnosticsSummary(
            tokenHealth: .ok,
            uptimeSec: 0.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
    ) {
        self.runtimeState = runtimeState
        self.pausedUntilMs = pausedUntilMs
        self.visible = visible
        self.visibilityReason = visibilityReason
        self.language = language
        self.detectedHarnesses = detectedHarnesses
        self.selectedPetPackIds = selectedPetPackIds
        self.assignedPetPacks = assignedPetPacks
        self.proxyBotIds = proxyBotIds
        self.pinnedHarnesses = pinnedHarnesses
        self.hiddenTargets = hiddenTargets
        self.anchoredTargets = anchoredTargets
        self.peekEdges = peekEdges
        self.orcaBotDisplayNames = orcaBotDisplayNames
        self.orcaBotAccentColors = orcaBotAccentColors
        self.orcaBotAssignedPacks = orcaBotAssignedPacks
        self.diagnostics = diagnostics
    }
}

// MARK: - Speech Overlay & Bubble Projection

/// Non-sensitive speech activity metadata. Never stores raw transcript text and never overrides `asking`.
public struct SpeechOverlayState: Equatable, Sendable {
    public let target: PetTarget
    public let isSpeaking: Bool
    public let utteranceId: String?
    public let expiresAtMs: Int64?
    public let suppressedByAsking: Bool

    public init(
        target: PetTarget,
        isSpeaking: Bool,
        utteranceId: String? = nil,
        expiresAtMs: Int64? = nil,
        suppressedByAsking: Bool = false
    ) {
        self.target = target
        self.isSpeaking = isSpeaking
        self.utteranceId = utteranceId
        self.expiresAtMs = expiresAtMs
        self.suppressedByAsking = suppressedByAsking
    }
}

public struct HarnessBubbleProjection: Equatable, Sendable {
    public let harness: HarnessID
    public let urgency: UrgencyLevel
    public let badgeCount: Int
    public let shouldShowBadge: Bool
    public let badgeLabel: String?
    public let sanitizedBasename: String?
    public let bubbleText: String?
    public let speechOverlayActive: Bool
    public let speechSuppressedByAsking: Bool
    public let activeInteractionCount: Int

    public init(
        harness: HarnessID,
        urgency: UrgencyLevel,
        badgeCount: Int,
        shouldShowBadge: Bool,
        badgeLabel: String?,
        sanitizedBasename: String?,
        bubbleText: String?,
        speechOverlayActive: Bool,
        speechSuppressedByAsking: Bool,
        activeInteractionCount: Int
    ) {
        self.harness = harness
        self.urgency = urgency
        self.badgeCount = badgeCount
        self.shouldShowBadge = shouldShowBadge
        self.badgeLabel = badgeLabel
        self.sanitizedBasename = sanitizedBasename
        self.bubbleText = bubbleText
        self.speechOverlayActive = speechOverlayActive
        self.speechSuppressedByAsking = speechSuppressedByAsking
        self.activeInteractionCount = activeInteractionCount
    }
}

// MARK: - Ingest, Handshake, Disconnect & Sweep Results

public enum SessionRejectReason: Equatable, Sendable {
    case decodeError(EventDecodeError)
    case validationError([ContractValidationError])
    case duplicateEventId
    case duplicateFingerprint
    case futureTimestamp
    case expiredOnIngest
    case outOfOrderSeq
    case lateEvent
    case oldTurnEnded
    case terminalResurrection
    case capacityExceeded
    case disconnected
    case missingConnectionId
    case mismatchedConnectionId
    case supersededConnectionId
    case preHookTimestamp
    case unverifiedEvent
}

public enum HandshakeOutcome: Equatable, Sendable {
    case notAttempted
    case verified
    case refreshed
    case rejectedNotEligible
    case rejectedMissingConnectionId
    case rejectedNoPendingConnection
    case rejectedMismatchedConnectionId
    case rejectedSupersededConnectionId
    case rejectedPreHookTimestamp
}

public enum SessionIngestOutcome: Equatable, Sendable {
    case acceptedActive(SessionKey)
    case acceptedTerminalClosed(SessionKey)
    case acceptedExpiredTerminal(SessionKey)
    case acceptedFolded(child: SessionKey, parent: SessionKey)
    case acceptedBufferedPendingParent(child: SessionKey, parentSessionId: String)
    case appliedLegacySync(entryCount: Int)
    case appliedLegacyWorkspaceChanged(bot: String?)
    case rejected(SessionRejectReason)
}

public struct SessionIngestResult: Equatable, Sendable {
    public let outcome: SessionIngestOutcome
    public let handshake: HandshakeOutcome
    public let foldedCountChanged: Int
    public let snapshot: Snapshot

    public var isAccepted: Bool {
        if case .rejected = outcome {
            return false
        }
        return true
    }

    public init(
        outcome: SessionIngestOutcome,
        handshake: HandshakeOutcome = .notAttempted,
        foldedCountChanged: Int = 0,
        snapshot: Snapshot
    ) {
        self.outcome = outcome
        self.handshake = handshake
        self.foldedCountChanged = foldedCountChanged
        self.snapshot = snapshot
    }
}

public enum DisconnectReason: String, Equatable, Sendable {
    case userDisconnected = "user_disconnected"
    case hookUninstalled = "hook_uninstalled"
    case reset = "reset"
}

public struct SweepReport: Equatable, Sendable {
    public let sweptAtWallMs: Int64
    public let sweptAtContinuousMs: Int64
    public let detectedSleepGap: Bool
    public let expiredSessions: Int
    public let expiredFoldedChildren: Int
    public let expiredPaseoSessionIds: [String]
    public let promotedBufferedChildren: Int
    public let prunedDedupEntries: Int
    public let prunedFingerprints: Int
    public let prunedTombstones: Int
    public let expiredInteractions: Int
    public let expiredSpeechOverlays: Int
    public let snapshot: Snapshot
}

public struct SessionStoreMetrics: Equatable, Sendable {
    public let activeSessionCount: Int
    public let foldedChildCount: Int
    public let pendingParentBufferCount: Int
    public let dedupEntryCount: Int
    public let fingerprintEntryCount: Int
    public let sessionTombstoneCount: Int
    public let turnTombstoneCount: Int
    public let supersededConnectionCount: Int
    public let activeInteractionCount: Int
    public let activeSpeechOverlayCount: Int
}

// MARK: - Internal Records

private enum TombstoneReason: Equatable {
    case completed
    case failed
    case idle
    case expired
    case disconnected
}

private struct SessionRecord {
    let key: SessionKey
    var state: AgentEventState
    var urgency: UrgencyLevel
    var activity: BotActivityKind?
    var cwdBasename: String?
    var turnId: String?
    var seq: UInt64?
    var lastEventId: String
    var wallOccurredAtMs: Int64
    var effectiveContinuousMs: Int64
    var expiresAtContinuousMs: Int64?
    var parentSessionId: String?
    var hostBinding: HostBinding?
    var displayName: String?
    var outcome: EventOutcome?
    var toolCount: Int?
    var bigTask: Bool
    var summary: String? = nil
    /// Optional origin tag for `summary` (e.g. latched `agent_say` persona bubble).
    var bubbleSource: BubbleSource? = nil
    /// Event id that produced the current `summary` (drives `agent_say` bubble identity).
    var summaryEventId: String? = nil
    /// `true` while an `agent_say` summary must stay pinned until the active turn completes.
    var agentSayHoldUntilDone: Bool = false
    var turnToolCallIds: Set<String> = []
    var turnToolEventCount: Int = 0
    var isFromSync: Bool
    var connectionId: String?
    var generation: UInt64?
    var isVerifiedGenerationEvent: Bool
    var isLegacyIsolated: Bool
    var isStructuredWorker: Bool = false
    /// Consecutive authenticated Orca `sync` snapshots that omitted this session after the grace window.
    var consecutiveSyncMisses: Int = 0
    /// Continuous timestamp (ms) of the last counted `sync` omission, enforcing minimum inter-poll spacing.
    var lastSyncMissContinuousMs: Int64? = nil

    var arbitrationKey: SessionAggregationPolicy.ArbitrationKey {
        SessionAggregationPolicy.ArbitrationKey(
            urgency: urgency,
            occurredAtMs: wallOccurredAtMs,
            eventId: lastEventId,
            sessionKey: key
        )
    }

    var snapshot: SessionSnapshot {
        SessionSnapshot(
            key: key,
            state: state,
            urgency: urgency,
            activity: activity,
            cwdBasename: cwdBasename,
            turnId: turnId,
            seq: seq,
            lastEventId: lastEventId,
            occurredAtMs: wallOccurredAtMs,
            expiresAtMs: SessionAggregationPolicy.expiresAtMs(
                urgency: urgency,
                occurredAtMs: wallOccurredAtMs
            ),
            parentSessionId: parentSessionId,
            hostBinding: hostBinding,
            summary: summary,
            bubbleSource: bubbleSource,
            summaryEventId: summaryEventId,
            agentSayHoldUntilDone: agentSayHoldUntilDone
        )
    }
}

private struct FoldedChildRecord {
    var record: SessionRecord
    var parentKey: SessionKey
}

private struct PendingParentRecord {
    var record: SessionRecord
    var parentSessionId: String
    var candidateBotSlug: String?
    let firstBufferedAtContinuousMs: Int64
    let bufferExpiresAtContinuousMs: Int64
}

private struct DedupEntry {
    let harness: HarnessID
    let expiresAtContinuousMs: Int64
    let insertOrder: UInt64
}

private struct FingerprintEntry {
    let harness: HarnessID
    let expiresAtContinuousMs: Int64
    let insertOrder: UInt64
}

private struct SessionTombstone {
    let harness: HarnessID
    let terminatedAtWallMs: Int64
    let expiresAtContinuousMs: Int64
    let terminalTurnId: String?
    let terminalSeq: UInt64?
    let reason: TombstoneReason
    let connectionId: String?
    let generation: UInt64?
    let insertOrder: UInt64
}

private struct TurnTombstone {
    let sessionCanonicalKey: String
    let endedAtWallMs: Int64
    let expiresAtContinuousMs: Int64
    let reason: TombstoneReason
    let generation: UInt64?
    let insertOrder: UInt64
}

private enum GenerationGateDecision {
    case allow(
        effectiveKey: SessionKey,
        effectiveConnectionId: String?,
        effectiveGeneration: UInt64?,
        legacyIsolated: Bool
    )
    case reject(reason: SessionRejectReason, handshake: HandshakeOutcome)
}

private struct ConnectionRecord {
    var state: ConnectionState = .notConnected
    var connectionId: String?
    var hookWrittenAtMs: Int64?
    var lastHandshakeAtMs: Int64?
    var lastEventAtMs: Int64?
    var note: String?
    var errorCode: String?

    var snapshot: HarnessConnectionSnapshot {
        HarnessConnectionSnapshot(
            state: state,
            connectionId: connectionId,
            hookWrittenAtMs: hookWrittenAtMs,
            lastHandshakeAtMs: lastHandshakeAtMs,
            lastEventAtMs: lastEventAtMs,
            note: note,
            errorCode: errorCode
        )
    }
}

private struct InteractionRecord {
    let summary: InteractionSummary
    let expiresAtContinuousMs: Int64
    let insertOrder: UInt64
}

private struct SpeechOverlayRecord {
    let target: PetTarget
    let utteranceId: String?
    let expiresAtWallMs: Int64?
    let expiresAtContinuousMs: Int64?
    let insertOrder: UInt64
}

private enum SessionMath {
    static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        if overflow {
            return b >= 0 ? Int64.max : Int64.min
        }
        return result
    }

    static func saturatingSub(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.subtractingReportingOverflow(b)
        if overflow {
            return b >= 0 ? Int64.min : Int64.max
        }
        return result
    }
}

// MARK: - SessionStore (Central Serialized State Machine)

/// Centralized, single-writer session aggregator for v0.5.0.
/// All mutations execute serially on a private queue; every returned snapshot is immutable.
/// Uses an injectable sleep-advancing clock so TTLs, dedup windows, tombstones, and 500ms parent buffers stay accurate across macOS sleep and NTP jumps.
public final class SessionStore: @unchecked Sendable {
    public let clock: SessionClock
    public let limits: SessionStoreLimits

    private let queue = DispatchQueue(label: "orca-pet-stage.session-store")
    private let sweepTimerQueue = DispatchQueue(label: "orca-pet-stage.session-store.sweep-timer")
    private let callbackQueue: DispatchQueue
    private let onSnapshotChange: (@Sendable (Snapshot) -> Void)?
    private let leaseSweeperLock = NSLock()
    private var leaseExpirySweeper: (@Sendable () -> Bool)?
    private var paseoSessionExpiryHandler: (@Sendable ([String]) -> Void)?

    // Mutable state guarded strictly by `queue`.
    private var activeSessions: [SessionKey: SessionRecord] = [:]
    private var pendingExpiredPaseoSessionIds = Set<String>()
    private var foldedChildren: [SessionKey: FoldedChildRecord] = [:]
    private var pendingParentBuffer: [SessionKey: PendingParentRecord] = [:]

    private var dedupEntries: [String: DedupEntry] = [:]
    private var dedupCountsByHarness: [HarnessID: Int] = [:]
    private var fingerprintEntries: [String: FingerprintEntry] = [:]
    private var sessionTombstones: [String: SessionTombstone] = [:]
    private var turnTombstones: [String: TurnTombstone] = [:]
    private var nextInsertOrder: UInt64 = 1

    private var connections: [HarnessID: ConnectionRecord] = [:]
    private var harnessGeneration: [HarnessID: UInt64] = [:]
    private var supersededConnectionIds: [String: UInt64] = [:]
    private var retiredGenerationFloorWallMs: [HarnessID: Int64] = [:]
    private var disconnectedAtWallMs: [HarnessID: Int64] = [:]
    private var orcaExplicitlyDisconnected: Bool = false

    private var activeInteractions: [String: InteractionRecord] = [:]
    private var speechOverlays: [PetTarget: SpeechOverlayRecord] = [:]

    private var orcaSplitNamedBots: Bool
    private var legacyRequiresHandshake = false
    private var lastOrcaObservationMs: Int64?
    private var acceptsLegacyOrcaUpdates: Bool { !orcaExplicitlyDisconnected && !legacyRequiresHandshake }
    private var focusedOrcaBot: String?
    private var engagedOrcaBots: [String: Int64] = [:]

    private var lastClockReading: SessionClockReading
    private var sweepTimer: DispatchSourceTimer?

    public init(
        clock: SessionClock = SystemSessionClock(),
        limits: SessionStoreLimits = .default,
        initialOrcaSplitNamedBots: Bool = true,
        callbackQueue: DispatchQueue = .main,
        onSnapshotChange: (@Sendable (Snapshot) -> Void)? = nil
    ) {
        self.clock = clock
        self.limits = limits
        self.orcaSplitNamedBots = initialOrcaSplitNamedBots
        self.callbackQueue = callbackQueue
        self.onSnapshotChange = onSnapshotChange
        self.lastClockReading = clock.now()
    }

    deinit {
        sweepTimer?.cancel()
        sweepTimer = nil
    }

    /// Registers an optional lease-expiry sweeper invoked strictly OUTSIDE `queue`
    /// before periodic sweeps, manual `sweep()`, `wake()`, and `snapshot()` reads.
    /// Returns `true` if any expired-lease sessions were removed.
    public func setLeaseExpirySweeper(_ sweeper: (@Sendable () -> Bool)?) {
        leaseSweeperLock.lock()
        leaseExpirySweeper = sweeper
        leaseSweeperLock.unlock()
    }

    private func runLeaseExpirySweeper() -> Bool {
        leaseSweeperLock.lock()
        let sweeper = leaseExpirySweeper
        leaseSweeperLock.unlock()
        return sweeper?() ?? false
    }

    /// Registers a callback invoked strictly OUTSIDE `queue` after `sweep()`/`wake()`
    /// naturally expires any Paseo sessions, keeping `AdapterRegistry` ownership in sync.
    public func setPaseoSessionExpiryHandler(_ handler: (@Sendable ([String]) -> Void)?) {
        leaseSweeperLock.lock()
        paseoSessionExpiryHandler = handler
        leaseSweeperLock.unlock()
    }

    private func notifyExpiredPaseoSessionsOutsideLock(_ sessionIds: [String]) {
        guard !sessionIds.isEmpty else { return }
        leaseSweeperLock.lock()
        let handler = paseoSessionExpiryHandler
        leaseSweeperLock.unlock()
        handler?(sessionIds)
    }

    /// Drains any Paseo session IDs expired by prior `sweepLocked` calls and notifies
    /// the registered handler strictly OUTSIDE `queue` (callers must also release any
    /// outer `AdapterRegistry.operationLock` before calling this).
    public func drainPendingPaseoExpiryNotifications() {
        let expiredIds: [String] = queue.sync {
            guard !pendingExpiredPaseoSessionIds.isEmpty else { return [] }
            let sorted = pendingExpiredPaseoSessionIds.sorted()
            pendingExpiredPaseoSessionIds.removeAll()
            return sorted
        }
        notifyExpiredPaseoSessionsOutsideLock(expiredIds)
    }

    /// Returns the subset of `candidates` that still have an active Paseo record
    /// in a single `queue.sync` pass (avoids per-ID lock round-trips).
    public func activePaseoSessionIDs(in candidates: Set<String>) -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        return queue.sync {
            var live = Set<String>()
            for key in activeSessions.keys where key.harness == .paseo && candidates.contains(key.sessionId) {
                live.insert(key.sessionId)
            }
            return live
        }
    }

    // MARK: - Periodic 1 Hz Sweep Timer

    public func startPeriodicSweep(
        intervalSec: TimeInterval = 1.0,
        contextProvider: (@Sendable () -> SnapshotContext)? = nil
    ) {
        let clampedInterval = max(0.1, intervalSec.isFinite ? intervalSec : 1.0)
        queue.sync {
            sweepTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: sweepTimerQueue)
            timer.schedule(deadline: .now() + clampedInterval, repeating: clampedInterval)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let expiredLeases = self.runLeaseExpirySweeper()
                var snapshotToNotify: Snapshot?
                self.queue.sync {
                    let ctx = contextProvider?() ?? .default
                    let reading = self.clock.now()
                    let report = self.sweepLocked(reading: reading, context: ctx, forceWake: false)
                    if expiredLeases
                        || report.expiredSessions > 0
                        || report.expiredFoldedChildren > 0
                        || report.promotedBufferedChildren > 0
                        || report.expiredInteractions > 0
                        || report.expiredSpeechOverlays > 0 {
                        snapshotToNotify = report.snapshot
                    }
                }
                if let snapshotToNotify {
                    self.notifyChangeOutsideLock(snapshotToNotify)
                }
                self.drainPendingPaseoExpiryNotifications()
            }
            sweepTimer = timer
            timer.resume()
        }
    }

    public func stopPeriodicSweep() {
        queue.sync {
            sweepTimer?.cancel()
            sweepTimer = nil
        }
    }

    // MARK: - Event Ingestion

    /// Decodes a raw JSON payload with `EventDecoder` and ingests it serially into the store.
    public func ingest(
        data: Data,
        provenance: EventProvenance = .authenticatedHTTP,
        context: SnapshotContext = .default
    ) -> SessionIngestResult {
        let reading = clock.now()
        let decodeResult = EventDecoder.decode(
            data,
            provenance: provenance,
            nowMs: nil,
            fallbackTimestampMs: reading.wallMs
        )
        switch decodeResult {
        case .failure(let error):
            let snap = queue.sync { () -> Snapshot in
                _ = sweepLocked(reading: reading, context: context, forceWake: false)
                return buildSnapshotLocked(reading: reading, context: context)
            }
            return SessionIngestResult(
                outcome: .rejected(.decodeError(error)),
                handshake: .notAttempted,
                snapshot: snap
            )
        case .success(let payload):
            switch payload {
            case .agentStatus(let decoded):
                return ingest(decoded, reading: reading, context: context)
            case .legacySync(let sync):
                let snap = applySync(sync, reading: reading, context: context)
                return SessionIngestResult(
                    outcome: .appliedLegacySync(entryCount: sync.entries.count),
                    handshake: .notAttempted,
                    snapshot: snap
                )
            case .legacyWorkspaceChanged(let ws):
                let snap = applyWorkspaceChanged(ws, reading: reading, context: context)
                return SessionIngestResult(
                    outcome: .appliedLegacyWorkspaceChanged(bot: ws.bot),
                    handshake: .notAttempted,
                    snapshot: snap
                )
            }
        }
    }

    /// Convenience wrapper for strict v2 `Event` instances constructed directly in Swift.
    public func ingest(
        event: Event,
        provenance: EventProvenance = .authenticatedHookHTTP,
        isSimulated: Bool = false,
        isReplay: Bool = false,
        context: SnapshotContext = .default
    ) -> SessionIngestResult {
        let reading = clock.now()
        let errors = event.validate(nowMs: nil)
        if !errors.isEmpty {
            let snap = queue.sync { () -> Snapshot in
                _ = sweepLocked(reading: reading, context: context, forceWake: false)
                return buildSnapshotLocked(reading: reading, context: context)
            }
            return SessionIngestResult(
                outcome: .rejected(.validationError(errors)),
                handshake: .notAttempted,
                snapshot: snap
            )
        }
        let sessionKey = event.sessionKey
        let hasReliableInstance = (event.sessionId != nil)
            || (event.connectionId != nil)
            || (event.hostPid != nil && event.hostStartedAt != nil)
        let fingerprint = DecodedAgentStatus.computeFingerprint(
            harness: event.harness,
            sessionKey: sessionKey,
            state: event.state,
            activity: event.activity,
            cwdBasename: event.cwdBasename,
            turnId: event.turnId,
            seq: event.seq,
            outcome: event.outcome,
            toolCount: event.toolCount,
            bigTask: event.bigTask,
            callId: event.callId,
            parentSessionId: event.parentSessionId
        )
        let decoded = DecodedAgentStatus(
            event: event,
            protocolVersion: .v2,
            hadExplicitEventId: true,
            hadExplicitOccurredAtMs: true,
            hadExplicitSessionId: event.sessionId != nil,
            fingerprint: fingerprint,
            rawSourceTag: event.source.rawValue,
            isManualOrSynthetic: isSimulated || isReplay || provenance.isSimulated || provenance.isReplay || provenance.transport == .manualCLI,
            isSimulated: isSimulated || provenance.isSimulated,
            isReplay: isReplay || provenance.isReplay,
            hasReliableInstanceIdentity: hasReliableInstance,
            droppedSensitiveFieldCount: 0,
            normalizedBotSlug: BotIdNormalizer.normalize(event.bot),
            hasParentAttribution: event.isNestedUnderParent,
            provenance: provenance
        )
        return ingest(decoded, reading: reading, context: context)
    }

    /// Ingests an already-decoded event envelope.
    public func ingest(
        _ decoded: DecodedAgentStatus,
        context: SnapshotContext = .default
    ) -> SessionIngestResult {
        ingest(decoded, reading: clock.now(), context: context)
    }

    private func ingest(
        _ decoded: DecodedAgentStatus,
        reading: SessionClockReading,
        context: SnapshotContext
    ) -> SessionIngestResult {
        let result = queue.sync { () -> SessionIngestResult in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)

            let event = decoded.event
            let validationErrors = event.validate(nowMs: nil)
            if !validationErrors.isEmpty {
                return SessionIngestResult(
                    outcome: .rejected(.validationError(validationErrors)),
                    handshake: .notAttempted,
                    snapshot: buildSnapshotLocked(reading: reading, context: context)
                )
            }

            // 1. Generation & disconnect gate MUST run BEFORE dedup, tombstones, session mutation, folding, focus, or alerts.
            let gate = evaluateGenerationGateLocked(decoded: decoded, reading: reading)
            let effectiveKey: SessionKey
            let effectiveConnectionId: String?
            let effectiveGeneration: UInt64?
            let legacyIsolated: Bool
            switch gate {
            case .reject(let reason, let hs):
                return SessionIngestResult(
                    outcome: .rejected(reason),
                    handshake: hs,
                    snapshot: buildSnapshotLocked(reading: reading, context: context)
                )
            case .allow(let key, let connId, let gen, let isLegacy):
                effectiveKey = key
                effectiveConnectionId = connId
                effectiveGeneration = gen
                legacyIsolated = isLegacy
            }

            // 2. Reject future skew (> 30s) and stale events (> 600s).
            let rawAgeMs = SessionMath.saturatingSub(reading.wallMs, event.occurredAtMs)
            if rawAgeMs < -limits.maxFutureSkewMs {
                return SessionIngestResult(
                    outcome: .rejected(.futureTimestamp),
                    handshake: .notAttempted,
                    snapshot: buildSnapshotLocked(reading: reading, context: context)
                )
            }
            if rawAgeMs > limits.maxEventAgeMs {
                return SessionIngestResult(
                    outcome: .rejected(.expiredOnIngest),
                    handshake: .notAttempted,
                    snapshot: buildSnapshotLocked(reading: reading, context: context)
                )
            }

            // 3. Deduplication scoped so legacy/unverified events never poison current-generation dedup,
            // and accepted events in a previous generation cannot collide with a fresh reconnect.
            let dedupKey = Self.scopedDedupKey(
                event: event,
                connectionId: effectiveConnectionId,
                legacyIsolated: legacyIsolated
            )
            let fpKey = Self.scopedFingerprintKey(
                harness: event.harness,
                fingerprint: decoded.fingerprint,
                connectionId: effectiveConnectionId,
                legacyIsolated: legacyIsolated
            )
            if decoded.hadExplicitEventId {
                if let existing = dedupEntries[dedupKey], existing.expiresAtContinuousMs > reading.continuousMs {
                    return SessionIngestResult(
                        outcome: .rejected(.duplicateEventId),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
            } else {
                if let existing = fingerprintEntries[fpKey], existing.expiresAtContinuousMs > reading.continuousMs {
                    return SessionIngestResult(
                        outcome: .rejected(.duplicateFingerprint),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
            }

            // `bubble_source: "agent_say"` is a persona-bubble latch, not a normal state transition:
            // it attaches to the active working/asking session for the same target (holding until `done`)
            // or falls back to a short-lived standalone session (auto-clears after 8s, never stuck).
            if event.bubbleSource == .agentSay, let sayText = event.summary {
                return ingestAgentSayLocked(
                    decoded: decoded,
                    eventKey: effectiveKey,
                    sayText: sayText,
                    dedupKey: dedupKey,
                    fpKey: fpKey,
                    reading: reading,
                    context: context,
                    effectiveConnectionId: effectiveConnectionId,
                    legacyIsolated: legacyIsolated
                )
            }

            // Compute sleep-aware occurrence anchor by deducting observed transport age.
            let transportAgeMs = max(0, rawAgeMs)
            let effectiveContinuousMs = SessionMath.saturatingSub(reading.continuousMs, transportAgeMs)
            let urgency = event.urgency
            let expiresAtContinuousMs: Int64? = urgency.isActive
                ? SessionMath.saturatingAdd(effectiveContinuousMs, urgency.ttlMs)
                : nil
            let key = effectiveKey
            let canonicalKey = key.canonicalKey

            // Check turn tombstone (rejects reviving or re-ending any previously closed turn within the same or newer-blocked generation).
            if let turnId = event.turnId, !turnId.isEmpty {
                let turnKey = Self.turnTombstoneKey(sessionCanonicalKey: canonicalKey, turnId: turnId)
                if let turnTomb = turnTombstones[turnKey],
                   turnTomb.expiresAtContinuousMs > reading.continuousMs,
                   !Self.isNewerGeneration(effectiveGeneration, than: turnTomb.generation) {
                    let isRevival = (urgency == .working || urgency == .asking)
                        && (turnTomb.reason == .completed || turnTomb.reason == .failed || turnTomb.reason == .idle)
                    return SessionIngestResult(
                        outcome: .rejected(isRevival ? .terminalResurrection : .oldTurnEnded),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
            }

            // Inspect existing record across active, folded, or pending-parent-buffer tables.
            let existingActive = activeSessions[key]
            let existingFolded = foldedChildren[key]
            let existingBuffered = pendingParentBuffer[key]
            let existingRecord = existingActive?.recordIfPresent ?? existingFolded?.record ?? existingBuffered?.record
            let isGenerationTransition = existingRecord.map {
                Self.isGenerationTransition(
                    existingConnectionId: $0.connectionId,
                    existingGeneration: $0.generation,
                    incomingConnectionId: effectiveConnectionId,
                    incomingGeneration: effectiveGeneration
                )
            } ?? false

            if let current = existingRecord {
                if let rejection = validateAgainstExisting(
                    incoming: event,
                    incomingUrgency: urgency,
                    incomingIsEligible: decoded.isEligibleForHandshake,
                    incomingConnectionId: effectiveConnectionId,
                    incomingGeneration: effectiveGeneration,
                    current: current,
                    canonicalKey: canonicalKey,
                    reading: reading
                ) {
                    return SessionIngestResult(
                        outcome: .rejected(rejection),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
            } else if let tombstone = sessionTombstones[canonicalKey],
                      tombstone.expiresAtContinuousMs > reading.continuousMs {
                if let rejection = validateAgainstTombstone(
                    incoming: event,
                    incomingUrgency: urgency,
                    incomingGeneration: effectiveGeneration,
                    tombstone: tombstone
                ) {
                    return SessionIngestResult(
                        outcome: .rejected(rejection),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
            }

            // Handle terminal events (`idle`, or `done`/`failed` already expired after transport age deduction).
            let isTerminalState = (urgency == .idle || urgency == .done || urgency == .failed)
            let isExpiredByTransport: Bool = {
                guard let exp = expiresAtContinuousMs else { return true }
                return exp <= reading.continuousMs
            }()

            if urgency == .idle || (isTerminalState && isExpiredByTransport) {
                let reason = Self.tombstoneReason(for: urgency)
                let hadPriorRecord = (existingRecord != nil)
                var foldedChanged = 0

                if let removed = activeSessions.removeValue(forKey: key) {
                    foldedChanged += removeFoldedChildrenLocked(of: removed.key)
                }
                if foldedChildren.removeValue(forKey: key) != nil {
                    foldedChanged += 1
                }
                pendingParentBuffer.removeValue(forKey: key)

                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: event.occurredAtMs,
                    turnId: event.turnId ?? (isGenerationTransition ? nil : existingRecord?.turnId),
                    seq: event.seq ?? (isGenerationTransition ? nil : existingRecord?.seq),
                    reason: reason,
                    connectionId: effectiveConnectionId,
                    generation: effectiveGeneration,
                    reading: reading
                )
                if let turnId = event.turnId ?? (isGenerationTransition ? nil : existingRecord?.turnId), !turnId.isEmpty {
                    recordTurnTombstoneLocked(
                        sessionCanonicalKey: canonicalKey,
                        turnId: turnId,
                        wallMs: event.occurredAtMs,
                        reason: reason,
                        generation: effectiveGeneration,
                        reading: reading
                    )
                }
                recordDedupLocked(decoded: decoded, dedupKey: dedupKey, fpKey: fpKey, reading: reading)
                let hs = evaluateAndRecordHandshakeLocked(decoded: decoded)

                let outcome: SessionIngestOutcome
                if urgency == .idle {
                    outcome = .acceptedTerminalClosed(key)
                } else if hadPriorRecord {
                    outcome = .acceptedExpiredTerminal(key)
                } else {
                    outcome = .acceptedExpiredTerminal(key)
                }
                return SessionIngestResult(
                    outcome: outcome,
                    handshake: hs,
                    foldedCountChanged: foldedChanged,
                    snapshot: buildSnapshotLocked(reading: reading, context: context)
                )
            }

            // Build merged record: NEVER carry over stale hostBinding (exactPID/bundleOnly/partial);
            // on generation transitions start clean without inheriting old-generation session metadata.
            let updatedRecord = makeMergedRecord(
                incoming: event,
                urgency: urgency,
                key: key,
                existing: existingRecord,
                effectiveContinuousMs: effectiveContinuousMs,
                expiresAtContinuousMs: expiresAtContinuousMs,
                effectiveConnectionId: effectiveConnectionId,
                effectiveGeneration: effectiveGeneration,
                isVerifiedGenerationEvent: decoded.isEligibleForHandshake && effectiveConnectionId != nil,
                isLegacyIsolated: legacyIsolated,
                isGenerationTransition: isGenerationTransition
            )

            // Determine placement: existing folded -> confirmed parent fold -> 500ms buffer -> standalone active.
            var foldedChanged = 0
            let outcome: SessionIngestOutcome

            if let existingFoldedRecord = existingFolded, !isGenerationTransition {
                // Keep folded if parent still exists and remains compatible; otherwise re-evaluate parent resolution.
                if let parentRec = activeSessions[existingFoldedRecord.parentKey],
                   Self.areParentAndChildCompatible(parent: parentRec, child: updatedRecord) {
                    foldedChildren[key] = FoldedChildRecord(record: updatedRecord, parentKey: existingFoldedRecord.parentKey)
                    outcome = .acceptedFolded(child: key, parent: existingFoldedRecord.parentKey)
                } else {
                    foldedChildren.removeValue(forKey: key)
                    foldedChanged += 1
                    let resolved = placeRecordWithParentRulesLocked(
                        record: updatedRecord,
                        decoded: decoded,
                        existingBuffered: nil,
                        reading: reading
                    )
                    guard let placed = resolved else {
                        return SessionIngestResult(
                            outcome: .rejected(.capacityExceeded),
                            handshake: .notAttempted,
                            snapshot: buildSnapshotLocked(reading: reading, context: context)
                        )
                    }
                    outcome = placed.outcome
                    foldedChanged += placed.foldedDelta
                }
            } else if existingActive != nil {
                if isGenerationTransition {
                    foldedChanged += removeFoldedChildrenLocked(of: key) { child in
                        child.generation != effectiveGeneration || child.isLegacyIsolated != legacyIsolated
                    }
                }
                activeSessions[key] = updatedRecord
                // Reconcile if this active session is a parent that arrived or updated, or if it gained a confirmed parent.
                if let parentKey = findConfirmedParentLocked(
                    childRecord: updatedRecord,
                    parentSessionId: updatedRecord.parentSessionId,
                    candidateBotSlug: decoded.normalizedBotSlug
                ) {
                    activeSessions.removeValue(forKey: key)
                    let inserted = insertFoldedChildLocked(record: updatedRecord, parentKey: parentKey, reading: reading)
                    if inserted {
                        foldedChanged += 1
                        outcome = .acceptedFolded(child: key, parent: parentKey)
                    } else {
                        activeSessions[key] = updatedRecord
                        outcome = .acceptedActive(key)
                    }
                } else {
                    let newlyFolded = reconcileChildrenForParentLocked(parentKey: key, reading: reading)
                    foldedChanged += newlyFolded
                    outcome = .acceptedActive(key)
                }
            } else {
                if isGenerationTransition, existingFolded != nil {
                    foldedChildren.removeValue(forKey: key)
                    foldedChanged += 1
                }
                guard let placed = placeRecordWithParentRulesLocked(
                    record: updatedRecord,
                    decoded: decoded,
                    existingBuffered: isGenerationTransition ? nil : existingBuffered,
                    reading: reading
                ) else {
                    return SessionIngestResult(
                        outcome: .rejected(.capacityExceeded),
                        handshake: .notAttempted,
                        snapshot: buildSnapshotLocked(reading: reading, context: context)
                    )
                }
                outcome = placed.outcome
                foldedChanged += placed.foldedDelta
            }

            // Clear old disconnect watermark only when a fresh accepted non-legacy event arrives after disconnect.
            if !legacyIsolated,
               let discWall = disconnectedAtWallMs[event.harness],
               event.occurredAtMs > discWall {
                disconnectedAtWallMs.removeValue(forKey: event.harness)
            }

            recordDedupLocked(decoded: decoded, dedupKey: dedupKey, fpKey: fpKey, reading: reading)
            let hs = evaluateAndRecordHandshakeLocked(decoded: decoded)

            let snap = buildSnapshotLocked(reading: reading, context: context)
            return SessionIngestResult(
                outcome: outcome,
                handshake: hs,
                foldedCountChanged: foldedChanged,
                snapshot: snap
            )
        }

        if result.isAccepted {
            notifyChangeOutsideLock(result.snapshot)
        }
        return result
    }

    // MARK: - Legacy Sync, Workspace, Interaction & Speech Overlays (Never Overwrite Asking)

    /// Applies legacy Orca `sync` without ever overwriting, downgrading, or clearing any `asking` session
    /// or touching non-Orca harnesses.
    @discardableResult
    public func applySync(
        _ sync: LegacySyncPayload,
        context: SnapshotContext = .default
    ) -> Snapshot {
        applySync(sync, reading: clock.now(), context: context)
    }

    /// Grace period (ms) after a session's last v2 event before an authenticated `sync` omission counts as a miss.
    /// Protects freshly started sessions and in-flight races against `sync` snapshots taken before turn start.
    public static let syncReconcileGraceAfterEventMs: Int64 = 10_000
    /// Extended grace period (ms) for `asking` sessions before `sync` omission counts toward reconciliation,
    /// protecting newly triggered user-prompt states that have not yet appeared in `agents.list`.
    public static let syncAskingReconcileGraceAfterEventMs: Int64 = 60_000
    /// Minimum continuous spacing (ms) between two `sync` omissions to count as distinct consecutive polls
    /// (matches the plugin's 10s reconcile interval with jitter headroom).
    public static let syncReconcileMinMissSpacingMs: Int64 = 8_000
    /// Consecutive distinct `sync` omissions required before reconciling a generation-bound `.orca` `working`
    /// session whose completion event was lost (tolerates single transient `agents.list` failures).
    public static let syncReconcileConsecutiveMissThreshold: Int = 2
    /// Consecutive distinct `sync` omissions required after `syncAskingReconcileGraceAfterEventMs`
    /// before reconciling a stale/ghost `.orca` `asking` session whose completion event was lost.
    public static let syncAskingReconcileConsecutiveMissThreshold: Int = 3

    private func applySync(
        _ sync: LegacySyncPayload,
        reading: SessionClockReading,
        context: SnapshotContext
    ) -> Snapshot {
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            guard acceptsLegacyOrcaUpdates, sync.source == .orca, sync.provenance.isAuthenticated, !sync.isSimulated else {
                return buildSnapshotLocked(reading: reading, context: context)
            }

            let baseWallMs = sync.occurredAtMs ?? reading.wallMs
            let syncAgeMs = SessionMath.saturatingSub(reading.wallMs, baseWallMs)
            guard syncAgeMs >= -limits.maxFutureSkewMs && syncAgeMs <= limits.maxEventAgeMs else {
                return buildSnapshotLocked(reading: reading, context: context)
            }
            guard baseWallMs >= (lastOrcaObservationMs ?? .min) else {
                return buildSnapshotLocked(reading: reading, context: context)
            }
            lastOrcaObservationMs = baseWallMs
            let syncObservationCont = SessionMath.saturatingSub(reading.continuousMs, max(0, syncAgeMs))

            if sync.focusedBotProvided {
                focusedOrcaBot = sync.focusedBot.flatMap { BotIdNormalizer.canonicalOrcaBotSlug(from: $0) }
            } else if let focused = sync.focusedBot,
                      let norm = BotIdNormalizer.canonicalOrcaBotSlug(from: focused) {
                focusedOrcaBot = norm
            }
            if let engaged = sync.engagedBots {
                var merged: [String: Int64] = [:]
                for (botId, tsMs) in engaged {
                    guard let norm = BotIdNormalizer.canonicalOrcaBotSlug(from: botId) else { continue }
                    merged[norm] = max(merged[norm] ?? 0, tsMs)
                }
                engagedOrcaBots = merged
            }

            var syncedActiveSessionKeys: Set<SessionKey> = []
            var syncedWildcardBotIds: Set<String> = []
            for entry in sync.entries {
                guard let botId = BotIdNormalizer.canonicalOrcaBotSlug(from: entry.bot) else { continue }
                let urgency = UrgencyLevel.from(state: entry.state)
                let rawSession = entry.sessionId ?? "anon:sync:\(botId)"
                let key = SessionKey(harness: .orca, sessionId: rawSession, botNamespace: botId)

                if urgency == .working || urgency == .asking {
                    syncedActiveSessionKeys.insert(key)
                    if entry.sessionId == nil {
                        syncedWildcardBotIds.insert(botId)
                    }
                }

                // Renew an existing generation-bound working session BEFORE checking entry.occurredAtMs age:
                // Orca's `agents.list` reports `stateStartedAt` (fixed at turn start), so long-running tasks
                // (>180s or >600s) MUST anchor heartbeat renewal to this live `sync` observation time.
                // Note: `existing.urgency == .asking` is protected per-session (never overwritten by sync)
                // without blocking sibling `working` sessions on the same Bot from renewing.
                if let existing = activeSessions[key], existing.connectionId != nil {
                    if existing.urgency == .asking {
                        continue
                    }
                    if existing.urgency == .working && urgency == .working {
                        let refreshedExpires = SessionMath.saturatingAdd(syncObservationCont, urgency.ttlMs)
                        var renewed = existing
                        renewed.consecutiveSyncMisses = 0
                        renewed.lastSyncMissContinuousMs = nil
                        if refreshedExpires > (existing.expiresAtContinuousMs ?? 0) {
                            renewed.expiresAtContinuousMs = refreshedExpires
                        }
                        activeSessions[key] = renewed
                    }
                    continue
                }

                let entryWallMs = entry.occurredAtMs ?? baseWallMs
                let rawAgeMs = SessionMath.saturatingSub(reading.wallMs, entryWallMs)
                if rawAgeMs < -limits.maxFutureSkewMs {
                    continue
                }
                // For non-working entries or future-skewed entries, enforce maxEventAgeMs; for live active
                // working/asking sync entries whose `stateStartedAt` predates maxEventAgeMs (long task),
                // anchor TTL to `syncObservationCont` so already-running long tasks are still represented.
                if urgency != .working && urgency != .asking && rawAgeMs > limits.maxEventAgeMs {
                    continue
                }

                if let existing = activeSessions[key] {
                    if existing.urgency == .asking {
                        continue
                    }
                    if !existing.isFromSync && existing.wallOccurredAtMs >= entryWallMs {
                        continue
                    }
                }

                if urgency == .idle {
                    if let existing = activeSessions[key], existing.isFromSync, existing.urgency != .asking {
                        activeSessions.removeValue(forKey: key)
                    }
                    continue
                }

                if activeSessions[key] == nil && activeSessions.count >= limits.maxActiveSessions {
                    continue
                }

                let effectiveCont = (urgency == .working || urgency == .asking)
                    ? syncObservationCont
                    : SessionMath.saturatingSub(reading.continuousMs, max(0, rawAgeMs))
                let expiresCont = SessionMath.saturatingAdd(effectiveCont, urgency.ttlMs)
                guard expiresCont > reading.continuousMs else { continue }

                let syncedActivity: BotActivityKind? = {
                    if entry.state == .asking {
                        return .asking
                    }
                    if entry.state == .waiting || entry.state == .blocked {
                        return (activeSessions[key]?.activity == .asking) ? .asking : nil
                    }
                    return activeSessions[key]?.activity
                }()

                activeSessions[key] = SessionRecord(
                    key: key,
                    state: entry.state,
                    urgency: urgency,
                    activity: syncedActivity,
                    cwdBasename: activeSessions[key]?.cwdBasename,
                    turnId: entry.turnId ?? activeSessions[key]?.turnId,
                    seq: activeSessions[key]?.seq,
                    lastEventId: "sync:\(botId):\(baseWallMs)",
                    wallOccurredAtMs: entryWallMs,
                    effectiveContinuousMs: effectiveCont,
                    expiresAtContinuousMs: expiresCont,
                    parentSessionId: nil,
                    hostBinding: activeSessions[key]?.hostBinding,
                    displayName: entry.displayName ?? activeSessions[key]?.displayName,
                    outcome: activeSessions[key]?.outcome,
                    toolCount: activeSessions[key]?.toolCount,
                    bigTask: false,
                    summary: activeSessions[key]?.summary,
                    bubbleSource: activeSessions[key]?.bubbleSource,
                    summaryEventId: activeSessions[key]?.summaryEventId,
                    agentSayHoldUntilDone: activeSessions[key]?.agentSayHoldUntilDone ?? false,
                    turnToolCallIds: activeSessions[key]?.turnToolCallIds ?? [],
                    turnToolEventCount: activeSessions[key]?.turnToolEventCount ?? 0,
                    isFromSync: true,
                    connectionId: nil,
                    generation: nil,
                    isVerifiedGenerationEvent: false,
                    isLegacyIsolated: false
                )
            }

            // Unmarked legacy, partial and decoder-truncated snapshots supply positive evidence only.
            guard sync.isComplete else { return buildSnapshotLocked(reading: reading, context: context) }

            // 1) Prune stale sync-originated non-asking, non-generation-bound Orca sessions missing from sync.entries
            //    per session key (so same-Bot multi-session does not leak finished sibling sessions).
            let staleSyncKeys = activeSessions.compactMap { key, record -> SessionKey? in
                guard key.harness == .orca, record.isFromSync, !record.isStructuredWorker,
                      record.urgency != .asking, record.connectionId == nil,
                      !record.agentSayHoldUntilDone else {
                    return nil
                }
                guard let bot = key.botNamespace else { return nil }
                if syncedActiveSessionKeys.contains(key) || syncedWildcardBotIds.contains(bot) {
                    return nil
                }
                return key
            }
            for key in staleSyncKeys {
                if let removed = activeSessions.removeValue(forKey: key) {
                    _ = removeFoldedChildrenLocked(of: removed.key)
                }
            }

            // 2) Reconcile generation-bound `.orca` `working` / stale `asking` sessions whose completion (`done`) event was missed:
            //    - Never touches `done`, `failed`, or `isStructuredWorker` (`worker:*`) sessions.
            //    - For `asking`, uses an extended 60s grace + 3 consecutive misses so active or newly-triggered
            //      asking states are protected while disappeared ghost asking sessions don't linger for 600s.
            //    - Tolerates single transient `agents.list` errors and preserves the watchdog when `sync` stops arriving.
            var missingKeysToReconcile: [(SessionKey, SessionRecord)] = []
            for (key, var record) in activeSessions {
                guard key.harness == .orca,
                      !record.isFromSync,
                      !record.isStructuredWorker,
                      record.connectionId != nil,
                      !record.agentSayHoldUntilDone,
                      (record.urgency == .working || record.urgency == .asking),
                      let bot = key.botNamespace else {
                    continue
                }
                if syncedActiveSessionKeys.contains(key) || syncedWildcardBotIds.contains(bot) {
                    if record.consecutiveSyncMisses != 0 || record.lastSyncMissContinuousMs != nil {
                        record.consecutiveSyncMisses = 0
                        record.lastSyncMissContinuousMs = nil
                        activeSessions[key] = record
                    }
                    continue
                }
                let graceMs = (record.urgency == .asking)
                    ? Self.syncAskingReconcileGraceAfterEventMs
                    : Self.syncReconcileGraceAfterEventMs
                // Respect grace period after last v2 event (avoids racing newly started or actively tool-calling sessions).
                guard SessionMath.saturatingSub(syncObservationCont, record.effectiveContinuousMs) >= graceMs else {
                    continue
                }
                // Enforce minimum spacing between distinct sync polls so bursty/back-to-back syncs count as at most 1 miss.
                if let lastMiss = record.lastSyncMissContinuousMs,
                   SessionMath.saturatingSub(syncObservationCont, lastMiss) < Self.syncReconcileMinMissSpacingMs {
                    continue
                }
                let missThreshold = (record.urgency == .asking)
                    ? Self.syncAskingReconcileConsecutiveMissThreshold
                    : Self.syncReconcileConsecutiveMissThreshold
                record.consecutiveSyncMisses += 1
                record.lastSyncMissContinuousMs = syncObservationCont
                if record.consecutiveSyncMisses >= missThreshold {
                    missingKeysToReconcile.append((key, record))
                } else {
                    activeSessions[key] = record
                }
            }
            for (key, record) in missingKeysToReconcile {
                if let removed = activeSessions.removeValue(forKey: key) {
                    _ = removeFoldedChildrenLocked(of: removed.key)
                }
                // Record an `.expired` tombstone anchored at the old turn's wall timestamp so older stale replays
                // are rejected while any genuinely newer turn on the same `sessionId` is accepted immediately.
                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: record.wallOccurredAtMs,
                    turnId: record.turnId,
                    seq: record.seq,
                    reason: .expired,
                    connectionId: record.connectionId,
                    generation: record.generation,
                    reading: reading
                )
            }

            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    /// True strictly when `.orca` was explicitly disconnected or uninstalled by the user
    /// and has not yet begun a new pending handshake or verified connection.
    /// Cold-start `pendingHandshake` returns `false`.
    public var isOrcaExplicitlyDisconnected: Bool {
        queue.sync { orcaExplicitlyDisconnected }
    }

    /// Clears ONLY derived `.orca` structured worker sessions without affecting other harnesses
    /// or non-worker `.orca` sessions (e.g. Home Chat / asking).
    @discardableResult
    public func clearStructuredOrcaWorkers(
        context: SnapshotContext = .default
    ) -> (snapshot: Snapshot, changed: Bool) {
        let reading = clock.now()
        let result: (Snapshot, Bool) = queue.sync {
            let sweep = sweepLocked(reading: reading, context: context, forceWake: false)
            var changed = (sweep.expiredSessions > 0
                || sweep.expiredFoldedChildren > 0
                || sweep.promotedBufferedChildren > 0)
            let workerKeys = activeSessions.compactMap { key, record -> SessionKey? in
                (key.harness == .orca && record.isStructuredWorker) ? key : nil
            }
            for key in workerKeys {
                activeSessions.removeValue(forKey: key)
                changed = true
            }
            return (buildSnapshotLocked(reading: reading, context: context), changed)
        }
        if result.1 {
            notifyChangeOutsideLock(result.0)
        }
        return result
    }

    /// Reconciles active local Orca structured workers attributed to their reliable dispatching Bots.
    /// - Refuses writes and clears residual derived sessions while `.orca` is explicitly disconnected/uninstalled.
    /// - Never mutates or forges Orca plugin handshake state (`connections[.orca]`).
    /// - Never overwrites non-worker sessions (e.g. Home Chat / `asking` sessions).
    /// - Keeps each active worker fresh while genuinely running; transitions ended workers cleanly
    ///   to `.done` (succeeded), `.failed` (failed), or removes them immediately (stopped/abandoned/resting/expired).
    /// - Returns `(snapshot, changed)` so periodic polls avoid unnecessary UI redraws when unchanged.
    @discardableResult
    public func reconcileStructuredOrcaWorkers(
        activeWorkers: [OrcaStructuredWorkerRecord],
        terminalOutcomesByDispatchId: [String: OrcaStructuredWorkerTerminalOutcome] = [:],
        hostBinding: HostBinding? = nil,
        context: SnapshotContext = .default
    ) -> (snapshot: Snapshot, changed: Bool) {
        let reading = clock.now()
        let effectiveBinding = hostBinding ?? HostBinding(
            bundleId: WindowTrackerCore.orcaBundleID,
            pid: nil,
            startedAtMs: nil,
            confidence: .bundleOnly,
            verified: true
        )

        let result: (Snapshot, Bool) = queue.sync {
            let sweep = sweepLocked(reading: reading, context: context, forceWake: false)
            var changed = (sweep.expiredSessions > 0
                || sweep.expiredFoldedChildren > 0
                || sweep.promotedBufferedChildren > 0)

            // Reject all structured-worker injection while Orca is explicitly disconnected or uninstalled.
            if orcaExplicitlyDisconnected {
                let staleWorkerKeys = activeSessions.compactMap { key, record -> SessionKey? in
                    (key.harness == .orca && record.isStructuredWorker) ? key : nil
                }
                for key in staleWorkerKeys {
                    activeSessions.removeValue(forKey: key)
                    changed = true
                }
                return (buildSnapshotLocked(reading: reading, context: context), changed)
            }

            var activeKeyToWorker: [SessionKey: OrcaStructuredWorkerRecord] = [:]
            for worker in activeWorkers {
                guard let botSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: worker.botId),
                      BotRegistry.isPersistable(botId: botSlug),
                      !BotIdNormalizer.isGroupBotSlug(botSlug) else {
                    continue
                }
                let key = SessionKey(harness: .orca, sessionId: worker.sessionId, botNamespace: botSlug)
                if let prev = activeKeyToWorker[key] {
                    if worker.occurredAtMs >= prev.occurredAtMs {
                        activeKeyToWorker[key] = worker
                    }
                } else {
                    activeKeyToWorker[key] = worker
                }
            }

            // 1. Upsert / refresh currently running structured workers.
            for (key, worker) in activeKeyToWorker {
                let refreshedExpires = SessionMath.saturatingAdd(reading.continuousMs, UrgencyLevel.working.ttlMs)
                if var existing = activeSessions[key] {
                    // Never clobber an active non-worker session (e.g. Home Chat or asking).
                    guard existing.isStructuredWorker else { continue }
                    let wasWorking = (existing.urgency == .working)
                    let dispatchChanged = (existing.turnId != worker.dispatchId)
                    existing.state = .working
                    existing.urgency = .working
                    existing.activity = nil
                    existing.cwdBasename = nil
                    existing.turnId = worker.dispatchId
                    existing.outcome = nil
                    existing.lastEventId = "worker:\(worker.dispatchId):\(reading.wallMs)"
                    existing.wallOccurredAtMs = max(existing.wallOccurredAtMs, worker.occurredAtMs)
                    existing.effectiveContinuousMs = reading.continuousMs
                    existing.expiresAtContinuousMs = max(existing.expiresAtContinuousMs ?? 0, refreshedExpires)
                    existing.hostBinding = effectiveBinding
                    activeSessions[key] = existing
                    if !wasWorking || dispatchChanged {
                        changed = true
                    }
                } else {
                    guard activeSessions.count < limits.maxActiveSessions else { continue }
                    let displayName = key.botNamespace.flatMap { context.orcaBotDisplayNames[$0] ?? context.orcaBotDisplayNames["\(HarnessIdNormalizer.orcaEntityPrefix)\($0)"] }
                    activeSessions[key] = SessionRecord(
                        key: key,
                        state: .working,
                        urgency: .working,
                        activity: nil,
                        cwdBasename: nil,
                        turnId: worker.dispatchId,
                        seq: nil,
                        lastEventId: "worker:\(worker.dispatchId):\(reading.wallMs)",
                        wallOccurredAtMs: max(1, worker.occurredAtMs),
                        effectiveContinuousMs: reading.continuousMs,
                        expiresAtContinuousMs: refreshedExpires,
                        parentSessionId: nil,
                        hostBinding: effectiveBinding,
                        displayName: displayName,
                        outcome: nil,
                        toolCount: nil,
                        bigTask: false,
                        isFromSync: false,
                        connectionId: nil,
                        generation: nil,
                        isVerifiedGenerationEvent: false,
                        isLegacyIsolated: false,
                        isStructuredWorker: true
                    )
                    changed = true
                }
            }

            // 2. Transition previously active structured workers that left the active set.
            let endedKeys = activeSessions.compactMap { key, record -> SessionKey? in
                guard record.isStructuredWorker, record.urgency == .working else { return nil }
                return activeKeyToWorker[key] == nil ? key : nil
            }
            for key in endedKeys {
                guard var record = activeSessions[key] else { continue }
                let outcome = record.turnId.flatMap { terminalOutcomesByDispatchId[$0] } ?? .cancelledOrStopped
                _ = removeFoldedChildrenLocked(of: key)
                switch outcome {
                case .succeeded:
                    record.state = .done
                    record.urgency = .done
                    record.outcome = .success
                    record.lastEventId = "worker-done:\(record.turnId ?? key.sessionId):\(reading.wallMs)"
                    record.wallOccurredAtMs = max(record.wallOccurredAtMs, reading.wallMs)
                    record.effectiveContinuousMs = reading.continuousMs
                    record.expiresAtContinuousMs = SessionMath.saturatingAdd(reading.continuousMs, UrgencyLevel.done.ttlMs)
                    activeSessions[key] = record
                    changed = true
                case .failed:
                    record.state = .failed
                    record.urgency = .failed
                    record.outcome = .failure
                    record.lastEventId = "worker-fail:\(record.turnId ?? key.sessionId):\(reading.wallMs)"
                    record.wallOccurredAtMs = max(record.wallOccurredAtMs, reading.wallMs)
                    record.effectiveContinuousMs = reading.continuousMs
                    record.expiresAtContinuousMs = SessionMath.saturatingAdd(reading.continuousMs, UrgencyLevel.failed.ttlMs)
                    activeSessions[key] = record
                    changed = true
                case .cancelledOrStopped:
                    activeSessions.removeValue(forKey: key)
                    changed = true
                }
            }

            let snap = buildSnapshotLocked(reading: reading, context: context)
            return (snap, changed)
        }

        if result.1 {
            notifyChangeOutsideLock(result.0)
        }
        return result
    }

    @discardableResult
    public func applyWorkspaceChanged(
        _ payload: LegacyWorkspaceChangedPayload,
        context: SnapshotContext = .default
    ) -> Snapshot {
        applyWorkspaceChanged(payload, reading: clock.now(), context: context)
    }

    private func applyWorkspaceChanged(
        _ payload: LegacyWorkspaceChangedPayload,
        reading: SessionClockReading,
        context: SnapshotContext
    ) -> Snapshot {
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            let observation = payload.occurredAtMs ?? reading.wallMs
            if acceptsLegacyOrcaUpdates, payload.source == .orca,
               observation >= (lastOrcaObservationMs ?? .min), observation <= SessionMath.saturatingAdd(reading.wallMs, limits.maxFutureSkewMs),
               payload.provenance.isAuthenticated,
               !payload.provenance.isSimulated,
               !payload.provenance.isReplay,
               let bot = payload.bot,
               let normBot = BotIdNormalizer.canonicalOrcaBotSlug(from: bot) {
                lastOrcaObservationMs = observation
                focusedOrcaBot = normBot
                engagedOrcaBots[normBot] = max(engagedOrcaBots[normBot] ?? 0, payload.occurredAtMs ?? reading.wallMs)
            }
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    /// Records a cross-bot handoff/interaction summary without touching any session state or `asking`.
    @discardableResult
    public func applyInteraction(
        _ interaction: StageInteraction,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let summary = InteractionSummary(from: interaction)
        return applyInteractionSummary(summary, context: context)
    }

    @discardableResult
    public func applyHandoff(
        id: String = UUID().uuidString,
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind = .handoff,
        summary: String = "",
        replySummary: String = "",
        durationSec: Double = 6.0,
        source: String = "snapshot",
        occurredAtMs: Int64? = nil,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let reading = clock.now()
        let startedAtMs = min(occurredAtMs ?? reading.wallMs, reading.wallMs)
        let clampedDurationMs = Int64((max(0.5, min(60.0, durationSec)) * 1000.0).rounded())
        let summaryModel = InteractionSummary(
            id: id,
            fromBot: BotIdNormalizer.normalizeInteractionEndpoint(fromBot) ?? fromBot,
            toBot: BotIdNormalizer.normalizeInteractionEndpoint(toBot) ?? toBot,
            kind: kind,
            summary: summary,
            replySummary: replySummary,
            source: source,
            startedAtMs: startedAtMs,
            expiresAtMs: SessionMath.saturatingAdd(startedAtMs, clampedDurationMs)
        )
        return applyInteractionSummary(summaryModel, reading: reading, context: context)
    }

    @discardableResult
    public func applyInteractionSummary(
        _ summary: InteractionSummary,
        context: SnapshotContext = .default
    ) -> Snapshot {
        applyInteractionSummary(summary, reading: clock.now(), context: context)
    }

    private func applyInteractionSummary(
        _ summary: InteractionSummary,
        reading: SessionClockReading,
        context: SnapshotContext
    ) -> Snapshot {
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            let remainingMs = max(0, SessionMath.saturatingSub(summary.expiresAtMs, reading.wallMs))
            if remainingMs > 0 {
                if activeInteractions[summary.id] == nil && activeInteractions.count >= limits.maxInteractions {
                    if let oldestKey = activeInteractions.min(by: { $0.value.insertOrder < $1.value.insertOrder })?.key {
                        activeInteractions.removeValue(forKey: oldestKey)
                    }
                }
                let order = takeInsertOrder()
                activeInteractions[summary.id] = InteractionRecord(
                    summary: summary,
                    expiresAtContinuousMs: SessionMath.saturatingAdd(reading.continuousMs, remainingMs),
                    insertOrder: order
                )
            }
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    /// Updates speech/TTS overlay metadata for a pet target without ever overwriting `asking` or any session state.
    @discardableResult
    public func applySpeechOverlay(
        target: PetTarget,
        isSpeaking: Bool,
        utteranceId: String? = nil,
        durationMs: Int64? = 15_000,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let reading = clock.now()
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            if !isSpeaking {
                speechOverlays.removeValue(forKey: target)
            } else {
                if speechOverlays[target] == nil && speechOverlays.count >= limits.maxSpeechOverlays {
                    if let oldest = speechOverlays.min(by: { $0.value.insertOrder < $1.value.insertOrder })?.key {
                        speechOverlays.removeValue(forKey: oldest)
                    }
                }
                let clampedDur = durationMs.map { max(100, $0) }
                let expCont = clampedDur.map { SessionMath.saturatingAdd(reading.continuousMs, $0) }
                let expWall = clampedDur.map { SessionMath.saturatingAdd(reading.wallMs, $0) }
                speechOverlays[target] = SpeechOverlayRecord(
                    target: target,
                    utteranceId: utteranceId,
                    expiresAtWallMs: expWall,
                    expiresAtContinuousMs: expCont,
                    insertOrder: takeInsertOrder()
                )
            }
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    @discardableResult
    public func clearSpeechOverlay(
        target: PetTarget,
        context: SnapshotContext = .default
    ) -> Snapshot {
        applySpeechOverlay(target: target, isSpeaking: false, context: context)
    }

    // MARK: - Handshake Lifecycle & Disconnection

    /// Moves a first-class harness into `pending_handshake` for a newly written integration connection ID.
    /// Rejects reusing either the current connection ID or any previously retired/superseded connection ID.
    /// Any prior connection ID is permanently added to `supersededConnectionIds` (bounded LRU).
    @discardableResult
    public func beginPendingHandshake(
        harness: HarnessID,
        connectionId: String,
        hookWrittenAtMs: Int64? = nil,
        note: String? = nil,
        clearPreviousGenerationSessions: Bool = false
    ) -> Bool {
        let trimmed = connectionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard harness.isFirstClass,
              !trimmed.isEmpty,
              trimmed.count <= StageProtocol.maxIdentifierLength,
              !BasenameSanitizer.containsUnsafeControl(trimmed),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
            return false
        }
        let reading = clock.now()
        let effectiveWrittenAt = hookWrittenAtMs ?? reading.wallMs
        return queue.sync {
            let supersededKey = Self.supersededConnectionKey(harness: harness, connectionId: trimmed)
            if supersededConnectionIds[supersededKey] != nil {
                return false
            }
            if let existing = connections[harness],
               let prevId = existing.connectionId {
                if prevId == trimmed {
                    return false
                }
                recordSupersededConnectionIdLocked(harness: harness, connectionId: prevId)
                let floor = max(
                    retiredGenerationFloorWallMs[harness] ?? Int64.min,
                    existing.hookWrittenAtMs ?? reading.wallMs,
                    reading.wallMs
                )
                retiredGenerationFloorWallMs[harness] = floor
            }
            let hadPreviousGeneration = (connections[harness]?.connectionId != nil)
                || (harnessGeneration[harness] ?? 0) > 0
                || (disconnectedAtWallMs[harness] != nil)
            let newGeneration = (harnessGeneration[harness] ?? 0) &+ 1
            harnessGeneration[harness] = newGeneration
            if clearPreviousGenerationSessions {
                clearHarnessRuntimeStateLocked(harness: harness, tombReason: .disconnected, reading: reading)
            } else if hadPreviousGeneration {
                purgeRetiredGenerationStateLocked(harness: harness, newGeneration: newGeneration, reading: reading)
            }
            if harness == .orca {
                lastOrcaObservationMs = nil
                orcaExplicitlyDisconnected = false
            }
            connections[harness] = ConnectionRecord(
                state: .pendingHandshake,
                connectionId: trimmed,
                hookWrittenAtMs: effectiveWrittenAt,
                lastHandshakeAtMs: nil,
                lastEventAtMs: nil,
                note: note ?? harness.trustInstruction ?? harness.integrationNote,
                errorCode: nil
            )
            return true
        }
    }

    public func markConnectionError(
        harness: HarnessID,
        errorCode: String,
        note: String? = nil
    ) {
        guard harness.isFirstClass else { return }
        queue.sync {
            var rec = connections[harness] ?? ConnectionRecord()
            rec.state = .error
            rec.errorCode = errorCode
            rec.note = note
            connections[harness] = rec
        }
    }

    /// Disconnects a harness, supersedes its connection ID, optionally clears/tombstones its sessions, and emits an updated snapshot.
    @discardableResult
    public func disconnect(
        harness: HarnessID,
        clearSessions: Bool = true,
        reason: DisconnectReason = .userDisconnected,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let reading = clock.now()
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            disconnectHarnessLocked(harness: harness, clearSessions: clearSessions, reason: reason, reading: reading)
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    @discardableResult
    public func disconnectAll(
        clearSessions: Bool = true,
        reason: DisconnectReason = .userDisconnected,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let reading = clock.now()
        let snap = queue.sync { () -> Snapshot in
            _ = sweepLocked(reading: reading, context: context, forceWake: false)
            for harness in HarnessID.allCases {
                disconnectHarnessLocked(harness: harness, clearSessions: clearSessions, reason: reason, reading: reading)
            }
            activeInteractions.removeAll()
            speechOverlays.removeAll()
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    /// Removes only the specified session IDs for `harness` (used by adapter lease reconciliation, expiry, and revocation)
    /// without touching other instances' sessions, other harnesses, or adding blocking tombstones.
    @discardableResult
    public func removeSessions(
        harness: HarnessID,
        sessionIds: [String],
        context: SnapshotContext = .default,
        notify: Bool = true,
        preserveTerminal: Bool = false
    ) -> Int {
        removeSessionsDetailed(
            harness: harness,
            sessionIds: sessionIds,
            context: context,
            notify: notify,
            preserveTerminal: preserveTerminal
        ).removedCount
    }

    /// Removes matching sessions and reports both actually removed IDs and any terminal IDs
    /// preserved for their store TTL so callers can keep lease ownership strictly in sync.
    @discardableResult
    public func removeSessionsDetailed(
        harness: HarnessID,
        sessionIds: [String],
        context: SnapshotContext = .default,
        notify: Bool = true,
        preserveTerminal: Bool = false
    ) -> (removedCount: Int, removedIds: [String], preservedTerminalIds: [String]) {
        let targets = Set(sessionIds)
        guard !targets.isEmpty else { return (0, [], []) }
        let reading = clock.now()
        var removedCount = 0
        var removedIdSet = Set<String>()
        var preservedIdSet = Set<String>()
        let snap = queue.sync { () -> Snapshot in
            var activeKeysToRemove: [SessionKey] = []
            for (key, record) in activeSessions where key.harness == harness && targets.contains(key.sessionId) {
                if preserveTerminal && (record.state == .done || record.state == .failed) {
                    preservedIdSet.insert(key.sessionId)
                    continue
                }
                activeKeysToRemove.append(key)
            }
            for key in activeKeysToRemove {
                if activeSessions.removeValue(forKey: key) != nil {
                    removedCount += 1
                    removedIdSet.insert(key.sessionId)
                    _ = removeFoldedChildrenLocked(of: key)
                }
            }
            var foldedKeysToRemove: [SessionKey] = []
            for (key, folded) in foldedChildren where key.harness == harness && targets.contains(key.sessionId) {
                if preserveTerminal && (folded.record.state == .done || folded.record.state == .failed) {
                    preservedIdSet.insert(key.sessionId)
                    continue
                }
                foldedKeysToRemove.append(key)
            }
            for key in foldedKeysToRemove {
                if foldedChildren.removeValue(forKey: key) != nil {
                    removedCount += 1
                    removedIdSet.insert(key.sessionId)
                }
            }
            let bufferedKeys = pendingParentBuffer.keys.filter { $0.harness == harness && targets.contains($0.sessionId) }
            for key in bufferedKeys {
                if pendingParentBuffer.removeValue(forKey: key) != nil {
                    removedCount += 1
                    removedIdSet.insert(key.sessionId)
                }
            }
            return buildSnapshotLocked(reading: reading, context: context)
        }
        if notify && removedCount > 0 {
            notifyChangeOutsideLock(snap)
        }
        let preserved = preservedIdSet.subtracting(removedIdSet).sorted()
        return (removedCount, removedIdSet.sorted(), preserved)
    }

    /// Updates projection mode ONLY; underlying Orca named-bot sessions remain isolated and untouched.
    @discardableResult
    public func setOrcaSplitNamedBots(
        _ split: Bool,
        context: SnapshotContext = .default
    ) -> Snapshot {
        let reading = clock.now()
        let snap = queue.sync { () -> Snapshot in
            orcaSplitNamedBots = split
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    /// Resets transient session, tombstone, dedup, and connection state.
    /// Intentionally preserves `orcaExplicitlyDisconnected` so resetting Stage defaults never bypasses
    /// an explicit user disconnect or hook uninstall; only an explicit reconnect (`beginPendingHandshake`)
    /// clears `orcaExplicitlyDisconnected`.
    @discardableResult
    public func resetAll(context: SnapshotContext = .default) -> Snapshot {
        let reading = clock.now()
        let snap = queue.sync { () -> Snapshot in
            activeSessions.removeAll()
            foldedChildren.removeAll()
            pendingParentBuffer.removeAll()
            dedupEntries.removeAll()
            dedupCountsByHarness.removeAll()
            fingerprintEntries.removeAll()
            sessionTombstones.removeAll()
            turnTombstones.removeAll()
            connections.removeAll()
            harnessGeneration.removeAll()
            supersededConnectionIds.removeAll()
            retiredGenerationFloorWallMs.removeAll()
            disconnectedAtWallMs.removeAll()
            activeInteractions.removeAll()
            speechOverlays.removeAll()
            focusedOrcaBot = nil
            engagedOrcaBots.removeAll()
            lastClockReading = reading
            return buildSnapshotLocked(reading: reading, context: context)
        }
        notifyChangeOutsideLock(snap)
        return snap
    }

    // MARK: - Sweep & Wake

    @discardableResult
    public func sweep(
        at reading: SessionClockReading? = nil,
        context: SnapshotContext = .default
    ) -> SweepReport {
        let expiredLeases = runLeaseExpirySweeper()
        let effectiveReading = reading ?? clock.now()
        let report = queue.sync {
            sweepLocked(reading: effectiveReading, context: context, forceWake: false)
        }
        drainPendingPaseoExpiryNotifications()
        if expiredLeases
            || report.expiredSessions > 0
            || report.expiredFoldedChildren > 0
            || report.promotedBufferedChildren > 0
            || report.expiredInteractions > 0
            || report.expiredSpeechOverlays > 0 {
            notifyChangeOutsideLock(report.snapshot)
        }
        return report
    }

    /// Immediately reconciles sleep-advancing TTLs, parent buffers, dedup caches, and tombstones after system wake.
    @discardableResult
    public func wake(
        at reading: SessionClockReading? = nil,
        context: SnapshotContext = .default
    ) -> SweepReport {
        _ = runLeaseExpirySweeper()
        let effectiveReading = reading ?? clock.now()
        let report = queue.sync {
            sweepLocked(reading: effectiveReading, context: context, forceWake: true)
        }
        drainPendingPaseoExpiryNotifications()
        notifyChangeOutsideLock(report.snapshot)
        return report
    }

    // MARK: - Read-Only Queries & Projections

    public func snapshot(context: SnapshotContext = .default) -> Snapshot {
        _ = runLeaseExpirySweeper()
        let reading = clock.now()
        return queue.sync {
            buildSnapshotLocked(reading: reading, context: context)
        }
    }

    public func connectionSnapshot(for harness: HarnessID) -> HarnessConnectionSnapshot {
        queue.sync {
            connections[harness]?.snapshot ?? HarnessConnectionSnapshot(state: .notConnected)
        }
    }

    public func currentConnectionId(for harness: HarnessID) -> String? {
        queue.sync {
            guard let conn = connections[harness],
                  conn.state == .pendingHandshake || conn.state == .connected else {
                return nil
            }
            return Self.normalizeConnectionId(conn.connectionId)
        }
    }

    public func currentGeneration(for harness: HarnessID) -> UInt64 {
        queue.sync { harnessGeneration[harness] ?? 0 }
    }

    public func isConnectionIdSuperseded(_ connectionId: String, for harness: HarnessID) -> Bool {
        guard let normalized = Self.normalizeConnectionId(connectionId) else { return false }
        return queue.sync {
            supersededConnectionIds[Self.supersededConnectionKey(harness: harness, connectionId: normalized)] != nil
        }
    }

    /// Validates and normalizes an event's host binding strictly (aligned with Track 04).
    /// Returns `nil` when unbound, missing a valid reverse-DNS bundle ID, or carrying a partial PID/start-time pair.
    public static func resolveStrictHostBinding(from event: Event) -> HostBinding? {
        guard let rawBundle = event.hostBundle,
              let validBundle = WindowTrackerCore.validateReverseDNSBundleId(rawBundle) else {
            return nil
        }
        let hasPid = event.hostPid != nil
        let hasStart = event.hostStartedAt != nil
        if hasPid != hasStart {
            return nil
        }
        if let pid = event.hostPid, let started = event.hostStartedAt {
            guard pid > 0, started > 0 else { return nil }
            return HostBinding(
                bundleId: validBundle,
                pid: pid,
                startedAtMs: started,
                confidence: .exactPID,
                verified: true
            )
        }
        return HostBinding(
            bundleId: validBundle,
            pid: nil,
            startedAtMs: nil,
            confidence: .bundleOnly,
            verified: true
        )
    }

    public func sessionSnapshot(for key: SessionKey) -> SessionSnapshot? {
        queue.sync {
            activeSessions[key]?.snapshot
        }
    }

    public func foldedChildren(for parentKey: SessionKey) -> [SessionSnapshot] {
        queue.sync {
            foldedChildren.values
                .filter { $0.parentKey == parentKey }
                .sorted { SessionAggregationPolicy.isHigherPriority($0.record.arbitrationKey, than: $1.record.arbitrationKey) }
                .map { $0.record.snapshot }
        }
    }

    public func pendingBufferedCount() -> Int {
        queue.sync { pendingParentBuffer.count }
    }

    public func hostBinding(for key: SessionKey) -> HostBinding? {
        queue.sync {
            activeSessions[key]?.hostBinding
        }
    }

    public func remainingTTLMs(for key: SessionKey, at reading: SessionClockReading? = nil) -> Int64? {
        let effective = reading ?? clock.now()
        return queue.sync {
            guard let exp = activeSessions[key]?.expiresAtContinuousMs else { return nil }
            return max(0, SessionMath.saturatingSub(exp, effective.continuousMs))
        }
    }

    public func speechOverlay(for target: PetTarget) -> SpeechOverlayState? {
        let reading = clock.now()
        return queue.sync {
            guard let rec = speechOverlays[target] else { return nil }
            if let exp = rec.expiresAtContinuousMs, exp <= reading.continuousMs {
                return nil
            }
            let suppressed = hasAskingForTargetLocked(target)
            return SpeechOverlayState(
                target: target,
                isSpeaking: true,
                utteranceId: rec.utteranceId,
                expiresAtMs: rec.expiresAtWallMs,
                suppressedByAsking: suppressed
            )
        }
    }

    public func focusedBotForOrca() -> String? {
        queue.sync { focusedOrcaBot }
    }

    public func metrics() -> SessionStoreMetrics {
        queue.sync {
            SessionStoreMetrics(
                activeSessionCount: activeSessions.count,
                foldedChildCount: foldedChildren.count,
                pendingParentBufferCount: pendingParentBuffer.count,
                dedupEntryCount: dedupEntries.count,
                fingerprintEntryCount: fingerprintEntries.count,
                sessionTombstoneCount: sessionTombstones.count,
                turnTombstoneCount: turnTombstones.count,
                supersededConnectionCount: supersededConnectionIds.count,
                activeInteractionCount: activeInteractions.count,
                activeSpeechOverlayCount: speechOverlays.count
            )
        }
    }

    public func bubbleProjection(
        for harness: HarnessID,
        context: SnapshotContext = .default
    ) -> HarnessBubbleProjection {
        let reading = clock.now()
        return queue.sync {
            let sessions = sortedSessionsLocked(for: harness)
            let top = sessions.first
            let urgency = top?.urgency ?? .idle
            let badgeCount = SessionAggregationPolicy.badgeCount(urgencies: sessions.map(\.urgency))
            let showBadge = SessionAggregationPolicy.shouldShowBadge(count: badgeCount)
            let badgeLabel = showBadge ? "×\(badgeCount)" : nil
            let basename = top.flatMap {
                BasenameSanitizer.sanitizeForBubble($0.cwdBasename, maxLength: limits.bubbleBasenameMaxLength)
            }
            let text = Self.formatBubbleText(
                urgency: urgency,
                basename: basename,
                badgeCount: badgeCount,
                language: context.language,
                maxBasenameLength: limits.bubbleBasenameMaxLength,
                summary: top?.summary,
                state: top?.state,
                activity: top?.activity,
                seed: top?.lastEventId
            )
            let target = PetTarget.harness(harness)
            let hasOverlay = speechOverlays[target].map { rec in
                rec.expiresAtContinuousMs.map { $0 > reading.continuousMs } ?? true
            } ?? false
            let suppressed = hasOverlay && urgency == .asking
            let interactionCount = activeInteractions.values.filter {
                $0.expiresAtContinuousMs > reading.continuousMs
            }.count
            return HarnessBubbleProjection(
                harness: harness,
                urgency: urgency,
                badgeCount: badgeCount,
                shouldShowBadge: showBadge,
                badgeLabel: badgeLabel,
                sanitizedBasename: basename,
                bubbleText: text,
                speechOverlayActive: hasOverlay && !suppressed,
                speechSuppressedByAsking: suppressed,
                activeInteractionCount: interactionCount
            )
        }
    }

    /// Formats a compact bubble label using a sanitized summary (priority over defaults),
    /// natural status phrasing (distinguishing explicit `asking` from `waiting`-only), and sanitized basename
    /// capped at `maxBasenameLength` (default 24).
    public static func formatBubbleText(
        urgency: UrgencyLevel,
        basename: String?,
        badgeCount: Int,
        language: StageLanguage,
        maxBasenameLength: Int = BasenameSanitizer.defaultBubbleMaxLength,
        summary: String? = nil,
        state: AgentEventState? = nil,
        activity: BotActivityKind? = nil,
        seed: String? = nil
    ) -> String? {
        guard urgency.isActive else { return nil }
        let badge = SessionAggregationPolicy.shouldShowBadge(count: badgeCount) ? "×\(badgeCount)" : nil

        // Prefer sanitized upstream summary directly (no rigid "完成 · " prefix).
        if let cleanSummary = BubbleLineSanitizer.sanitize(summary, maxLength: BubbleLineSanitizer.defaultMaxLength) {
            if let badge {
                return "\(cleanSummary) · \(badge)"
            }
            return cleanSummary
        }

        let cleanBase = BasenameSanitizer.sanitizeForBubble(basename, maxLength: maxBasenameLength)
        var parts: [String] = []

        switch urgency {
        case .asking:
            let isWaitingOnly = (state == .waiting || state == .blocked) && activity != .asking
            if isWaitingOnly {
                parts.append(language == .zh ? "等待响应中" : "Waiting")
            } else {
                parts.append(language == .zh ? "等你确认" : "Needs you")
            }
            if let cleanBase {
                parts.append(cleanBase)
            }
        case .done:
            if activity == .proud {
                let pool = language == .zh
                    ? ["大活顺利拿下！", "这一波全部搞定！"]
                    : ["Big one wrapped up!", "Nailed the whole run!"]
                parts.append(pickBubblePhrase(from: pool, salt: "proud", seed: seed))
            } else if let cleanBase {
                parts.append(language == .zh ? "搞定了" : "All set")
                parts.append(cleanBase)
            } else {
                let pool = language == .zh
                    ? ["这一轮搞定了", "处理完啦", "这边收工了"]
                    : ["All wrapped up", "Finished this pass", "Done on my end"]
                parts.append(pickBubblePhrase(from: pool, salt: "done", seed: seed))
            }
        case .failed:
            let pool = language == .zh
                ? ["这边卡住了，看一眼？", "运行出错了"]
                : ["Hit a snag here", "Run failed"]
            parts.append(pickBubblePhrase(from: pool, salt: "failed", seed: seed))
            if let cleanBase {
                parts.append(cleanBase)
            }
        case .working:
            parts.append(language == .zh ? "处理中" : "Working")
            if let cleanBase {
                parts.append(cleanBase)
            }
        case .idle:
            return nil
        }

        if let badge {
            parts.append(badge)
        }
        return parts.joined(separator: " · ")
    }

    private static func pickBubblePhrase(from pool: [String], salt: String, seed: String?) -> String {
        guard !pool.isEmpty else { return "" }
        guard let seed, !seed.isEmpty, pool.count > 1 else {
            return pool[0]
        }
        let idx = Int(StableHash.fnv1a64("\(salt)|\(seed)") % UInt64(pool.count))
        return pool[idx]
    }

    // MARK: - Private State Machine Helpers (Called Only on `queue`)

    private func sweepLocked(
        reading: SessionClockReading,
        context: SnapshotContext,
        forceWake: Bool
    ) -> SweepReport {
        let detectedSleepGap: Bool = {
            if let prevUp = lastClockReading.uptimeMs, let curUp = reading.uptimeMs {
                let contDelta = SessionMath.saturatingSub(reading.continuousMs, lastClockReading.continuousMs)
                let upDelta = SessionMath.saturatingSub(curUp, prevUp)
                return (contDelta - upDelta) > limits.sleepGapThresholdMs
            }
            return forceWake && SessionMath.saturatingSub(reading.continuousMs, lastClockReading.continuousMs) > limits.sleepGapThresholdMs
        }()
        lastClockReading = reading

        // 1. Prune already-expired caches first so SweepReport accurately reports all pruned entries.
        let prunedDedup = pruneDedupLocked(reading: reading)
        let prunedFingerprints = pruneFingerprintsLocked(reading: reading)
        let prunedTombstones = pruneTombstonesLocked(reading: reading)
        let expiredInteractions = pruneInteractionsLocked(reading: reading)
        let expiredSpeech = pruneSpeechOverlaysLocked(reading: reading)

        // 2. Expire active sessions so slots open up before buffered child promotion.
        var expiredSessions = 0
        var expiredFolded = 0
        var expiredParentKeys: [SessionKey] = []

        for (key, record) in activeSessions {
            if let exp = record.expiresAtContinuousMs, exp <= reading.continuousMs {
                expiredParentKeys.append(key)
                let tombReason: TombstoneReason = (record.urgency == .done || record.urgency == .failed)
                    ? Self.tombstoneReason(for: record.urgency)
                    : .expired
                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: record.wallOccurredAtMs,
                    turnId: record.turnId,
                    seq: record.seq,
                    reason: tombReason,
                    connectionId: record.connectionId,
                    generation: record.generation,
                    reading: reading
                )
                if (record.urgency == .done || record.urgency == .failed),
                   let turnId = record.turnId, !turnId.isEmpty {
                    recordTurnTombstoneLocked(
                        sessionCanonicalKey: key.canonicalKey,
                        turnId: turnId,
                        wallMs: record.wallOccurredAtMs,
                        reason: tombReason,
                        generation: record.generation,
                        reading: reading
                    )
                }
            }
        }
        let expiredPaseoSessionIds = expiredParentKeys
            .filter { $0.harness == .paseo }
            .map { $0.sessionId }
        if !expiredPaseoSessionIds.isEmpty {
            pendingExpiredPaseoSessionIds.formUnion(expiredPaseoSessionIds)
        }
        for key in expiredParentKeys {
            activeSessions.removeValue(forKey: key)
            expiredSessions += 1
            expiredFolded += removeFoldedChildrenLocked(of: key)
        }

        // 3. Expire folded children independently by their own TTL (or orphaned parent).
        let expiredFoldedKeys = foldedChildren.compactMap { key, folded -> SessionKey? in
            if activeSessions[folded.parentKey] == nil {
                return key
            }
            if let exp = folded.record.expiresAtContinuousMs, exp <= reading.continuousMs {
                return key
            }
            return nil
        }
        for key in expiredFoldedKeys {
            if let removed = foldedChildren.removeValue(forKey: key) {
                expiredFolded += 1
                if let exp = removed.record.expiresAtContinuousMs, exp <= reading.continuousMs {
                    let tombReason: TombstoneReason = (removed.record.urgency == .done || removed.record.urgency == .failed)
                        ? Self.tombstoneReason(for: removed.record.urgency)
                        : .expired
                    recordSessionTombstoneLocked(
                        key: key,
                        wallMs: removed.record.wallOccurredAtMs,
                        turnId: removed.record.turnId,
                        seq: removed.record.seq,
                        reason: tombReason,
                        connectionId: removed.record.connectionId,
                        generation: removed.record.generation,
                        reading: reading
                    )
                    if (removed.record.urgency == .done || removed.record.urgency == .failed),
                       let turnId = removed.record.turnId, !turnId.isEmpty {
                        recordTurnTombstoneLocked(
                            sessionCanonicalKey: key.canonicalKey,
                            turnId: turnId,
                            wallMs: removed.record.wallOccurredAtMs,
                            reason: tombReason,
                            generation: removed.record.generation,
                            reading: reading
                        )
                    }
                }
            }
        }

        // 4. Drain 500ms pending parent buffer (fold if parent now exists; otherwise promote if not expired and capacity permits).
        var promotedCount = 0
        let dueBufferKeys = pendingParentBuffer
            .filter { $0.value.bufferExpiresAtContinuousMs <= reading.continuousMs }
            .sorted {
                if $0.value.firstBufferedAtContinuousMs != $1.value.firstBufferedAtContinuousMs {
                    return $0.value.firstBufferedAtContinuousMs < $1.value.firstBufferedAtContinuousMs
                }
                return $0.key.canonicalKey < $1.key.canonicalKey
            }
            .map(\.key)

        for key in dueBufferKeys {
            guard let pending = pendingParentBuffer.removeValue(forKey: key) else { continue }
            if isRetiredRecordLocked(pending.record) {
                continue
            }
            if let exp = pending.record.expiresAtContinuousMs, exp <= reading.continuousMs {
                let tombReason: TombstoneReason = (pending.record.urgency == .done || pending.record.urgency == .failed)
                    ? Self.tombstoneReason(for: pending.record.urgency)
                    : .expired
                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: pending.record.wallOccurredAtMs,
                    turnId: pending.record.turnId,
                    seq: pending.record.seq,
                    reason: tombReason,
                    connectionId: pending.record.connectionId,
                    generation: pending.record.generation,
                    reading: reading
                )
                if (pending.record.urgency == .done || pending.record.urgency == .failed),
                   let turnId = pending.record.turnId, !turnId.isEmpty {
                    recordTurnTombstoneLocked(
                        sessionCanonicalKey: key.canonicalKey,
                        turnId: turnId,
                        wallMs: pending.record.wallOccurredAtMs,
                        reason: tombReason,
                        generation: pending.record.generation,
                        reading: reading
                    )
                }
                expiredSessions += 1
                continue
            }
            if let parentKey = findConfirmedParentLocked(
                childRecord: pending.record,
                parentSessionId: pending.parentSessionId,
                candidateBotSlug: pending.candidateBotSlug
            ) {
                _ = insertFoldedChildLocked(record: pending.record, parentKey: parentKey, reading: reading)
                continue
            }
            if activeSessions.count < limits.maxActiveSessions {
                activeSessions[key] = pending.record
                promotedCount += 1
                _ = reconcileChildrenForParentLocked(parentKey: key, reading: reading)
            }
        }

        let snap = buildSnapshotLocked(reading: reading, context: context)
        return SweepReport(
            sweptAtWallMs: reading.wallMs,
            sweptAtContinuousMs: reading.continuousMs,
            detectedSleepGap: detectedSleepGap,
            expiredSessions: expiredSessions,
            expiredFoldedChildren: expiredFolded,
            expiredPaseoSessionIds: expiredPaseoSessionIds,
            promotedBufferedChildren: promotedCount,
            prunedDedupEntries: prunedDedup,
            prunedFingerprints: prunedFingerprints,
            prunedTombstones: prunedTombstones,
            expiredInteractions: expiredInteractions,
            expiredSpeechOverlays: expiredSpeech,
            snapshot: snap
        )
    }

    private func evaluateGenerationGateLocked(
        decoded: DecodedAgentStatus,
        reading: SessionClockReading
    ) -> GenerationGateDecision {
        let event = decoded.event
        let harness = event.harness
        let incomingConn = Self.normalizeConnectionId(event.connectionId)
        let conn = connections[harness]
        let expectedConn: String? = {
            guard let conn, conn.state == .pendingHandshake || conn.state == .connected else {
                return nil
            }
            return Self.normalizeConnectionId(conn.connectionId)
        }()

        // 1. Any retired/superseded connection ID is permanently rejected with zero side effects.
        if let incomingConn,
           supersededConnectionIds[Self.supersededConnectionKey(harness: harness, connectionId: incomingConn)] != nil {
            return .reject(reason: .supersededConnectionId, handshake: .rejectedSupersededConnectionId)
        }

        // 2. When a harness connection is in error state, reject connection-bearing events.
        if conn?.state == .error, let incomingConn {
            if let currentConn = Self.normalizeConnectionId(conn?.connectionId), incomingConn == currentConn {
                return .reject(reason: .disconnected, handshake: .rejectedNoPendingConnection)
            }
            return .reject(reason: .mismatchedConnectionId, handshake: .rejectedMismatchedConnectionId)
        }

        // 3. When a current generation is known (pendingHandshake or connected):
        if let expectedConn {
            if let incomingConn {
                guard incomingConn == expectedConn else {
                    return .reject(reason: .mismatchedConnectionId, handshake: .rejectedMismatchedConnectionId)
                }
                if let writtenAt = conn?.hookWrittenAtMs, event.occurredAtMs < writtenAt {
                    return .reject(reason: .preHookTimestamp, handshake: .rejectedPreHookTimestamp)
                }
                let effectiveConn = decoded.isEligibleForHandshake ? expectedConn : nil
                let effectiveGen = decoded.isEligibleForHandshake ? harnessGeneration[harness] : nil
                return .allow(
                    effectiveKey: event.sessionKey,
                    effectiveConnectionId: effectiveConn,
                    effectiveGeneration: effectiveGen,
                    legacyIsolated: false
                )
            }

            // Missing connection_id while a current generation is known:
            // - `bubble_source == .agentSay` (`StageHelper say` / MCP `stage_say`) is a persona-bubble latch,
            //   not a hook lifecycle transition or handshake proof. Allow it without requiring callers to know
            //   the internal generation connection_id (never verifies handshake or mutates generation).
            if event.bubbleSource == .agentSay {
                return .allow(
                    effectiveKey: event.sessionKey,
                    effectiveConnectionId: nil,
                    effectiveGeneration: nil,
                    legacyIsolated: false
                )
            }
            // - Strict v2 events are rejected (must not silently share or mutate current generation).
            // - Legacy v1 payloads are isolated in a separate unverified compatibility lane and never verify handshake.
            guard decoded.protocolVersion == .v1 else {
                return .reject(reason: .missingConnectionId, handshake: .rejectedMissingConnectionId)
            }
            if let discWall = disconnectedAtWallMs[harness], event.occurredAtMs <= discWall {
                return .reject(reason: .disconnected, handshake: .rejectedNotEligible)
            }
            return .allow(
                effectiveKey: Self.legacyIsolatedSessionKey(from: event.sessionKey),
                effectiveConnectionId: nil,
                effectiveGeneration: nil,
                legacyIsolated: true
            )
        }

        // 4. No active current generation (notConnected):
        if let discWall = disconnectedAtWallMs[harness] {
            // After an explicit disconnect, reject any stale timestamp or unregistered connection_id until a new generation begins.
            if incomingConn != nil {
                return .reject(reason: .disconnected, handshake: .rejectedNoPendingConnection)
            }
            if event.occurredAtMs <= discWall {
                return .reject(reason: .disconnected, handshake: .rejectedNotEligible)
            }
        }
        if let floor = retiredGenerationFloorWallMs[harness], incomingConn != nil, event.occurredAtMs <= floor {
            return .reject(reason: .supersededConnectionId, handshake: .rejectedSupersededConnectionId)
        }

        return .allow(
            effectiveKey: event.sessionKey,
            effectiveConnectionId: nil,
            effectiveGeneration: nil,
            legacyIsolated: false
        )
    }

    private func validateAgainstExisting(
        incoming: Event,
        incomingUrgency: UrgencyLevel,
        incomingIsEligible: Bool,
        incomingConnectionId: String?,
        incomingGeneration: UInt64?,
        current: SessionRecord,
        canonicalKey: String,
        reading: SessionClockReading
    ) -> SessionRejectReason? {
        // A newer verified generation supersedes any older generation's session cleanly.
        if Self.isGenerationTransition(
            existingConnectionId: current.connectionId,
            existingGeneration: current.generation,
            incomingConnectionId: incomingConnectionId,
            incomingGeneration: incomingGeneration
        ) {
            return nil
        }

        // Protect generation-bound sessions from connectionless or unverified overwrite attempts.
        if current.connectionId != nil && incomingConnectionId == nil {
            return .missingConnectionId
        }
        if current.isVerifiedGenerationEvent && !incomingIsEligible {
            return .unverifiedEvent
        }

        let isIncomingTerminal = (incomingUrgency == .idle || incomingUrgency == .done || incomingUrgency == .failed)

        // Old-turn end protection: a terminal event for a different turn must not terminate the active turn.
        if let curTurn = current.turnId, !curTurn.isEmpty,
           let inTurn = incoming.turnId, !inTurn.isEmpty,
           curTurn != inTurn {
            if isIncomingTerminal {
                recordTurnTombstoneLocked(
                    sessionCanonicalKey: canonicalKey,
                    turnId: inTurn,
                    wallMs: incoming.occurredAtMs,
                    reason: Self.tombstoneReason(for: incomingUrgency),
                    generation: incomingGeneration,
                    reading: reading
                )
                return .oldTurnEnded
            }
            if incoming.occurredAtMs < current.wallOccurredAtMs {
                return .lateEvent
            }
            return nil
        }

        // Same-turn terminal resurrection guard (must run even if `incoming.seq >= current.seq`).
        let isCurrentTerminal = (current.urgency == .done || current.urgency == .failed)
        let isIncomingActive = (incomingUrgency == .working || incomingUrgency == .asking)
        if isCurrentTerminal && isIncomingActive {
            if let curTurn = current.turnId, !curTurn.isEmpty,
               let inTurn = incoming.turnId, inTurn == curTurn {
                return .terminalResurrection
            }
            if current.turnId == nil && incoming.turnId == nil && incoming.occurredAtMs <= current.wallOccurredAtMs {
                return .terminalResurrection
            }
        }

        // Same-turn sequence ordering.
        if let curTurn = current.turnId, !curTurn.isEmpty,
           let inTurn = incoming.turnId, inTurn == curTurn,
           let inSeq = incoming.seq, let curSeq = current.seq {
            if inSeq < curSeq {
                return .outOfOrderSeq
            }
            if inSeq == curSeq && incoming.occurredAtMs < current.wallOccurredAtMs {
                return .lateEvent
            }
            return nil
        }

        // Fallback monotonic wall-clock ordering.
        if SessionAggregationPolicy.isLateEvent(
            incomingTurnId: incoming.turnId,
            incomingSeq: incoming.seq,
            incomingOccurredAtMs: incoming.occurredAtMs,
            currentTurnId: current.turnId,
            currentSeq: current.seq,
            currentOccurredAtMs: current.wallOccurredAtMs
        ) {
            return .lateEvent
        }

        return nil
    }

    private func validateAgainstTombstone(
        incoming: Event,
        incomingUrgency: UrgencyLevel,
        incomingGeneration: UInt64?,
        tombstone: SessionTombstone
    ) -> SessionRejectReason? {
        // A newer verified generation (already checked >= hookWrittenAtMs) may reuse the same session_id cleanly.
        if Self.isNewerGeneration(incomingGeneration, than: tombstone.generation) {
            return nil
        }

        if incoming.occurredAtMs < tombstone.terminatedAtWallMs {
            switch tombstone.reason {
            case .completed, .failed, .idle:
                return .terminalResurrection
            case .expired:
                return .lateEvent
            case .disconnected:
                return .disconnected
            }
        }

        // Same terminated turn cannot be resurrected by `working`/`asking` or stale duplicate terminals.
        if let termTurn = tombstone.terminalTurnId, !termTurn.isEmpty,
           let inTurn = incoming.turnId, inTurn == termTurn {
            if tombstone.reason == .completed || tombstone.reason == .failed || tombstone.reason == .idle {
                if incomingUrgency == .working || incomingUrgency == .asking {
                    return .terminalResurrection
                }
                if let inSeq = incoming.seq, let termSeq = tombstone.terminalSeq, inSeq < termSeq {
                    return .outOfOrderSeq
                }
                return .terminalResurrection
            }
            if incoming.occurredAtMs <= tombstone.terminatedAtWallMs {
                return .lateEvent
            }
        }

        // Untracked turn (no turn_id): reject resurrection at or before termination timestamp.
        if incoming.occurredAtMs <= tombstone.terminatedAtWallMs {
            switch tombstone.reason {
            case .completed, .failed, .idle:
                return .terminalResurrection
            case .expired:
                return .lateEvent
            case .disconnected:
                return .disconnected
            }
        }

        return nil
    }

    /// Standalone `agent_say` sessions (no active working/asking session on the target) auto-release
    /// after this short hold so a one-off `stage_say` bubble never sticks around until the 180s working TTL.
    public static let agentSayStandaloneHoldMs: Int64 = 8_000

    /// Handles `bubble_source: "agent_say"` events:
    /// 1. Attach to the active working/asking session for the same target (exact key first, else newest active),
    ///    latching the sanitized persona line and holding it until the turn reaches `done`/`failed`.
    /// 2. Otherwise create a short-lived standalone session (8s TTL) so the bubble shows immediately and
    ///    auto-dismisses even without a following `done`.
    private func ingestAgentSayLocked(
        decoded: DecodedAgentStatus,
        eventKey: SessionKey,
        sayText: String,
        dedupKey: String,
        fpKey: String,
        reading: SessionClockReading,
        context: SnapshotContext,
        effectiveConnectionId: String?,
        legacyIsolated: Bool
    ) -> SessionIngestResult {
        let event = decoded.event
        let rawAgeMs = SessionMath.saturatingSub(reading.wallMs, event.occurredAtMs)
        let transportAgeMs = max(0, rawAgeMs)
        let effectiveContinuousMs = SessionMath.saturatingSub(reading.continuousMs, transportAgeMs)
        let cleanText = BubbleLineSanitizer.sanitize(
            sayText,
            maxLength: BubbleLineSanitizer.agentSayMaxLength
        ) ?? sayText

        func finish(_ outcome: SessionIngestOutcome) -> SessionIngestResult {
            recordDedupLocked(decoded: decoded, dedupKey: dedupKey, fpKey: fpKey, reading: reading)
            let hs = evaluateAndRecordHandshakeLocked(decoded: decoded)
            return SessionIngestResult(
                outcome: outcome,
                handshake: hs,
                snapshot: buildSnapshotLocked(reading: reading, context: context)
            )
        }

        // 1. Prefer the exact session key when it is actively working/asking.
        var target: SessionRecord?
        if let direct = activeSessions[eventKey],
           direct.urgency == .working || direct.urgency == .asking {
            target = direct
        } else {
            // 2. Otherwise attach to the newest active working/asking session for the same target scope.
            let candidates = activeSessions.values.filter { rec in
                guard rec.urgency == .working || rec.urgency == .asking else { return false }
                guard rec.key.harness == event.harness else { return false }
                if event.harness.isOrca, let namespace = eventKey.botNamespace {
                    return rec.key.botNamespace == namespace
                }
                return true
            }
            target = candidates.max { lhs, rhs in
                SessionAggregationPolicy.isHigherPriority(rhs.arbitrationKey, than: lhs.arbitrationKey)
            }
        }

        if var attached = target {
            attached.summary = cleanText
            attached.bubbleSource = .agentSay
            attached.summaryEventId = event.eventId
            attached.agentSayHoldUntilDone = true
            attached.lastEventId = event.eventId
            attached.wallOccurredAtMs = max(attached.wallOccurredAtMs, event.occurredAtMs)
            attached.effectiveContinuousMs = max(attached.effectiveContinuousMs, effectiveContinuousMs)
            let refreshed = SessionMath.saturatingAdd(effectiveContinuousMs, attached.urgency.ttlMs)
            attached.expiresAtContinuousMs = max(attached.expiresAtContinuousMs ?? 0, refreshed)
            activeSessions[attached.key] = attached
            return finish(.acceptedActive(attached.key))
        }

        // 3. Standalone: short-lived working session keyed by the say event id (never collides with
        //    tombstones or the real session's turn/sequence ordering).
        guard activeSessions.count < limits.maxActiveSessions else {
            return SessionIngestResult(
                outcome: .rejected(.capacityExceeded),
                handshake: .notAttempted,
                snapshot: buildSnapshotLocked(reading: reading, context: context)
            )
        }
        let standaloneKey = SessionKey(
            harness: event.harness,
            sessionId: "say:\(event.eventId)",
            botNamespace: event.bot
        )
        let holdMs = Self.agentSayStandaloneHoldMs
        let record = SessionRecord(
            key: standaloneKey,
            state: .working,
            urgency: .working,
            activity: event.activity,
            cwdBasename: event.cwdBasename,
            turnId: event.turnId,
            seq: nil,
            lastEventId: event.eventId,
            wallOccurredAtMs: event.occurredAtMs,
            effectiveContinuousMs: effectiveContinuousMs,
            expiresAtContinuousMs: SessionMath.saturatingAdd(effectiveContinuousMs, holdMs),
            parentSessionId: nil,
            hostBinding: Self.resolveStrictHostBinding(from: event),
            displayName: event.displayName,
            outcome: nil,
            toolCount: event.toolCount,
            bigTask: false,
            summary: cleanText,
            bubbleSource: .agentSay,
            summaryEventId: event.eventId,
            agentSayHoldUntilDone: false,
            turnToolCallIds: [],
            turnToolEventCount: 0,
            isFromSync: false,
            connectionId: effectiveConnectionId,
            generation: nil,
            isVerifiedGenerationEvent: false,
            isLegacyIsolated: legacyIsolated
        )
        activeSessions[standaloneKey] = record
        return finish(.acceptedActive(standaloneKey))
    }

    private func makeMergedRecord(
        incoming: Event,
        urgency: UrgencyLevel,
        key: SessionKey,
        existing: SessionRecord?,
        effectiveContinuousMs: Int64,
        expiresAtContinuousMs: Int64?,
        effectiveConnectionId: String?,
        effectiveGeneration: UInt64?,
        isVerifiedGenerationEvent: Bool,
        isLegacyIsolated: Bool,
        isGenerationTransition: Bool
    ) -> SessionRecord {
        let baseExisting: SessionRecord? = isGenerationTransition ? nil : existing
        let sameTurn: Bool = {
            guard let baseExisting else { return false }
            if let cur = baseExisting.turnId, !cur.isEmpty, let nxt = incoming.turnId, !nxt.isEmpty {
                return cur == nxt
            }
            return baseExisting.state == incoming.state
        }()

        // P1-11: Same-turn bare `working` heartbeat (activity == nil) must NOT downgrade an unresolved explicit `asking`.
        let preserveUnresolvedAsking = sameTurn
            && baseExisting?.urgency == .asking
            && (baseExisting?.state == .asking || baseExisting?.activity == .asking)
            && incoming.state == .working
            && incoming.activity == nil

        let resolvedState: AgentEventState = preserveUnresolvedAsking
            ? (baseExisting?.state ?? .asking)
            : incoming.state
        let resolvedUrgency: UrgencyLevel = preserveUnresolvedAsking ? .asking : urgency
        let resolvedExpiresAtContinuousMs: Int64? = preserveUnresolvedAsking
            ? SessionMath.saturatingAdd(effectiveContinuousMs, UrgencyLevel.asking.ttlMs)
            : expiresAtContinuousMs

        // P1-9: Track distinct tool calls per (sessionKey, turnId) across Orca and external 7 tools.
        let sameTurnForTools: Bool = {
            guard let baseExisting else { return false }
            let curTurn = baseExisting.turnId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let nxtTurn = incoming.turnId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !curTurn.isEmpty && !nxtTurn.isEmpty {
                return curTurn == nxtTurn
            }
            if curTurn.isEmpty && nxtTurn.isEmpty {
                return baseExisting.urgency == .working || baseExisting.urgency == .asking
            }
            return false
        }()

        var updatedCallIds: Set<String> = sameTurnForTools ? (baseExisting?.turnToolCallIds ?? []) : []
        var updatedToolEventCount: Int = sameTurnForTools ? (baseExisting?.turnToolEventCount ?? 0) : 0
        if incoming.state == .working && Self.isCountableToolActivity(incoming.activity) {
            if let callId = incoming.callId?.trimmingCharacters(in: .whitespacesAndNewlines), !callId.isEmpty {
                if !updatedCallIds.contains(callId) {
                    if updatedCallIds.count < 64 {
                        updatedCallIds.insert(callId)
                    }
                    updatedToolEventCount += 1
                }
            } else {
                updatedToolEventCount += 1
            }
        }

        let mergedToolCount: Int? = {
            guard let incomingCount = incoming.toolCount else {
                return sameTurnForTools ? baseExisting?.toolCount : nil
            }
            if sameTurnForTools, let prevCount = baseExisting?.toolCount {
                return max(prevCount, incomingCount)
            }
            return incomingCount
        }()

        let effectiveTurnToolCount = max(mergedToolCount ?? 0, updatedToolEventCount)
        let isSuccessfulDone = resolvedUrgency == .done && (incoming.outcome ?? .success) == .success
        let isBigTaskTurn = (incoming.bigTask ?? false) || (sameTurnForTools && (baseExisting?.bigTask ?? false))

        let resolvedActivity: BotActivityKind? = {
            if preserveUnresolvedAsking {
                return .asking
            }
            if let act = incoming.activity {
                return act
            }
            // P0-1: Only explicit `.asking` forces activity `.asking`; `.waiting`/`.blocked` stay nil for Row 6.
            if resolvedState == .asking {
                return .asking
            }
            if resolvedState == .waiting || resolvedState == .blocked {
                return nil
            }
            if isSuccessfulDone && (isBigTaskTurn || effectiveTurnToolCount >= StageStateMachine.bigTaskToolThreshold) {
                return .proud
            }
            if resolvedUrgency == .done || resolvedUrgency == .failed {
                return nil
            }
            return sameTurn ? baseExisting?.activity : nil
        }()

        if resolvedUrgency == .done || resolvedUrgency == .failed || resolvedUrgency == .idle {
            updatedCallIds.removeAll()
            updatedToolEventCount = 0
        }

        // Host binding NEVER carries over stale exactPID/bundleOnly across subsequent valid events,
        // partial PID pairings, unbound SSH/remote transitions, or generation changes.
        let resolvedHostBinding = Self.resolveStrictHostBinding(from: incoming)

        let mergedBasename = incoming.cwdBasename.flatMap { BasenameSanitizer.sanitizeBasename($0) }
            ?? baseExisting?.cwdBasename

        let mergedDisplayName = incoming.displayName.flatMap { BasenameSanitizer.sanitizeDisplayName($0) }
            ?? baseExisting?.displayName

        let incomingSummaryLimit = incoming.bubbleSource == .agentSay
            ? BubbleLineSanitizer.agentSayMaxLength
            : BubbleLineSanitizer.defaultMaxLength
        let incomingCleanSummary = BubbleLineSanitizer.sanitize(incoming.summary, maxLength: incomingSummaryLimit)
        let isNewActiveTurn: Bool = {
            guard let baseExisting else { return false }
            if baseExisting.urgency == .done || baseExisting.urgency == .failed || baseExisting.urgency == .idle {
                return true
            }
            if let cur = baseExisting.turnId, !cur.isEmpty,
               let nxt = incoming.turnId, !nxt.isEmpty,
               cur != nxt {
                return true
            }
            return false
        }()
        // A latched `agent_say` persona line survives the whole working turn and is NEVER overwritten
        // by a subsequent `done` / `failed` summary (e.g. the plugin's task title).
        let preserveLatchedAgentSay: Bool = {
            guard let baseExisting,
                  baseExisting.bubbleSource == .agentSay,
                  baseExisting.summary?.isEmpty == false,
                  !isNewActiveTurn,
                  resolvedUrgency != .asking else {
                return false
            }
            return true
        }()
        let mergedSummary: String?
        let mergedBubbleSource: BubbleSource?
        let mergedSummaryEventId: String?
        let mergedAgentSayHoldUntilDone: Bool
        if incoming.bubbleSource == .agentSay, let incomingCleanSummary {
            mergedSummary = incomingCleanSummary
            mergedBubbleSource = .agentSay
            mergedSummaryEventId = incoming.eventId
            let existingActive = baseExisting.map {
                !isNewActiveTurn && ($0.urgency == .working || $0.urgency == .asking)
            } ?? false
            mergedAgentSayHoldUntilDone = existingActive
        } else if preserveLatchedAgentSay, let baseExisting {
            mergedSummary = baseExisting.summary
            mergedBubbleSource = .agentSay
            mergedSummaryEventId = baseExisting.summaryEventId
            mergedAgentSayHoldUntilDone = baseExisting.agentSayHoldUntilDone
                && !(resolvedUrgency == .done || resolvedUrgency == .failed)
        } else if let incomingCleanSummary {
            mergedSummary = incomingCleanSummary
            mergedBubbleSource = incoming.bubbleSource
            mergedSummaryEventId = incoming.eventId
            mergedAgentSayHoldUntilDone = false
        } else if sameTurn {
            mergedSummary = baseExisting?.summary
            mergedBubbleSource = baseExisting?.bubbleSource
            mergedSummaryEventId = baseExisting?.summaryEventId
            mergedAgentSayHoldUntilDone = baseExisting?.bubbleSource == .agentSay
                ? (baseExisting?.agentSayHoldUntilDone ?? false)
                : false
        } else if (resolvedUrgency == .done || resolvedUrgency == .failed || resolvedUrgency == .asking),
                  (baseExisting?.urgency == .working || baseExisting?.urgency == .asking) {
            mergedSummary = baseExisting?.summary
            mergedBubbleSource = baseExisting?.bubbleSource
            mergedSummaryEventId = baseExisting?.summaryEventId
            mergedAgentSayHoldUntilDone = baseExisting?.bubbleSource == .agentSay
                ? (baseExisting?.agentSayHoldUntilDone ?? false)
                : false
        } else {
            mergedSummary = nil
            mergedBubbleSource = nil
            mergedSummaryEventId = nil
            mergedAgentSayHoldUntilDone = false
        }

        return SessionRecord(
            key: key,
            state: resolvedState,
            urgency: resolvedUrgency,
            activity: resolvedActivity,
            cwdBasename: mergedBasename,
            turnId: incoming.turnId ?? (sameTurn ? baseExisting?.turnId : nil),
            seq: incoming.seq ?? (sameTurn ? baseExisting?.seq : nil),
            lastEventId: incoming.eventId,
            wallOccurredAtMs: incoming.occurredAtMs,
            effectiveContinuousMs: effectiveContinuousMs,
            expiresAtContinuousMs: resolvedExpiresAtContinuousMs,
            parentSessionId: SessionKey.normalizeOrcaSessionHandle(incoming.parentSessionId) ?? baseExisting?.parentSessionId,
            hostBinding: resolvedHostBinding,
            displayName: mergedDisplayName,
            outcome: incoming.outcome ?? (sameTurn ? baseExisting?.outcome : nil),
            toolCount: mergedToolCount,
            bigTask: incoming.bigTask ?? (sameTurn ? (baseExisting?.bigTask ?? false) : false),
            summary: mergedSummary,
            bubbleSource: mergedBubbleSource,
            summaryEventId: mergedSummaryEventId,
            agentSayHoldUntilDone: mergedAgentSayHoldUntilDone,
            turnToolCallIds: updatedCallIds,
            turnToolEventCount: updatedToolEventCount,
            isFromSync: false,
            connectionId: effectiveConnectionId,
            generation: effectiveGeneration,
            isVerifiedGenerationEvent: isVerifiedGenerationEvent,
            isLegacyIsolated: isLegacyIsolated
        )
    }

    private func placeRecordWithParentRulesLocked(
        record: SessionRecord,
        decoded: DecodedAgentStatus,
        existingBuffered: PendingParentRecord?,
        reading: SessionClockReading
    ) -> (outcome: SessionIngestOutcome, foldedDelta: Int)? {
        // 1. Confirmed parent attribution: fold immediately if an unambiguous compatible parent exists.
        if let parentSessionId = record.parentSessionId, !parentSessionId.isEmpty {
            if let parentKey = findConfirmedParentLocked(
                childRecord: record,
                parentSessionId: parentSessionId,
                candidateBotSlug: decoded.normalizedBotSlug
            ) {
                pendingParentBuffer.removeValue(forKey: record.key)
                if insertFoldedChildLocked(record: record, parentKey: parentKey, reading: reading) {
                    return (.acceptedFolded(child: record.key, parent: parentKey), 1)
                }
            } else if !record.isLegacyIsolated {
                // 2. Buffer non-legacy child for up to 500ms awaiting parent event (never extend deadline beyond initial arrival).
                let firstBufferedAt = existingBuffered?.firstBufferedAtContinuousMs ?? reading.continuousMs
                let bufferExpiresAt = existingBuffered?.bufferExpiresAtContinuousMs
                    ?? SessionMath.saturatingAdd(reading.continuousMs, limits.parentBufferWindowMs)
                if bufferExpiresAt > reading.continuousMs {
                    if pendingParentBuffer[record.key] == nil && pendingParentBuffer.count >= limits.maxPendingParentBuffer {
                        // Never evict an asking entry; evict oldest non-asking buffered entry or reject.
                        if let victim = pendingParentBuffer
                            .filter({ $0.value.record.urgency != .asking })
                            .min(by: { $0.value.firstBufferedAtContinuousMs < $1.value.firstBufferedAtContinuousMs })?.key {
                            pendingParentBuffer.removeValue(forKey: victim)
                        } else {
                            return nil
                        }
                    }
                    pendingParentBuffer[record.key] = PendingParentRecord(
                        record: record,
                        parentSessionId: parentSessionId,
                        candidateBotSlug: decoded.normalizedBotSlug,
                        firstBufferedAtContinuousMs: firstBufferedAt,
                        bufferExpiresAtContinuousMs: bufferExpiresAt
                    )
                    return (.acceptedBufferedPendingParent(child: record.key, parentSessionId: parentSessionId), 0)
                }
            }
        }

        // 3. Standalone active admission (full-table cap 512 rejects new sessions without evicting asking).
        guard activeSessions.count < limits.maxActiveSessions else {
            return nil
        }
        pendingParentBuffer.removeValue(forKey: record.key)
        activeSessions[record.key] = record
        let foldedDelta = reconcileChildrenForParentLocked(parentKey: record.key, reading: reading)
        return (.acceptedActive(record.key), foldedDelta)
    }

    /// Confirmed parent rule:
    /// - Requires explicit non-empty `parentSessionId != childRecord.key.sessionId` (never cwd/host-based!).
    /// - Parent must be active, compatible across legacy/generation isolation, and either `orca` or same harness.
    /// - Match must be unambiguous (if multiple Orca bots share `sessionId`, `candidateBotSlug` must disambiguate).
    private func findConfirmedParentLocked(
        childRecord: SessionRecord,
        parentSessionId: String?,
        candidateBotSlug: String?
    ) -> SessionKey? {
        let childKey = childRecord.key
        guard let parentSessionId,
              !parentSessionId.isEmpty,
              parentSessionId != childKey.sessionId else {
            return nil
        }

        let orcaMatches = activeSessions.compactMap { candidate, parentRec -> SessionKey? in
            guard candidate != childKey,
                  candidate.harness == .orca,
                  candidate.sessionId == parentSessionId,
                  Self.areParentAndChildCompatible(parent: parentRec, child: childRecord) else {
                return nil
            }
            return candidate
        }
        if orcaMatches.count == 1 {
            return orcaMatches.first
        }
        if orcaMatches.count > 1 {
            if let candidateBotSlug {
                let disambiguated = orcaMatches.filter { $0.botNamespace == candidateBotSlug }
                if disambiguated.count == 1 {
                    return disambiguated.first
                }
            }
            // Ambiguous parent across multiple named Bots: do not guess-fold.
            return nil
        }

        let sameHarnessMatches = activeSessions.compactMap { candidate, parentRec -> SessionKey? in
            guard candidate != childKey,
                  candidate.harness == childKey.harness,
                  candidate.sessionId == parentSessionId,
                  Self.areParentAndChildCompatible(parent: parentRec, child: childRecord) else {
                return nil
            }
            return candidate
        }
        return sameHarnessMatches.count == 1 ? sameHarnessMatches.first : nil
    }

    /// Folds any buffered OR late-promoted standalone children referencing `parentKey` (迟到归并).
    private func reconcileChildrenForParentLocked(
        parentKey: SessionKey,
        reading: SessionClockReading
    ) -> Int {
        guard let parentSession = activeSessions[parentKey], !isRetiredRecordLocked(parentSession) else { return 0 }
        let parentSessionId = parentSession.key.sessionId
        var delta = 0

        let matchingBufferedKeys = pendingParentBuffer.compactMap { key, pending -> SessionKey? in
            guard !isRetiredRecordLocked(pending.record) else { return nil }
            guard pending.parentSessionId == parentSessionId else { return nil }
            guard findConfirmedParentLocked(
                childRecord: pending.record,
                parentSessionId: pending.parentSessionId,
                candidateBotSlug: pending.candidateBotSlug
            ) == parentKey else {
                return nil
            }
            return key
        }
        for key in matchingBufferedKeys {
            if let pending = pendingParentBuffer.removeValue(forKey: key) {
                if insertFoldedChildLocked(record: pending.record, parentKey: parentKey, reading: reading) {
                    delta += 1
                }
            }
        }

        let matchingStandaloneKeys = activeSessions.compactMap { key, record -> SessionKey? in
            guard !isRetiredRecordLocked(record) else { return nil }
            guard key != parentKey, let childParentId = record.parentSessionId, childParentId == parentSessionId else {
                return nil
            }
            guard findConfirmedParentLocked(
                childRecord: record,
                parentSessionId: childParentId,
                candidateBotSlug: key.botNamespace
            ) == parentKey else {
                return nil
            }
            return key
        }
        for key in matchingStandaloneKeys {
            guard let childRecord = activeSessions[key] else { continue }
            if insertFoldedChildLocked(record: childRecord, parentKey: parentKey, reading: reading) {
                activeSessions.removeValue(forKey: key)
                delta += 1
            }
        }

        return delta
    }

    private func insertFoldedChildLocked(
        record: SessionRecord,
        parentKey: SessionKey,
        reading: SessionClockReading
    ) -> Bool {
        if foldedChildren[record.key] != nil {
            foldedChildren[record.key] = FoldedChildRecord(record: record, parentKey: parentKey)
            return true
        }
        if foldedChildren.count >= limits.maxFoldedChildren {
            // Evict oldest non-asking folded child only; otherwise keep standalone rather than dropping asking.
            if let victim = foldedChildren
                .filter({ $0.value.record.urgency != .asking })
                .min(by: { $0.value.record.effectiveContinuousMs < $1.value.record.effectiveContinuousMs })?.key {
                foldedChildren.removeValue(forKey: victim)
            } else {
                return false
            }
        }
        foldedChildren[record.key] = FoldedChildRecord(record: record, parentKey: parentKey)
        _ = reading
        return true
    }

    private func removeFoldedChildrenLocked(
        of parentKey: SessionKey,
        where predicate: (SessionRecord) -> Bool = { _ in true }
    ) -> Int {
        let childKeys = foldedChildren.compactMap { key, folded in
            (folded.parentKey == parentKey && predicate(folded.record)) ? key : nil
        }
        for key in childKeys {
            foldedChildren.removeValue(forKey: key)
        }
        return childKeys.count
    }

    private func evaluateAndRecordHandshakeLocked(decoded: DecodedAgentStatus) -> HandshakeOutcome {
        guard decoded.isEligibleForHandshake else {
            return .rejectedNotEligible
        }
        let harness = decoded.event.harness
        guard let incomingConn = decoded.event.connectionId, !incomingConn.isEmpty else {
            return .rejectedMissingConnectionId
        }
        let supersededKey = Self.supersededConnectionKey(harness: harness, connectionId: incomingConn)
        if supersededConnectionIds[supersededKey] != nil {
            return .rejectedSupersededConnectionId
        }
        guard var conn = connections[harness],
              conn.state == .pendingHandshake || conn.state == .connected,
              let expectedConn = conn.connectionId,
              !expectedConn.isEmpty else {
            return .rejectedNoPendingConnection
        }
        guard incomingConn == expectedConn else {
            return .rejectedMismatchedConnectionId
        }
        if let writtenAt = conn.hookWrittenAtMs, decoded.event.occurredAtMs < writtenAt {
            return .rejectedPreHookTimestamp
        }

        let wasPending = (conn.state == .pendingHandshake)
        if harness == .orca { legacyRequiresHandshake = false }
        conn.state = .connected
        if wasPending || conn.lastHandshakeAtMs == nil {
            conn.lastHandshakeAtMs = decoded.event.occurredAtMs
        }
        conn.lastEventAtMs = max(conn.lastEventAtMs ?? decoded.event.occurredAtMs, decoded.event.occurredAtMs)
        conn.errorCode = nil
        connections[harness] = conn
        return wasPending ? .verified : .refreshed
    }

    private func disconnectHarnessLocked(
        harness: HarnessID,
        clearSessions: Bool,
        reason: DisconnectReason,
        reading: SessionClockReading
    ) {
        if let prevId = connections[harness]?.connectionId {
            recordSupersededConnectionIdLocked(harness: harness, connectionId: prevId)
            let floor = max(
                retiredGenerationFloorWallMs[harness] ?? Int64.min,
                connections[harness]?.hookWrittenAtMs ?? reading.wallMs,
                reading.wallMs
            )
            retiredGenerationFloorWallMs[harness] = floor
        }
        harnessGeneration[harness, default: 0] &+= 1
        connections[harness] = ConnectionRecord(state: .notConnected)
        disconnectedAtWallMs[harness] = max(disconnectedAtWallMs[harness] ?? Int64.min, reading.wallMs)
        if harness == .orca {
            if reason == .userDisconnected || reason == .hookUninstalled {
                legacyRequiresHandshake = true
                orcaExplicitlyDisconnected = true
            }
            // Always purge derived Orca structured-worker sessions on disconnect/uninstall without harming other harnesses.
            let workerKeys = activeSessions.compactMap { key, record -> SessionKey? in
                (key.harness == .orca && record.isStructuredWorker) ? key : nil
            }
            for key in workerKeys {
                activeSessions.removeValue(forKey: key)
            }
        }

        if clearSessions {
            let tombReason: TombstoneReason = (reason == .reset) ? .idle : .disconnected
            clearHarnessRuntimeStateLocked(harness: harness, tombReason: tombReason, reading: reading)
        }
    }

    /// Removes only retired generation-bound sessions, folded children, and buffered children for `harness`,
    /// preserving other harnesses and unverified connectionless legacy sessions.
    private func purgeRetiredGenerationStateLocked(
        harness: HarnessID,
        newGeneration: UInt64,
        reading: SessionClockReading
    ) {
        let shouldPurge: (SessionRecord) -> Bool = { record in
            guard record.key.harness == harness,
                  (record.connectionId != nil || record.generation != nil) else {
                return false
            }
            if let gen = record.generation, gen >= newGeneration {
                return false
            }
            return true
        }

        let activeToRemove = activeSessions.values.filter(shouldPurge)
        for removed in activeToRemove {
            activeSessions.removeValue(forKey: removed.key)
            _ = removeFoldedChildrenLocked(of: removed.key)
            recordSessionTombstoneLocked(
                key: removed.key,
                wallMs: max(removed.wallOccurredAtMs, reading.wallMs),
                turnId: removed.turnId,
                seq: removed.seq,
                reason: .disconnected,
                connectionId: removed.connectionId,
                generation: removed.generation,
                reading: reading
            )
        }

        let foldedToRemove = foldedChildren.values.filter { shouldPurge($0.record) }
        for folded in foldedToRemove {
            foldedChildren.removeValue(forKey: folded.record.key)
            recordSessionTombstoneLocked(
                key: folded.record.key,
                wallMs: max(folded.record.wallOccurredAtMs, reading.wallMs),
                turnId: folded.record.turnId,
                seq: folded.record.seq,
                reason: .disconnected,
                connectionId: folded.record.connectionId,
                generation: folded.record.generation,
                reading: reading
            )
        }

        let bufferedKeys = pendingParentBuffer.compactMap { key, pending in
            shouldPurge(pending.record) ? key : nil
        }
        for key in bufferedKeys {
            pendingParentBuffer.removeValue(forKey: key)
        }
    }

    private func isRetiredRecordLocked(_ record: SessionRecord) -> Bool {
        guard record.connectionId != nil || record.generation != nil else {
            return false
        }
        let harness = record.key.harness
        if let connId = record.connectionId {
            if supersededConnectionIds[Self.supersededConnectionKey(harness: harness, connectionId: connId)] != nil {
                return true
            }
            if let conn = connections[harness],
               conn.state == .pendingHandshake || conn.state == .connected,
               let activeConn = Self.normalizeConnectionId(conn.connectionId),
               connId != activeConn {
                return true
            }
        }
        if let recGen = record.generation, let curGen = harnessGeneration[harness], recGen < curGen {
            return true
        }
        return false
    }

    private func clearHarnessRuntimeStateLocked(
        harness: HarnessID,
        tombReason: TombstoneReason,
        reading: SessionClockReading
    ) {
        let keysToRemove = activeSessions.keys.filter { $0.harness == harness }
        for key in keysToRemove {
            if let removed = activeSessions.removeValue(forKey: key) {
                _ = removeFoldedChildrenLocked(of: key)
                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: max(removed.wallOccurredAtMs, reading.wallMs),
                    turnId: removed.turnId,
                    seq: removed.seq,
                    reason: tombReason,
                    connectionId: removed.connectionId,
                    generation: removed.generation,
                    reading: reading
                )
            }
        }
        let foldedToRemove = foldedChildren.keys.filter { $0.harness == harness }
        for key in foldedToRemove {
            if let removed = foldedChildren.removeValue(forKey: key) {
                recordSessionTombstoneLocked(
                    key: key,
                    wallMs: max(removed.record.wallOccurredAtMs, reading.wallMs),
                    turnId: removed.record.turnId,
                    seq: removed.record.seq,
                    reason: tombReason,
                    connectionId: removed.record.connectionId,
                    generation: removed.record.generation,
                    reading: reading
                )
            }
        }
        let bufferedToRemove = pendingParentBuffer.keys.filter { $0.harness == harness }
        for key in bufferedToRemove {
            pendingParentBuffer.removeValue(forKey: key)
        }

        let overlayKeys = speechOverlays.keys.filter { target in
            switch target {
            case .harness(let id):
                return id == harness
            case .orcaBot:
                return harness == .orca
            }
        }
        for key in overlayKeys {
            speechOverlays.removeValue(forKey: key)
        }
        if harness == .orca {
            focusedOrcaBot = nil
            engagedOrcaBots.removeAll()
        }
    }

    private func recordDedupLocked(
        decoded: DecodedAgentStatus,
        dedupKey: String,
        fpKey: String,
        reading: SessionClockReading
    ) {
        let harness = decoded.event.harness
        if decoded.hadExplicitEventId {
            if dedupEntries.count >= limits.maxDedupEntriesTotal
                || dedupCountsByHarness[harness, default: 0] >= limits.maxDedupEntriesPerHarness {
                _ = pruneDedupLocked(reading: reading)
            }
            let order = takeInsertOrder()
            if let existing = dedupEntries[dedupKey] {
                dedupCountsByHarness[existing.harness, default: 1] = max(0, dedupCountsByHarness[existing.harness, default: 1] - 1)
            }
            dedupEntries[dedupKey] = DedupEntry(
                harness: harness,
                expiresAtContinuousMs: SessionMath.saturatingAdd(reading.continuousMs, limits.dedupRetentionMs),
                insertOrder: order
            )
            dedupCountsByHarness[harness, default: 0] += 1

            while dedupCountsByHarness[harness, default: 0] > limits.maxDedupEntriesPerHarness {
                if let oldestKey = dedupEntries
                    .filter({ $0.value.harness == harness })
                    .min(by: { $0.value.insertOrder < $1.value.insertOrder })?.key {
                    removeDedupKeyLocked(oldestKey)
                } else {
                    break
                }
            }
            while dedupEntries.count > limits.maxDedupEntriesTotal {
                if let oldestKey = dedupEntries.min(by: { $0.value.insertOrder < $1.value.insertOrder })?.key {
                    removeDedupKeyLocked(oldestKey)
                } else {
                    break
                }
            }
        } else {
            if fingerprintEntries.count >= limits.maxDedupEntriesTotal {
                _ = pruneFingerprintsLocked(reading: reading)
            }
            let order = takeInsertOrder()
            fingerprintEntries[fpKey] = FingerprintEntry(
                harness: harness,
                expiresAtContinuousMs: SessionMath.saturatingAdd(reading.continuousMs, limits.fingerprintDedupWindowMs),
                insertOrder: order
            )
            while fingerprintEntries.count > limits.maxDedupEntriesTotal {
                if let oldestKey = fingerprintEntries.min(by: { $0.value.insertOrder < $1.value.insertOrder })?.key {
                    fingerprintEntries.removeValue(forKey: oldestKey)
                } else {
                    break
                }
            }
        }
    }

    private func removeDedupKeyLocked(_ key: String) {
        if let removed = dedupEntries.removeValue(forKey: key) {
            let next = max(0, dedupCountsByHarness[removed.harness, default: 0] - 1)
            if next == 0 {
                dedupCountsByHarness.removeValue(forKey: removed.harness)
            } else {
                dedupCountsByHarness[removed.harness] = next
            }
        }
    }

    private func recordSessionTombstoneLocked(
        key: SessionKey,
        wallMs: Int64,
        turnId: String?,
        seq: UInt64?,
        reason: TombstoneReason,
        connectionId: String?,
        generation: UInt64?,
        reading: SessionClockReading
    ) {
        if (sessionTombstones.count + turnTombstones.count) >= limits.maxTombstones {
            _ = pruneTombstonesLocked(reading: reading)
        }
        sessionTombstones[key.canonicalKey] = SessionTombstone(
            harness: key.harness,
            terminatedAtWallMs: wallMs,
            expiresAtContinuousMs: SessionMath.saturatingAdd(reading.continuousMs, limits.tombstoneRetentionMs),
            terminalTurnId: turnId,
            terminalSeq: seq,
            reason: reason,
            connectionId: connectionId,
            generation: generation,
            insertOrder: takeInsertOrder()
        )
        evictTombstonesIfOverLimitLocked()
    }

    private func recordTurnTombstoneLocked(
        sessionCanonicalKey: String,
        turnId: String,
        wallMs: Int64,
        reason: TombstoneReason,
        generation: UInt64?,
        reading: SessionClockReading
    ) {
        if (sessionTombstones.count + turnTombstones.count) >= limits.maxTombstones {
            _ = pruneTombstonesLocked(reading: reading)
        }
        let key = Self.turnTombstoneKey(sessionCanonicalKey: sessionCanonicalKey, turnId: turnId)
        turnTombstones[key] = TurnTombstone(
            sessionCanonicalKey: sessionCanonicalKey,
            endedAtWallMs: wallMs,
            expiresAtContinuousMs: SessionMath.saturatingAdd(reading.continuousMs, limits.tombstoneRetentionMs),
            reason: reason,
            generation: generation,
            insertOrder: takeInsertOrder()
        )
        evictTombstonesIfOverLimitLocked()
    }

    private func evictTombstonesIfOverLimitLocked() {
        while (sessionTombstones.count + turnTombstones.count) > limits.maxTombstones {
            let oldestSession = sessionTombstones.min(by: { $0.value.insertOrder < $1.value.insertOrder })
            let oldestTurn = turnTombstones.min(by: { $0.value.insertOrder < $1.value.insertOrder })
            switch (oldestSession, oldestTurn) {
            case (let s?, let t?):
                if s.value.insertOrder <= t.value.insertOrder {
                    sessionTombstones.removeValue(forKey: s.key)
                } else {
                    turnTombstones.removeValue(forKey: t.key)
                }
            case (let s?, nil):
                sessionTombstones.removeValue(forKey: s.key)
            case (nil, let t?):
                turnTombstones.removeValue(forKey: t.key)
            case (nil, nil):
                return
            }
        }
    }

    private func recordSupersededConnectionIdLocked(harness: HarnessID, connectionId: String) {
        let key = Self.supersededConnectionKey(harness: harness, connectionId: connectionId)
        supersededConnectionIds[key] = takeInsertOrder()
        while supersededConnectionIds.count > limits.maxSupersededConnectionIds {
            if let oldest = supersededConnectionIds.min(by: { $0.value < $1.value })?.key {
                supersededConnectionIds.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }

    private func pruneDedupLocked(reading: SessionClockReading) -> Int {
        let expired = dedupEntries.compactMap { key, entry in
            entry.expiresAtContinuousMs <= reading.continuousMs ? key : nil
        }
        for key in expired {
            removeDedupKeyLocked(key)
        }
        return expired.count
    }

    private func pruneFingerprintsLocked(reading: SessionClockReading) -> Int {
        let expired = fingerprintEntries.compactMap { key, entry in
            entry.expiresAtContinuousMs <= reading.continuousMs ? key : nil
        }
        for key in expired {
            fingerprintEntries.removeValue(forKey: key)
        }
        return expired.count
    }

    private func pruneTombstonesLocked(reading: SessionClockReading) -> Int {
        let expiredSessions = sessionTombstones.compactMap { key, entry in
            entry.expiresAtContinuousMs <= reading.continuousMs ? key : nil
        }
        for key in expiredSessions {
            sessionTombstones.removeValue(forKey: key)
        }
        let expiredTurns = turnTombstones.compactMap { key, entry in
            entry.expiresAtContinuousMs <= reading.continuousMs ? key : nil
        }
        for key in expiredTurns {
            turnTombstones.removeValue(forKey: key)
        }
        return expiredSessions.count + expiredTurns.count
    }

    private func pruneInteractionsLocked(reading: SessionClockReading) -> Int {
        let expired = activeInteractions.compactMap { key, entry in
            entry.expiresAtContinuousMs <= reading.continuousMs ? key : nil
        }
        for key in expired {
            activeInteractions.removeValue(forKey: key)
        }
        return expired.count
    }

    private func pruneSpeechOverlaysLocked(reading: SessionClockReading) -> Int {
        let expired = speechOverlays.compactMap { key, entry -> PetTarget? in
            guard let exp = entry.expiresAtContinuousMs else { return nil }
            return exp <= reading.continuousMs ? key : nil
        }
        for key in expired {
            speechOverlays.removeValue(forKey: key)
        }
        return expired.count
    }

    private static func isCountableToolActivity(_ activity: BotActivityKind?) -> Bool {
        switch activity {
        case .reading, .coding, .running_cmd, .running, .searching, .compacting:
            return true
        case .thinking, .asking, .proud, nil:
            return false
        }
    }

    /// P0-3: Projects folded child sessions' highest urgency (especially `.asking`) and latest active
    /// `activity`/`summary` onto an active parent record without adding duplicate windows or inflating `badgeCount`.
    private func effectiveRecordWithFoldedChildrenLocked(for parent: SessionRecord) -> SessionRecord {
        guard parent.urgency == .working || parent.urgency == .asking else { return parent }
        let children = foldedChildren.values
            .filter { $0.parentKey == parent.key }
            .map(\.record)
        guard !children.isEmpty else { return parent }

        var effective = parent

        // 1. Urgency & explicit asking escalation.
        if let topChild = children.max(by: { SessionAggregationPolicy.isHigherPriority($1.arbitrationKey, than: $0.arbitrationKey) }) {
            let parentExplicitAsking = (effective.state == .asking || effective.activity == .asking)
            let childExplicitAsking = (topChild.state == .asking || topChild.activity == .asking)
            if topChild.urgency > effective.urgency {
                effective.urgency = topChild.urgency
                effective.state = topChild.state
                if childExplicitAsking {
                    effective.activity = .asking
                }
            } else if effective.urgency == .asking && !parentExplicitAsking && childExplicitAsking {
                effective.state = .asking
                effective.activity = .asking
            }
        }

        // 2. Latest active activity propagation (respecting explicit asking and waiting-only semantics).
        let activeActivityChildren = children.filter { $0.urgency.isActive && $0.activity != nil }
        if let latestChild = activeActivityChildren.max(by: { lhs, rhs in
            if lhs.wallOccurredAtMs != rhs.wallOccurredAtMs {
                return lhs.wallOccurredAtMs < rhs.wallOccurredAtMs
            }
            return SessionAggregationPolicy.isHigherPriority(rhs.arbitrationKey, than: lhs.arbitrationKey)
        }) {
            if effective.state == .asking || effective.activity == .asking {
                effective.activity = .asking
            } else if effective.urgency == .working {
                if effective.activity == nil || latestChild.wallOccurredAtMs >= effective.wallOccurredAtMs {
                    effective.activity = latestChild.activity
                }
            } else if effective.urgency == .done && effective.activity == nil && latestChild.urgency == .done && latestChild.activity == .proud {
                effective.activity = .proud
            }
        }

        // 3. Summary propagation from highest-urgency or newest child carrying a sanitized summary.
        let summaryChildren = children.filter {
            $0.urgency.isActive && ($0.summary?.isEmpty == false)
        }
        if let bestSummaryChild = summaryChildren.max(by: { lhs, rhs in
            if lhs.urgency != rhs.urgency {
                return lhs.urgency < rhs.urgency
            }
            if lhs.wallOccurredAtMs != rhs.wallOccurredAtMs {
                return lhs.wallOccurredAtMs < rhs.wallOccurredAtMs
            }
            return SessionAggregationPolicy.isHigherPriority(rhs.arbitrationKey, than: lhs.arbitrationKey)
        }) {
            let shouldAdopt = (effective.summary?.isEmpty ?? true)
                || bestSummaryChild.urgency > parent.urgency
                || bestSummaryChild.wallOccurredAtMs >= parent.wallOccurredAtMs
            if shouldAdopt {
                effective.summary = bestSummaryChild.summary
                effective.bubbleSource = bestSummaryChild.bubbleSource
                effective.summaryEventId = bestSummaryChild.summaryEventId
                effective.agentSayHoldUntilDone = bestSummaryChild.agentSayHoldUntilDone
            }
        }

        return effective
    }

    private func sortedSessionsLocked(for harness: HarnessID) -> [SessionRecord] {
        activeSessions.values
            .filter { $0.key.harness == harness }
            .map { effectiveRecordWithFoldedChildrenLocked(for: $0) }
            .sorted { SessionAggregationPolicy.isHigherPriority($0.arbitrationKey, than: $1.arbitrationKey) }
    }

    private func hasAskingForTargetLocked(_ target: PetTarget) -> Bool {
        switch target {
        case .harness(let harness):
            return activeSessions.values.contains {
                $0.key.harness == harness && effectiveRecordWithFoldedChildrenLocked(for: $0).urgency == .asking
            }
        case .orcaBot(let botId):
            let norm = BotIdNormalizer.canonicalOrcaBotSlug(from: botId) ?? BotIdNormalizer.normalize(botId) ?? botId
            return activeSessions.values.contains {
                $0.key.harness == .orca
                    && $0.key.botNamespace == norm
                    && effectiveRecordWithFoldedChildrenLocked(for: $0).urgency == .asking
            }
        }
    }

    private func buildSnapshotLocked(
        reading: SessionClockReading,
        context: SnapshotContext
    ) -> Snapshot {
        var harnessesToInclude: [HarnessID] = HarnessID.firstClassHarnesses
        let hasPaseoState = activeSessions.keys.contains { $0.harness == .paseo }
            || context.detectedHarnesses.contains(.paseo)
            || context.selectedPetPackIds[.paseo] != nil
        if hasPaseoState {
            harnessesToInclude.append(.paseo)
        }
        let hasExternalState = activeSessions.keys.contains { $0.harness == .external }
            || context.detectedHarnesses.contains(.external)
            || context.selectedPetPackIds[.external] != nil
        if hasExternalState {
            harnessesToInclude.append(.external)
        }

        let harnessSnapshots: [HarnessSnapshot] = harnessesToInclude.map { harness in
            let records = sortedSessionsLocked(for: harness)
            let top = records.first
            let urgency = top?.urgency ?? .idle
            let badgeCount = SessionAggregationPolicy.badgeCount(urgencies: records.map(\.urgency))
            let connection = connections[harness]?.snapshot ?? HarnessConnectionSnapshot(state: .notConnected)
            let target = PetTarget.harness(harness)
            let assignment = context.assignedPetPacks[harness] ?? PetPackAssignment(
                packId: "__procedural__:\(harness.rawValue)",
                displayName: harness.displayName,
                isProcedural: true
            )

            // Orca named-bot split vs merge is purely a projection change; underlying sessions stay isolated.
            let namedBots: [NamedBotSnapshot]
            if harness.isOrca && orcaSplitNamedBots {
                var grouped: [String: [SessionRecord]] = [:]
                for rec in records {
                    if let bot = rec.key.botNamespace {
                        grouped[bot, default: []].append(rec)
                    }
                }
                namedBots = grouped.keys.sorted().map { botId in
                    let botRecords = (grouped[botId] ?? []).sorted {
                        SessionAggregationPolicy.isHigherPriority($0.arbitrationKey, than: $1.arbitrationKey)
                    }
                    let botTop = botRecords.first
                    let botTarget = PetTarget.orcaBot(botId: botId)
                    let botPack = Self.lookupOrcaContextValue(forSlug: botId, in: context.orcaBotAssignedPacks) ?? assignment
                    let botDisplayName = Self.lookupOrcaContextValue(forSlug: botId, in: context.orcaBotDisplayNames)
                        ?? botTop?.displayName
                        ?? BotIdNormalizer.defaultDisplayName(for: botId)
                    let botColor = Self.lookupOrcaContextValue(forSlug: botId, in: context.orcaBotAccentColors)
                        ?? harness.defaultAccentColorHex
                    return NamedBotSnapshot(
                        botId: botId,
                        displayName: botDisplayName,
                        accentColorHex: botColor,
                        urgency: botTop?.urgency ?? .idle,
                        activity: botTop?.activity,
                        badgeCount: SessionAggregationPolicy.badgeCount(urgencies: botRecords.map(\.urgency)),
                        sessions: botRecords.map(\.snapshot),
                        assignedPetPackId: botPack.packId,
                        assignedPetName: botPack.displayName,
                        isProcedural: botPack.isProcedural,
                        hidden: context.hiddenTargets.contains(botTarget),
                        anchored: context.anchoredTargets.contains(botTarget),
                        peekEdge: context.peekEdges[botTarget] ?? .none
                    )
                }.sorted { lhs, rhs in
                    if lhs.urgency != rhs.urgency {
                        return lhs.urgency > rhs.urgency
                    }
                    let lTop = lhs.sessions.first
                    let rTop = rhs.sessions.first
                    if let lTop, let rTop {
                        let lk = SessionAggregationPolicy.ArbitrationKey(urgency: lTop.urgency, occurredAtMs: lTop.occurredAtMs, eventId: lTop.lastEventId, sessionKey: lTop.key)
                        let rk = SessionAggregationPolicy.ArbitrationKey(urgency: rTop.urgency, occurredAtMs: rTop.occurredAtMs, eventId: rTop.lastEventId, sessionKey: rTop.key)
                        if lk != rk {
                            return SessionAggregationPolicy.isHigherPriority(lk, than: rk)
                        }
                    }
                    return lhs.botId < rhs.botId
                }
            } else {
                namedBots = []
            }

            return HarnessSnapshot(
                harness: harness,
                displayName: harness.displayName,
                detected: context.detectedHarnesses.contains(harness),
                connection: connection,
                urgency: urgency,
                activity: top?.activity,
                activeSessionCount: records.count,
                badgeCount: badgeCount,
                sessions: records.map(\.snapshot),
                namedBots: namedBots,
                selectedPetPackId: context.selectedPetPackIds[harness],
                assignedPetPackId: assignment.packId,
                assignedPetName: assignment.displayName,
                isProcedural: assignment.isProcedural,
                proxyBotId: context.proxyBotIds[harness],
                pinnedAlwaysVisible: context.pinnedHarnesses.contains(harness),
                hidden: context.hiddenTargets.contains(target),
                anchored: context.anchoredTargets.contains(target),
                peekEdge: context.peekEdges[target] ?? .none,
                hostBinding: top?.hostBinding
            )
        }

        let interactions = activeInteractions.values
            .filter { $0.expiresAtContinuousMs > reading.continuousMs }
            .sorted { $0.insertOrder < $1.insertOrder }
            .map(\.summary)

        return Snapshot(
            schemaVersion: StageProtocol.snapshotSchemaVersion,
            generatedAtMs: reading.wallMs,
            runtimeState: context.runtimeState,
            pausedUntilMs: context.pausedUntilMs,
            visible: context.visible,
            visibilityReason: context.visibilityReason,
            language: context.language,
            harnesses: harnessSnapshots,
            activeInteractions: interactions,
            orcaSplitNamedBots: orcaSplitNamedBots,
            diagnostics: context.diagnostics
        )
    }

    private func notifyChangeOutsideLock(_ snapshot: Snapshot) {
        guard let onSnapshotChange else { return }
        callbackQueue.async {
            onSnapshotChange(snapshot)
        }
    }

    private func takeInsertOrder() -> UInt64 {
        let current = nextInsertOrder
        nextInsertOrder &+= 1
        return current
    }

    /// Resolves Orca named-bot metadata from `SnapshotContext` accepting both canonical `"orca:<slug>"`
    /// keys (as built by `StageController`) and bare `<slug>` keys (preferring `"orca:<slug>"` when both exist).
    private static func lookupOrcaContextValue<V>(forSlug slug: String, in map: [String: V]) -> V? {
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        if let namespaced = map[entityId] {
            return namespaced
        }
        if let bare = map[slug] {
            return bare
        }
        return nil
    }

    private static func tombstoneReason(for urgency: UrgencyLevel) -> TombstoneReason {
        switch urgency {
        case .done: return .completed
        case .failed: return .failed
        case .idle, .working, .asking: return .idle
        }
    }

    private static func turnTombstoneKey(sessionCanonicalKey: String, turnId: String) -> String {
        "\(sessionCanonicalKey)\0\(turnId)"
    }

    private static func supersededConnectionKey(harness: HarnessID, connectionId: String) -> String {
        "\(harness.rawValue)\0\(connectionId)"
    }

    private static func normalizeConnectionId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func legacyIsolatedSessionKey(from key: SessionKey) -> SessionKey {
        if key.isAnonymous {
            let suffix = String(key.sessionId.dropFirst(SessionKey.anonymousPrefix.count))
            return SessionKey(
                harness: key.harness,
                sessionId: "\(SessionKey.anonymousPrefix)legacy:\(suffix)",
                botNamespace: key.botNamespace
            )
        }
        return SessionKey(
            harness: key.harness,
            sessionId: "legacy:\(key.sessionId)",
            botNamespace: key.botNamespace
        )
    }

    private static func scopedDedupKey(
        event: Event,
        connectionId: String?,
        legacyIsolated: Bool
    ) -> String {
        if legacyIsolated {
            return "\(event.harness.rawValue)\0legacy\0\(event.eventId)"
        }
        if let connectionId {
            return "\(event.harness.rawValue)\0conn:\(connectionId)\0\(event.eventId)"
        }
        return event.dedupKey
    }

    private static func scopedFingerprintKey(
        harness: HarnessID,
        fingerprint: String,
        connectionId: String?,
        legacyIsolated: Bool
    ) -> String {
        if legacyIsolated {
            return "\(harness.rawValue)\0legacy\0fp\0\(fingerprint)"
        }
        if let connectionId {
            return "\(harness.rawValue)\0conn:\(connectionId)\0fp\0\(fingerprint)"
        }
        return "\(harness.rawValue)|\(fingerprint)"
    }

    private static func isNewerGeneration(_ incoming: UInt64?, than existing: UInt64?) -> Bool {
        guard let incoming else { return false }
        guard let existing else { return true }
        return incoming > existing
    }

    private static func isGenerationTransition(
        existingConnectionId: String?,
        existingGeneration: UInt64?,
        incomingConnectionId: String?,
        incomingGeneration: UInt64?
    ) -> Bool {
        if isNewerGeneration(incomingGeneration, than: existingGeneration) {
            return true
        }
        if existingConnectionId == nil && incomingConnectionId != nil {
            return true
        }
        if let existingConnectionId, let incomingConnectionId, existingConnectionId != incomingConnectionId {
            return true
        }
        return false
    }

    private static func areParentAndChildCompatible(parent: SessionRecord, child: SessionRecord) -> Bool {
        if parent.isLegacyIsolated != child.isLegacyIsolated {
            return false
        }
        if parent.key.harness == child.key.harness,
           let parentConn = parent.connectionId,
           let childConn = child.connectionId,
           parentConn != childConn {
            return false
        }
        return true
    }
}

private extension SessionRecord {
    var recordIfPresent: SessionRecord { self }
}
