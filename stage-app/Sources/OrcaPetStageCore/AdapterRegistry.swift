import Foundation

// MARK: - Standalone Hook Overlap State

public enum StandaloneHookInstallState: String, Equatable, Sendable {
    case installed
    case notInstalled = "not_installed"
    case unknown
}

// MARK: - Adapter Claims & Diagnostics

public struct AdapterClaim: Equatable, Hashable, Sendable {
    public let sessionId: String
    public let agentIdDigest: String
    public let provider: String
    public let providerSessionDigest: String
    public let certified: Bool

    public init(
        sessionId: String,
        agentIdDigest: String,
        provider: String,
        providerSessionDigest: String,
        certified: Bool
    ) {
        self.sessionId = sessionId
        self.agentIdDigest = agentIdDigest
        self.provider = AdapterTupleDigest.canonicalProvider(provider)
        self.providerSessionDigest = providerSessionDigest
        self.certified = certified
    }

    public func matches(canonicalProvider: String, digest: String) -> Bool {
        certified && provider == canonicalProvider && providerSessionDigest == digest
    }
}

public struct AdapterOverlapDiagnostic: Equatable, Sendable {
    public let provider: String
    public let action: String
    public let reason: String

    public init(provider: String, action: String, reason: String) {
        self.provider = provider
        self.action = action
        self.reason = reason
    }

    public func jsonObject() -> [String: Any] {
        [
            "provider": provider,
            "action": action,
            "reason": reason
        ]
    }
}

public enum AdapterOverlapDecision: Equatable, Sendable {
    case allow
    case deferToStandalone(reason: String)
}

public enum StandaloneClaimDecision: Equatable, Sendable {
    case admitStandalone
    case suppressForAdapterClaim
}

// MARK: - Multi-Instance Lease Registry

public struct AdapterLeaseKey: Hashable, Sendable {
    public let source: EventSource
    public let instanceId: String

    public init(source: EventSource, instanceId: String) {
        self.source = source
        self.instanceId = instanceId
    }
}

public enum AdapterLeaseError: Error, Equatable, Sendable {
    case unsupportedAdapter
    case invalidField(String)
    case missingConnectionId
    case writerConflict
    case sessionOwnerConflict
    case leaseExpired
    case leaseRevoked

    public var code: String {
        switch self {
        case .unsupportedAdapter: return "unsupported_adapter"
        case .invalidField(let field): return "invalid_field_\(field)"
        case .missingConnectionId: return "missing_connection_id"
        case .writerConflict: return "writer_conflict"
        case .sessionOwnerConflict: return "session_owner_conflict"
        case .leaseExpired: return "lease_expired"
        case .leaseRevoked: return "lease_revoked"
        }
    }

    public var httpStatus: Int {
        switch self {
        case .unsupportedAdapter, .invalidField:
            return 400
        case .missingConnectionId, .writerConflict, .sessionOwnerConflict, .leaseExpired, .leaseRevoked:
            return 409
        }
    }

    public var httpStatusText: String {
        httpStatus == 409 ? "Conflict" : "Bad Request"
    }
}

public struct AdapterCapabilitiesResponse: Equatable, Sendable {
    public let serverEpoch: String
    public let matchingKey: String
    public let matchingAlgorithm: String
    public let supportedAdapters: [String]
    public let certifiedOverlapProviders: [String]
    public let overlapPolicy: String

    public func jsonObject() -> [String: Any] {
        [
            "ok": true,
            "v": 1,
            "server_epoch": serverEpoch,
            "matching_key": matchingKey,
            "matching_algorithm": matchingAlgorithm,
            "supported_adapters": supportedAdapters,
            "certified_overlap_providers": certifiedOverlapProviders,
            "overlap_policy": overlapPolicy
        ]
    }
}

public struct AdapterRegisterResult: Equatable, Sendable {
    public let source: EventSource
    public let instanceId: String
    public let connectionId: String
    public let generation: UInt64
    public let leaseDurationMs: Int64
    public let renewIntervalMs: Int64
    public let serverEpoch: String
    public let matchingKey: String
    public let supportedFeatures: [String]

