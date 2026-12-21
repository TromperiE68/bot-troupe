import Foundation

// MARK: - Runtime Behavior Policy (Single Source of Truth for Scheduling & Visibility)

/// Runtime view of global and per-Bot stage visibility/linger rules.
/// Constructed directly from `StageConfig` so runtime scheduling never drifts from persisted settings.
public struct StageBehaviorRuntimePolicy: Equatable, Sendable {
    public static var defaultLingerSecondsValue: Double { StageConfig.defaultLingerSeconds }

    public var maxVisiblePets: Int
    public var defaultKeepVisibleWhileWorking: Bool
    public var defaultLingerSeconds: Double
    /// Optional per-Bot overrides keyed by canonical `"orca:<slug>"` (or unambiguous non-harness legacy flat slug).
    public var botKeepVisibleWhileWorking: [String: Bool]
    /// Optional per-Bot linger overrides in seconds (`0` = immediate exit).
    public var botLingerSeconds: [String: Double]

    public init(
        maxVisiblePets: Int = StageConfig.defaultMaxConcurrentPets,
        defaultKeepVisibleWhileWorking: Bool = false,
        defaultLingerSeconds: Double = StageConfig.defaultLingerSeconds,
        botKeepVisibleWhileWorking: [String: Bool] = [:],
        botLingerSeconds: [String: Double] = [:]
    ) {
        self.maxVisiblePets = StageConfig.clampMaxConcurrentPets(maxVisiblePets)
        self.defaultKeepVisibleWhileWorking = defaultKeepVisibleWhileWorking
        self.defaultLingerSeconds = StageConfig.clampLingerSeconds(defaultLingerSeconds)
        self.botKeepVisibleWhileWorking = botKeepVisibleWhileWorking
        self.botLingerSeconds = botLingerSeconds
    }

    /// Derives runtime behavior policy directly from `StageConfig` as the single source of truth
    /// (`maxConcurrentPets` 1...20 default 3, `keepVisibleWhileWorking` default false,
    /// `lingerSeconds` 0...300 default 6.0, and per-Bot override maps).
    public static func fromConfig(_ config: StageConfig) -> StageBehaviorRuntimePolicy {
        StageBehaviorRuntimePolicy(
            maxVisiblePets: config.maxVisiblePets,
            defaultKeepVisibleWhileWorking: config.keepVisibleWhileWorking,
            defaultLingerSeconds: config.lingerSeconds,
            botKeepVisibleWhileWorking: config.botKeepVisibleWhileWorking,
            botLingerSeconds: config.botLingerSeconds
        )
    }

    /// Resolves whether `entityId` should stay visible across app switches while actively working/asking.
    /// Checks explicit per-Bot override (`orca:<slug>` first, then unambiguous non-harness legacy flat slug)
    /// before falling back to `defaultKeepVisibleWhileWorking`.
    public func effectiveKeepVisibleWhileWorking(for entityId: String) -> Bool {
        if let exact = lookupOverride(for: entityId, in: botKeepVisibleWhileWorking) {
            return exact
        }
        return defaultKeepVisibleWhileWorking
    }

    /// Resolves post-task linger duration (in seconds, `0` = immediate exit, clamped to `StageConfig.lingerSecondsRange`)
    /// for `entityId`. Checks explicit per-Bot override before falling back to `defaultLingerSeconds`.
    public func effectiveLingerSeconds(for entityId: String) -> Double {
        if let exact = lookupOverride(for: entityId, in: botLingerSeconds), exact.isFinite {
            return StageConfig.clampLingerSeconds(exact)
        }
        return defaultLingerSeconds
    }

    /// Returns the set of entity IDs in `snapshot` that are currently eligible for sustained visibility
    /// while actively working or asking (`working` / `asking` and not manually hidden).
    public func keepVisibleWhileWorkingEntityIds(in snapshot: Snapshot) -> Set<String> {
        var result: Set<String> = []
        for harness in snapshot.harnesses {
            if harness.harness.isOrca && snapshot.orcaSplitNamedBots && !harness.namedBots.isEmpty {
                for bot in harness.namedBots {
                    guard !bot.hidden else { continue }
                    let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(bot.botId)"
                    if (bot.urgency == .working || bot.urgency == .asking),
                       effectiveKeepVisibleWhileWorking(for: entityId) {
                        result.insert(entityId)
                    }
                }
            } else {
                guard !harness.hidden else { continue }
                let entityId = harness.harness.rawValue
                if (harness.urgency == .working || harness.urgency == .asking),
                   effectiveKeepVisibleWhileWorking(for: entityId) {
                    result.insert(entityId)
                }
            }
        }
        return result
    }