    public func jsonObject() -> [String: Any] {
        [
            "ok": true,
            "v": 1,
            "source": source.rawValue,
            "instance_id": instanceId,
            "connection_id": connectionId,
            "generation": generation,
            "lease_duration_ms": leaseDurationMs,
            "renew_interval_ms": renewIntervalMs,
            "server_epoch": serverEpoch,
            "matching_key": matchingKey,
            "supported_features": supportedFeatures
        ]
    }
}

public struct AdapterRenewResult: Equatable, Sendable {
    public let connectionId: String
    public let generation: UInt64
    public let leaseDurationMs: Int64
    public let reconciledDropped: Int
    public let droppedSessionIds: [String]
    public let overlapDiagnostics: [AdapterOverlapDiagnostic]

    public func jsonObject() -> [String: Any] {
        [
            "ok": true,
            "connection_id": connectionId,
            "generation": generation,
            "lease_duration_ms": leaseDurationMs,
            "reconciled_dropped": reconciledDropped,
            "overlap_diagnostics": overlapDiagnostics.map { $0.jsonObject() }
        ]
    }
}

public struct AdapterReleaseResult: Equatable, Sendable {
    public let revoked: Bool
    public let clearedSessions: Int
    public let clearedSessionIds: [String]

    public func jsonObject() -> [String: Any] {
        [
            "ok": true,
            "revoked": revoked,
            "cleared_sessions": clearedSessions
        ]
    }
}

public struct AdapterValidatedLease: Equatable, Sendable {
    public let key: AdapterLeaseKey
    public let connectionId: String
    public let generation: UInt64
    public let expiresAtMs: Int64
}

/// Thread-safe multi-instance adapter lease registry keyed by `(source, instance_id)` with
/// opaque `connection_id` lookup, claim arbitration, conservative overlap policy, and turn-latching.
///
/// Never exposes `matching_key` or lease secrets in `GET /state` or `GET /health`.
public final class AdapterRegistry: @unchecked Sendable {
    public static let defaultLeaseDurationMs: Int64 = 30_000
    public static let defaultRenewIntervalMs: Int64 = 10_000
    public static let supportedAdapters: [String] = ["paseo"]
    public static let supportedFeatures: [String] = [
        "directory_v1",
        "hooks_v1",
        "claim_arbitration_v1"
    ]
    public static let overlapPolicyName = "conservative_standalone_on_unverified"
    static let maxHistoryIds = 512
    static let maxInactiveLeaseRecords = 512
    private static let maxLatches = 2048
    private static let latchTTLMs: Int64 = 600_000

    private struct LeaseRecord {
        let key: AdapterLeaseKey
        let connectionId: String
        let writerNonce: String
        let generation: UInt64
        var expiresAtMs: Int64
        var capabilities: [String]
        var ownedSessionIds: Set<String>
        var admittedSessionIds: Set<String>
        var claims: [AdapterClaim]
    }

    private enum TurnLatchWinner {
        case adapter(connectionId: String)
        case standalone
    }

    private struct TurnLatchKey: Hashable {
        let provider: String
        let digest: String
        let turnId: String
    }

    private struct TurnLatchEntry {
        let winner: TurnLatchWinner
        let expiresAtMs: Int64
    }

    public let serverEpoch: String
    public let matchingKey: String
    public let leaseDurationMs: Int64
    public let renewIntervalMs: Int64

    /// Global lock order: `operationLock` -> `SessionStore.queue` -> `lock` (leaf lock).
    /// `lock` must never call into `SessionStore` or external callbacks.
    private let operationLock = NSLock()
    private let lock = NSLock()
    private let certifiedOverlapProviders: Set<String>
    private let standaloneHookStatusProvider: @Sendable (String) -> StandaloneHookInstallState

    // Active leases ONLY; revoked/expired leases are removed immediately and bounded below.
    private var leasesByKey: [AdapterLeaseKey: LeaseRecord] = [:]
    private var leaseKeyByConnectionId: [String: AdapterLeaseKey] = [:]
    // Authoritative server-side ownership populated ONLY by accepted ingests under a live lease.
    private var sessionOwners: [String: AdapterLeaseKey] = [:]
    // Bounded FIFO rings preserving recent terminal classification and generation continuity.
    private var inactiveGenerationByKey: [AdapterLeaseKey: UInt64] = [:]
    private var inactiveKeyOrder: [AdapterLeaseKey] = []
    private var revokedConnectionIds: Set<String> = []
    private var revokedConnectionOrder: [String] = []
    private var expiredConnectionIds: Set<String> = []
    private var expiredConnectionOrder: [String] = []
    private var turnLatches: [TurnLatchKey: TurnLatchEntry] = [:]
    private var turnLatchOrder: [TurnLatchKey] = []

    public init(
        serverEpoch: String = "epoch_\(AdapterTupleDigest.randomHex(bytes: 16))",
        matchingKey: String = AdapterTupleDigest.randomHex(bytes: 32),
        leaseDurationMs: Int64 = AdapterRegistry.defaultLeaseDurationMs,
        renewIntervalMs: Int64 = AdapterRegistry.defaultRenewIntervalMs,
        certifiedOverlapProviders: Set<String> = [],
        standaloneHookStatusProvider: @escaping @Sendable (String) -> StandaloneHookInstallState = { _ in .unknown }
    ) {
        self.serverEpoch = serverEpoch
        self.matchingKey = matchingKey
        self.leaseDurationMs = max(1_000, leaseDurationMs)
        self.renewIntervalMs = max(500, renewIntervalMs)
        self.certifiedOverlapProviders = Set(certifiedOverlapProviders.map { AdapterTupleDigest.canonicalProvider($0) })
        self.standaloneHookStatusProvider = standaloneHookStatusProvider
    }

    // MARK: - Capabilities

    public func capabilities() -> AdapterCapabilitiesResponse {
        lock.lock()
        let certified = certifiedOverlapProviders.sorted()
        lock.unlock()
        return AdapterCapabilitiesResponse(
            serverEpoch: serverEpoch,
            matchingKey: matchingKey,
            matchingAlgorithm: AdapterTupleDigest.matchingAlgorithm,
            supportedAdapters: Self.supportedAdapters,
            certifiedOverlapProviders: certified,
            overlapPolicy: Self.overlapPolicyName
        )
    }

    /// Serializes compound Paseo lease-check, `SessionStore` mutation, and ownership updates
    /// so competing instances, renews, releases, and sweeps cannot race.
    public func withSerializedLeaseOperation<T>(_ body: () -> T) -> T {
        operationLock.lock()
        defer { operationLock.unlock() }
        return body()
    }

    /// Expires stale leases and invokes `removeSessions` outside the internal leaf lock
    /// (serialized under `operationLock` to prevent lock inversion and races).
    @discardableResult
    public func sweepExpiredLeases(
        nowMs: Int64,
        removeSessions: ([String]) -> Void
    ) -> [String] {
        operationLock.lock()
        defer { operationLock.unlock() }
        let expiredIds = expireStaleLeases(nowMs: nowMs)
        if !expiredIds.isEmpty {
            removeSessions(expiredIds)
        }
        return expiredIds
    }

    // MARK: - Lease Lifecycle