    private func lookupOverride<T>(for entityId: String, in map: [String: T]) -> T? {
        guard !map.isEmpty, let normalized = StageStateMachine.normalizeEntityId(entityId) else {
            return nil
        }
        if let direct = map[normalized] {
            return direct
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: normalized),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = map[slug] {
            return legacy
        }
        return nil
    }
}

// MARK: - Unique-Bot Visible Cap Resolver (Deterministic Priority & Tie-Breaking)

public enum StageUniqueBotCapResolver {
    public struct Candidate: Equatable, Sendable {
        public let entityId: String
        public let urgency: UrgencyLevel
        public let keepVisibleWhileWorking: Bool
        public let isPinned: Bool
        public let latestOccurredAtMs: Int64

        public init(
            entityId: String,
            urgency: UrgencyLevel,
            keepVisibleWhileWorking: Bool,
            isPinned: Bool,
            latestOccurredAtMs: Int64
        ) {
            self.entityId = entityId
            self.urgency = urgency
            self.keepVisibleWhileWorking = keepVisibleWhileWorking
            self.isPinned = isPinned
            self.latestOccurredAtMs = latestOccurredAtMs
        }
    }

    /// Selects up to `maxVisiblePets` **unique** Bots/entities using deterministic priority:
    /// 1. `asking` (needs user attention)
    /// 2. Active `keepVisibleWhileWorking` (`working` or `asking`)
    /// 3. Explicitly pinned (`isPinned`)
    /// 4. Higher `UrgencyLevel` (`asking > failed > working > done > idle`)
    /// 5. More recent activity (`latestOccurredAtMs` descending)
    /// 6. Canonical `entityId` ascending (stable tie-breaker, zero flicker)
    public static func selectVisibleEntityIds(
        from candidates: [Candidate],
        maxVisiblePets: Int
    ) -> Set<String> {
        let cap = max(1, maxVisiblePets)
        // Deduplicate strictly by unique entityId (multiple sessions on one Bot count as 1).
        var uniqueById: [String: Candidate] = [:]
        for c in candidates {
            if let existing = uniqueById[c.entityId] {
                if isHigherPriority(c, than: existing) {
                    uniqueById[c.entityId] = c
                }
            } else {
                uniqueById[c.entityId] = c
            }
        }
        if uniqueById.count <= cap {
            return Set(uniqueById.keys)
        }
        let sorted = uniqueById.values.sorted { isHigherPriority($0, than: $1) }
        return Set(sorted.prefix(cap).map(\.entityId))
    }

    public static func isHigherPriority(_ lhs: Candidate, than rhs: Candidate) -> Bool {
        let lAsking = (lhs.urgency == .asking)
        let rAsking = (rhs.urgency == .asking)
        if lAsking != rAsking { return lAsking }

        let lKeepWorking = lhs.keepVisibleWhileWorking && (lhs.urgency == .working || lhs.urgency == .asking)
        let rKeepWorking = rhs.keepVisibleWhileWorking && (rhs.urgency == .working || rhs.urgency == .asking)
        if lKeepWorking != rKeepWorking { return lKeepWorking }

        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        if lhs.urgency != rhs.urgency { return lhs.urgency > rhs.urgency }
        if lhs.latestOccurredAtMs != rhs.latestOccurredAtMs {
            return lhs.latestOccurredAtMs > rhs.latestOccurredAtMs
        }
        return lhs.entityId < rhs.entityId
    }
}

// MARK: - Post-Task Linger Tracker (Per-Unique-Bot, Last-Task-End Anchored)