    public func register(
        source: EventSource,
        instanceId: String,
        writerNonce: String,
        capabilities: [String],
        nowMs: Int64
    ) -> (result: Result<AdapterRegisterResult, AdapterLeaseError>, expiredSessionIds: [String]) {
        guard source == .paseo else {
            return (.failure(.unsupportedAdapter), [])
        }
        guard AdapterTupleDigest.isValidInstanceId(instanceId) else {
            return (.failure(.invalidField("instance_id")), [])
        }
        guard AdapterTupleDigest.isValidWriterNonce(writerNonce) else {
            return (.failure(.invalidField("writer_nonce")), [])
        }

        let key = AdapterLeaseKey(source: source, instanceId: instanceId)
        let boundedCaps = Array(capabilities.prefix(16)).filter { AdapterTupleDigest.isValidAdapterProvider($0) }

        lock.lock()
        defer { lock.unlock() }

        let expiredSessions = expireStaleLeasesLocked(nowMs: nowMs)

        if var existing = leasesByKey[key] {
            if existing.writerNonce == writerNonce {
                // Idempotent same-nonce retry while lease is live.
                existing.expiresAtMs = nowMs + leaseDurationMs
                existing.capabilities = boundedCaps
                leasesByKey[key] = existing
                return (
                    .success(AdapterRegisterResult(
                        source: source,
                        instanceId: instanceId,
                        connectionId: existing.connectionId,
                        generation: existing.generation,
                        leaseDurationMs: leaseDurationMs,
                        renewIntervalMs: renewIntervalMs,
                        serverEpoch: serverEpoch,
                        matchingKey: matchingKey,
                        supportedFeatures: Self.supportedFeatures
                    )),
                    expiredSessions
                )
            }
            return (.failure(.writerConflict), expiredSessions)
        }

        let prevGeneration = consumeInactiveGenerationLocked(for: key) ?? 0
        let nextGeneration = prevGeneration &+ 1
        let newConnId = Self.mintConnectionId()
        let fresh = LeaseRecord(
            key: key,
            connectionId: newConnId,
            writerNonce: writerNonce,
            generation: nextGeneration,
            expiresAtMs: nowMs + leaseDurationMs,
            capabilities: boundedCaps,
            ownedSessionIds: [],
            admittedSessionIds: [],
            claims: []
        )
        leasesByKey[key] = fresh
        leaseKeyByConnectionId[newConnId] = key
        return (
            .success(AdapterRegisterResult(
                source: source,
                instanceId: instanceId,
                connectionId: newConnId,
                generation: nextGeneration,
                leaseDurationMs: leaseDurationMs,
                renewIntervalMs: renewIntervalMs,
                serverEpoch: serverEpoch,
                matchingKey: matchingKey,
                supportedFeatures: Self.supportedFeatures
            )),
            expiredSessions
        )
    }