/// Tracks per-Bot post-task linger strictly after a Bot's **last** active task (`working` / `asking`) ends.
/// - Re-entering active work during linger immediately cancels linger without exit flicker.
/// - Duplicate terminal events (`done` / `idle`) never reset or extend an existing linger deadline.
/// - `lingerSeconds == 0` enforces immediate exit (overriding `done`'s short visual hold).
/// - Explicit hide/reset clears linger immediately.
public struct StageBotLingerTracker: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var hadOngoingWork: Bool
        public var lingerUntil: Double?
        public var exitConsumed: Bool

        public init(hadOngoingWork: Bool = false, lingerUntil: Double? = nil, exitConsumed: Bool = false) {
            self.hadOngoingWork = hadOngoingWork
            self.lingerUntil = lingerUntil
            self.exitConsumed = exitConsumed
        }
    }

    public enum Decision: Equatable, Sendable {
        /// Bot is actively working/asking; linger is inactive/cancelled.
        case activeWork
        /// Bot's last task ended and is within its linger window (`now < until`).
        case lingering(until: Double)
        /// Bot should exit immediately (`lingerSeconds == 0` after work ended, or linger expired).
        case forceImmediateExit
        /// Normal default behavior (no active linger override).
        case none
    }

    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    /// Evaluates linger state for `entityId` at timestamp `now`.
    public mutating func evaluate(
        entityId: String,
        urgency: UrgencyLevel,
        lingerSeconds: Double,
        isHidden: Bool,
        now: Double
    ) -> Decision {
        if isHidden {
            entries.removeValue(forKey: entityId)
            return .none
        }

        let clampedLinger = StageConfig.clampLingerSeconds(lingerSeconds)
        var entry = entries[entityId] ?? Entry()

        // Ongoing real work (`working` or `asking`): cancel any linger, arm end-of-work tracking.
        if urgency == .working || urgency == .asking {
            entry.hadOngoingWork = true
            entry.lingerUntil = nil
            entry.exitConsumed = false
            entries[entityId] = entry
            return .activeWork
        }

        // Terminal (`done` / `failed`) or `idle`:
        if entry.hadOngoingWork {
            entry.hadOngoingWork = false
            // Direct `working -> idle` (cancellation, TTL expiry, abnormal termination) exits immediately
            // without adding post-completion linger. Normal task completion (`done` / `failed`) starts
            // the post-task linger timer ONCE.
            if urgency == .idle {
                entries.removeValue(forKey: entityId)
                return .none
            }
            if clampedLinger <= 0.0 {
                entry.lingerUntil = nil
                entry.exitConsumed = true
                entries[entityId] = entry
                return .forceImmediateExit
            }
            let deadline = now + clampedLinger
            entry.lingerUntil = deadline
            entry.exitConsumed = false
            entries[entityId] = entry
            return .lingering(until: deadline)
        }

        // Already exited after linger expired or `lingerSeconds == 0`: keep suppressing stale `done`/`failed`
        // snapshots (e.g. when lingerSeconds < SessionStore.doneTTLSec) until `idle` or new work re-entry.
        if entry.exitConsumed {
            if urgency == .idle {
                entries.removeValue(forKey: entityId)
                return .none
            }
            if urgency == .done || urgency == .failed {
                return .forceImmediateExit
            }
        }

        // Already in an active linger window: NEVER extend on duplicate terminal events!
        if let until = entry.lingerUntil {
            if now < until {
                // If user lowered lingerSeconds to 0 mid-linger, honor immediate exit right away.
                if clampedLinger <= 0.0 {
                    entry.lingerUntil = nil
                    entry.exitConsumed = true
                    entries[entityId] = entry
                    return .forceImmediateExit
                }
                return .lingering(until: until)
            } else {
                // Linger expired!
                if urgency == .done || urgency == .failed {
                    entry.lingerUntil = nil
                    entry.exitConsumed = true
                    entries[entityId] = entry
                    return .forceImmediateExit
                }
                entries.removeValue(forKey: entityId)
                return .none
            }
        }

        // Cold `done` with `lingerSeconds == 0` still honors immediate exit when no work was tracked.
        if urgency == .done && clampedLinger <= 0.0 {
            return .forceImmediateExit
        }

        return .none
    }

    /// Prunes expired linger entries at `now` and returns entity IDs whose linger just expired.
    /// Marks expired entries as `exitConsumed` so stale `.done`/`.failed` snapshots shorter than
    /// `SessionAggregationPolicy.doneTTLSec` do not re-summon the bot before it reaches `.idle`.
    @discardableResult
    public mutating func pruneExpired(now: Double) -> [String] {
        var expired: [String] = []
        for (entityId, entry) in entries {
            if let until = entry.lingerUntil, now >= until {
                expired.append(entityId)
            }
        }
        for id in expired {
            if var entry = entries[id] {
                entry.lingerUntil = nil
                entry.exitConsumed = true
                entries[id] = entry
            }
        }
        return expired.sorted()
    }

    public mutating func clear(entityId: String) {
        entries.removeValue(forKey: entityId)
    }

    public mutating func clearAll() {
        entries.removeAll()
    }

    public func isLingering(entityId: String, at now: Double) -> Bool {
        guard let until = entries[entityId]?.lingerUntil else { return false }
        return now < until
    }
}