    public func renew(
        source: EventSource,
        instanceId: String,
        connectionId: String,
        writerNonce: String,
        activeSessionIds: [String],
        claims: [AdapterClaim],
        nowMs: Int64
    ) -> (result: Result<AdapterRenewResult, AdapterLeaseError>, expiredSessionIds: [String]) {
        guard source == .paseo else {
            return (.failure(.unsupportedAdapter), [])
        }
        guard AdapterTupleDigest.isValidInstanceId(instanceId) else {
            return (.failure(.invalidField("instance_id")), [])
        }
        guard !connectionId.isEmpty else {
            return (.failure(.missingConnectionId), [])
        }
        guard AdapterTupleDigest.isValidWriterNonce(writerNonce) else {
            return (.failure(.invalidField("writer_nonce")), [])
        }

        lock.lock()
        let expiredSessions = expireStaleLeasesLocked(nowMs: nowMs)

        if revokedConnectionIds.contains(connectionId) {
            lock.unlock()
            return (.failure(.leaseRevoked), expiredSessions)
        }
        if expiredConnectionIds.contains(connectionId) {
            lock.unlock()
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard let mappedKey = leaseKeyByConnectionId[connectionId],
              var lease = leasesByKey[mappedKey],
              lease.connectionId == connectionId else {
            lock.unlock()
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard lease.key.source == source, lease.key.instanceId == instanceId else {
            lock.unlock()
            return (.failure(.writerConflict), expiredSessions)
        }
        guard lease.writerNonce == writerNonce else {
            lock.unlock()
            return (.failure(.writerConflict), expiredSessions)
        }

        // Extend lease and compute candidate sessions omitted by this instance.
        // Ownership of candidates is finalized inside the same serialized operation AFTER
        // SessionStore reports which IDs were actually dropped vs preserved in terminal linger.
        lease.expiresAtMs = nowMs + leaseDurationMs
        let activeSet = Set(activeSessionIds)
        let candidateDropped = lease.ownedSessionIds.subtracting(activeSet).sorted()
        lease.claims = Array(claims.prefix(512))
        leasesByKey[mappedKey] = lease

        let uniqueProviders = Array(Set(lease.claims.map { $0.provider })).sorted()
        let certifiedSet = certifiedOverlapProviders
        lock.unlock()

        // Evaluate read-only standalone hook overlap status outside the lock.
        var diagnostics: [AdapterOverlapDiagnostic] = []
        for provider in uniqueProviders {
            if certifiedSet.contains(provider) {
                diagnostics.append(AdapterOverlapDiagnostic(
                    provider: provider,
                    action: "certified_overlap_active",
                    reason: "provider_certified"
                ))
            } else {
                switch standaloneHookStatusProvider(provider) {
                case .installed:
                    diagnostics.append(AdapterOverlapDiagnostic(
                        provider: provider,
                        action: "suppress_paseo_unverified_overlap",
                        reason: "standalone_hook_installed_and_provider_unverified"
                    ))
                case .unknown:
                    diagnostics.append(AdapterOverlapDiagnostic(
                        provider: provider,
                        action: "suppress_paseo_unverified_overlap",
                        reason: "standalone_hook_status_unknown_and_provider_unverified"
                    ))
                case .notInstalled:
                    diagnostics.append(AdapterOverlapDiagnostic(
                        provider: provider,
                        action: "allow_paseo_no_standalone_hook",
                        reason: "standalone_hook_not_installed"
                    ))
                }
            }
        }

        return (
            .success(AdapterRenewResult(
                connectionId: lease.connectionId,
                generation: lease.generation,
                leaseDurationMs: leaseDurationMs,
                reconciledDropped: candidateDropped.count,
                droppedSessionIds: candidateDropped,
                overlapDiagnostics: diagnostics
            )),
            expiredSessions
        )
    }

    public func release(
        source: EventSource,
        instanceId: String,
        connectionId: String,
        writerNonce: String,
        nowMs: Int64
    ) -> (result: Result<AdapterReleaseResult, AdapterLeaseError>, expiredSessionIds: [String]) {
        guard source == .paseo else {
            return (.failure(.unsupportedAdapter), [])
        }
        guard AdapterTupleDigest.isValidInstanceId(instanceId) else {
            return (.failure(.invalidField("instance_id")), [])
        }
        guard !connectionId.isEmpty else {
            return (.failure(.missingConnectionId), [])
        }
        guard AdapterTupleDigest.isValidWriterNonce(writerNonce) else {
            return (.failure(.invalidField("writer_nonce")), [])
        }

        lock.lock()
        defer { lock.unlock() }

        let expiredSessions = expireStaleLeasesLocked(nowMs: nowMs)

        if revokedConnectionIds.contains(connectionId) {
            return (.failure(.leaseRevoked), expiredSessions)
        }
        if expiredConnectionIds.contains(connectionId) {
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard let mappedKey = leaseKeyByConnectionId[connectionId],
              let lease = leasesByKey[mappedKey],
              lease.connectionId == connectionId else {
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard lease.key.source == source,
              lease.key.instanceId == instanceId,
              lease.writerNonce == writerNonce else {
            return (.failure(.writerConflict), expiredSessions)
        }

        let clearedIds = removeLeaseLocked(key: mappedKey, lease: lease, revoked: true).sorted()

        return (
            .success(AdapterReleaseResult(
                revoked: true,
                clearedSessions: clearedIds.count,
                clearedSessionIds: clearedIds
            )),
            expiredSessions
        )
    }

    // MARK: - Event Gate & Ownership Tracking

    public func validateEventLease(
        connectionId: String?,
        source: EventSource,
        sessionId: String? = nil,
        nowMs: Int64
    ) -> (result: Result<AdapterValidatedLease, AdapterLeaseError>, expiredSessionIds: [String]) {
        guard let connectionId, !connectionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (.failure(.missingConnectionId), [])
        }

        lock.lock()
        defer { lock.unlock() }

        let expiredSessions = expireStaleLeasesLocked(nowMs: nowMs)

        if revokedConnectionIds.contains(connectionId) {
            return (.failure(.leaseRevoked), expiredSessions)
        }
        if expiredConnectionIds.contains(connectionId) {
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard let mappedKey = leaseKeyByConnectionId[connectionId],
              let lease = leasesByKey[mappedKey],
              lease.connectionId == connectionId else {
            return (.failure(.leaseExpired), expiredSessions)
        }
        guard lease.key.source == source else {
            return (.failure(.missingConnectionId), expiredSessions)
        }
        if let sessionId, !sessionId.isEmpty,
           let owner = sessionOwners[sessionId], owner != lease.key {
            return (.failure(.sessionOwnerConflict), expiredSessions)
        }
        return (
            .success(AdapterValidatedLease(
                key: lease.key,
                connectionId: lease.connectionId,
                generation: lease.generation,
                expiresAtMs: lease.expiresAtMs
            )),
            expiredSessions
        )
    }

    public func recordAdmittedSession(connectionId: String, sessionId: String) {
        guard !connectionId.isEmpty, !sessionId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let key = leaseKeyByConnectionId[connectionId],
              var lease = leasesByKey[key],
              lease.connectionId == connectionId else {
            return
        }
        if let owner = sessionOwners[sessionId], owner != key {
            return
        }
        sessionOwners[sessionId] = key
        lease.ownedSessionIds.insert(sessionId)
        lease.admittedSessionIds.insert(sessionId)
        leasesByKey[key] = lease
    }

    /// Removes ownership ONLY for sessions actually removed by `SessionStore` during renew.
    /// Terminal `done`/`failed` sessions preserved for their TTL retain lease ownership
    /// until either natural TTL expiry sweep or explicit `/adapters/release` / lease expiry.
    public func finalizeRenewDroppedSessions(connectionId: String, removedIds: [String]) {
        guard !connectionId.isEmpty, !removedIds.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let key = leaseKeyByConnectionId[connectionId],
              var lease = leasesByKey[key],
              lease.connectionId == connectionId else {
            return
        }
        lease.ownedSessionIds.subtract(removedIds)
        lease.admittedSessionIds.subtract(removedIds)
        for sid in removedIds where sessionOwners[sid] == key {
            sessionOwners.removeValue(forKey: sid)
        }
        leasesByKey[key] = lease
    }

    /// Reclaims lease ownership for Paseo sessions whose terminal TTL naturally expired on sweep.
    public func releaseExpiredPaseoSessions(_ sessionIds: [String]) {
        guard !sessionIds.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for sid in sessionIds {
            guard let ownerKey = sessionOwners.removeValue(forKey: sid) else { continue }
            if var lease = leasesByKey[ownerKey] {
                lease.ownedSessionIds.remove(sid)
                lease.admittedSessionIds.remove(sid)
                leasesByKey[ownerKey] = lease
            }
        }
    }

    public func hasLiveLease(for source: EventSource, nowMs: Int64? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for lease in leasesByKey.values where lease.key.source == source {
            if let nowMs {
                if nowMs < lease.expiresAtMs {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    @discardableResult
    public func expireStaleLeases(nowMs: Int64) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return expireStaleLeasesLocked(nowMs: nowMs)
    }

    // MARK: - Overlap Policy & Certified Claim Arbitration

    public func evaluatePaseoEventOverlap(provider: String?) -> AdapterOverlapDecision {
        guard let provider, !provider.isEmpty else {
            // No provider declared -> allow (no unverified provider overlap claimed).
            return .allow
        }
        let canon = AdapterTupleDigest.canonicalProvider(provider)
        lock.lock()
        let isCertified = certifiedOverlapProviders.contains(canon)
        lock.unlock()
        if isCertified {
            return .allow
        }
        switch standaloneHookStatusProvider(canon) {
        case .notInstalled:
            return .allow
        case .installed, .unknown:
            return .deferToStandalone(reason: "unverified_overlap_deferred_to_standalone")
        }
    }

    /// Returns `true` if a standalone CLI turn already won the latch for this Paseo session & turn.
    public func shouldPaseoYieldToStandaloneLatch(
        connectionId: String,
        sessionId: String?,
        turnId: String?,
        nowMs: Int64
    ) -> Bool {
        guard let sessionId, let turnId, !turnId.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        pruneLatchesLocked(nowMs: nowMs)
        guard let key = leaseKeyByConnectionId[connectionId],
              let lease = leasesByKey[key],
              lease.connectionId == connectionId else {
            return false
        }
        for claim in lease.claims where claim.certified && claim.sessionId == sessionId {
            let latchKey = TurnLatchKey(provider: claim.provider, digest: claim.providerSessionDigest, turnId: turnId)
            if let entry = turnLatches[latchKey], entry.expiresAtMs > nowMs {
                if case .standalone = entry.winner {
                    return true
                }
            }
        }
        return false
    }

    /// Evaluates whether an incoming standalone CLI event with `provider_session_digest`
    /// should be atomically suppressed in favor of a single fresh certified active adapter lease.
    ///
    /// Fails open to `.admitStandalone` on missing digest, uncertified provider, expired/revoked lease,
    /// unadmitted Paseo actor, CLI-latched turn, or ambiguous multi-lease match.
    public func evaluateStandaloneClaimArbitration(
        harness: HarnessID,
        providerSessionDigest: String?,
        turnId: String?,
        nowMs: Int64
    ) -> (decision: StandaloneClaimDecision, expiredSessionIds: [String]) {
        guard let digest = providerSessionDigest, AdapterTupleDigest.isLowercaseHex64(digest) else {
            return (.admitStandalone, [])
        }
        let canon = AdapterTupleDigest.canonicalProvider(harness.rawValue)

        lock.lock()
        defer { lock.unlock() }

        let expiredSessions = expireStaleLeasesLocked(nowMs: nowMs)
        pruneLatchesLocked(nowMs: nowMs)

        guard certifiedOverlapProviders.contains(canon) else {
            return (.admitStandalone, expiredSessions)
        }

        // Match fresh active leases that hold a certified claim for `(canon, digest)` AND have admitted the Paseo session.
        var matchingLeaseConnIds: [String] = []
        for lease in leasesByKey.values where nowMs < lease.expiresAtMs {
            let matched = lease.claims.contains { claim in
                claim.matches(canonicalProvider: canon, digest: digest)
                    && lease.admittedSessionIds.contains(claim.sessionId)
            }
            if matched {
                matchingLeaseConnIds.append(lease.connectionId)
            }
        }

        guard matchingLeaseConnIds.count == 1, let winningConnId = matchingLeaseConnIds.first else {
            // Zero matches or ambiguous multi-lease match -> fail-open to standalone CLI.
            if matchingLeaseConnIds.isEmpty, let turnId, !turnId.isEmpty {
                let latchKey = TurnLatchKey(provider: canon, digest: digest, turnId: turnId)
                recordLatchLocked(key: latchKey, winner: .standalone, expiresAtMs: nowMs + Self.latchTTLMs)
            }
            return (.admitStandalone, expiredSessions)
        }

        if let turnId, !turnId.isEmpty {
            let latchKey = TurnLatchKey(provider: canon, digest: digest, turnId: turnId)
            if let existing = turnLatches[latchKey], existing.expiresAtMs > nowMs {
                if case .standalone = existing.winner {
                    return (.admitStandalone, expiredSessions)
                }
            }
            recordLatchLocked(key: latchKey, winner: .adapter(connectionId: winningConnId), expiresAtMs: nowMs + Self.latchTTLMs)
        }

        return (.suppressForAdapterClaim, expiredSessions)
    }

    internal func internalCounts() -> (
        activeLeases: Int,
        reverseMappings: Int,
        revokedHistory: Int,
        expiredHistory: Int,
        inactiveGenerations: Int,
        sessionOwners: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            activeLeases: leasesByKey.count,
            reverseMappings: leaseKeyByConnectionId.count,
            revokedHistory: revokedConnectionIds.count,
            expiredHistory: expiredConnectionIds.count,
            inactiveGenerations: inactiveGenerationByKey.count,
            sessionOwners: sessionOwners.count
        )
    }

    // MARK: - Helpers

    private static func mintConnectionId() -> String {
        "paseo_c_\(AdapterTupleDigest.randomHex(bytes: 16))"
    }

    private func removeLeaseLocked(key: AdapterLeaseKey, lease: LeaseRecord, revoked: Bool) -> [String] {
        var cleared: [String] = []
        cleared.reserveCapacity(lease.ownedSessionIds.count)
        for sid in lease.ownedSessionIds {
            if sessionOwners[sid] == key {
                sessionOwners.removeValue(forKey: sid)
                cleared.append(sid)
            }
        }
        leasesByKey.removeValue(forKey: key)
        if leaseKeyByConnectionId[lease.connectionId] == key {
            leaseKeyByConnectionId.removeValue(forKey: lease.connectionId)
        }
        recordInactiveGenerationLocked(key: key, generation: lease.generation)
        if revoked {
            recordRevokedLocked(lease.connectionId)
        } else {
            recordExpiredLocked(lease.connectionId)
        }
        clearLatchesLocked(forConnectionId: lease.connectionId)
        return cleared
    }

    private func expireStaleLeasesLocked(nowMs: Int64) -> [String] {
        var expiredLeases: [(AdapterLeaseKey, LeaseRecord)] = []
        for (key, lease) in leasesByKey where nowMs >= lease.expiresAtMs {
            expiredLeases.append((key, lease))
        }
        var expiredSessionIds: [String] = []
        for (key, lease) in expiredLeases {
            expiredSessionIds.append(contentsOf: removeLeaseLocked(key: key, lease: lease, revoked: false))
        }
        return expiredSessionIds
    }

    private func recordInactiveGenerationLocked(key: AdapterLeaseKey, generation: UInt64) {
        if inactiveGenerationByKey[key] != nil {
            inactiveKeyOrder.removeAll { $0 == key }
        }
        inactiveGenerationByKey[key] = generation
        inactiveKeyOrder.append(key)
        while inactiveKeyOrder.count > Self.maxInactiveLeaseRecords {
            inactiveGenerationByKey.removeValue(forKey: inactiveKeyOrder.removeFirst())
        }
    }

    private func consumeInactiveGenerationLocked(for key: AdapterLeaseKey) -> UInt64? {
        guard let prev = inactiveGenerationByKey.removeValue(forKey: key) else {
            return nil
        }
        inactiveKeyOrder.removeAll { $0 == key }
        return prev
    }

    private func recordRevokedLocked(_ connectionId: String) {
        if revokedConnectionIds.insert(connectionId).inserted {
            revokedConnectionOrder.append(connectionId)
            while revokedConnectionOrder.count > Self.maxHistoryIds {
                revokedConnectionIds.remove(revokedConnectionOrder.removeFirst())
            }
        }
    }

    private func recordExpiredLocked(_ connectionId: String) {
        if expiredConnectionIds.insert(connectionId).inserted {
            expiredConnectionOrder.append(connectionId)
            while expiredConnectionOrder.count > Self.maxHistoryIds {
                expiredConnectionIds.remove(expiredConnectionOrder.removeFirst())
            }
        }
    }

    private func recordLatchLocked(key: TurnLatchKey, winner: TurnLatchWinner, expiresAtMs: Int64) {
        if turnLatches[key] == nil {
            turnLatchOrder.append(key)
        }
        turnLatches[key] = TurnLatchEntry(winner: winner, expiresAtMs: expiresAtMs)
        while turnLatchOrder.count > Self.maxLatches {
            let oldest = turnLatchOrder.removeFirst()
            turnLatches.removeValue(forKey: oldest)
        }
    }

    private func pruneLatchesLocked(nowMs: Int64) {
        var kept: [TurnLatchKey] = []
        kept.reserveCapacity(turnLatchOrder.count)
        for key in turnLatchOrder {
            if let entry = turnLatches[key], entry.expiresAtMs > nowMs {
                kept.append(key)
            } else {
                turnLatches.removeValue(forKey: key)
            }
        }
        turnLatchOrder = kept
    }

    private func clearLatchesLocked(forConnectionId connectionId: String) {
        var kept: [TurnLatchKey] = []
        for key in turnLatchOrder {
            if let entry = turnLatches[key] {
                if case .adapter(let owner) = entry.winner, owner == connectionId {
                    turnLatches.removeValue(forKey: key)
                } else {
                    kept.append(key)
                }
            }
        }
        turnLatchOrder = kept
    }
}
