import Foundation

// MARK: - Protocol Constants & Sensitive Field Denylist

/// Shared v0.5.0 protocol constants for the local event API, snapshots, and integration plans.
/// Persisted configuration types remain owned by ConfigStore (do not duplicate config models here).
public enum StageProtocol {
    public static let eventVersion: Int = 2
    public static let snapshotSchemaVersion: Int = 2
    public static let defaultPort: UInt16 = 19882
    public static let maxEventIdLength: Int = 128
    public static let maxIdentifierLength: Int = 128
    public static let maxBasenameLength: Int = 64
    public static let maxDisplayNameLength: Int = 48
    public static let maxBundleIdLength: Int = 128
    public static let maxPayloadBytes: Int = HTTPRequestParser.maxBodyBytes
    /// IEEE-754 safe integer upper bound (`2^53 - 1`) for cross-language JSON interoperability.
    public static let maxSafeJSONInteger: UInt64 = 9_007_199_254_740_991
    /// CLI and external harnesses must never fall back to activating Orca when host binding is missing or stale.
    public static let allowHostFallbackToOrca: Bool = false

    /// Fields prohibited from v2 `POST /event` payloads and diagnostics to avoid storing or logging sensitive text.
    public static let forbiddenSensitiveFieldNames: Set<String> = [
        "prompt",
        "message",
        "last_assistant_message",
        "last-assistant-message",
        "transcript",
        "tool_input",
        "tool_output",
        "args",
        "arguments",
        "stdout",
        "stderr",
        "cwd",
        "full_path",
        "env",
        "command",
        "token",
        "authorization",
        "api_key",
        "secret"
    ]
}

// MARK: - Core Event Contract (POST /event v2, snake_case JSON)

public enum StageEventType: String, Codable, Equatable, Hashable, Sendable {
    case agentStatus = "agent.status"
}

public enum EventSource: String, Codable, Equatable, Hashable, Sendable {
    case hook = "hook"
    case orca = "orca"
    case paseo = "paseo"
}

public enum EventOutcome: String, Codable, Equatable, Hashable, Sendable {
    case success = "success"
    case failure = "failure"
    case cancellation = "cancellation"
}

/// Canonical identifiers for the seven first-class coding tools, Orca (special multi-bot host),
/// and the isolated `external` namespace for unknown or custom integrations.
/// Codable accepts canonical raw values strictly; legacy alias decoding belongs in the decoder slice.
public enum HarnessID: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case deepseekHarness = "deepseek-harness"
    case antigravity = "antigravity"
    case cursor = "cursor"
    case geminiCLI = "gemini-cli"
    case openCode = "opencode"
    case orca = "orca"
    case paseo = "paseo"
    case external = "external"

    public static let sevenTools: [HarnessID] = [
        .claudeCode,
        .codex,
        .deepseekHarness,
        .antigravity,
        .cursor,
        .geminiCLI,
        .openCode
    ]

    public static let firstClassHarnesses: [HarnessID] = sevenTools + [.orca]

    public var isOrca: Bool { self == .orca }
    public var isPaseo: Bool { self == .paseo }
    public var isIsolatedExternal: Bool { self == .external }
    public var isFirstClass: Bool { self != .external }

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .deepseekHarness: return "DeepSeek Harness"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .geminiCLI: return "Gemini CLI"
        case .openCode: return "OpenCode"
        case .orca: return "Orca"
        case .paseo: return "Paseo"
        case .external: return "External"
        }
    }

    /// Key used by the hook installer script for the seven supported tools.
    public var integrationKey: String? {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .deepseekHarness: return "dsh"
        case .antigravity: return "antigravity"
        case .cursor: return "cursor"
        case .geminiCLI: return "gemini"
        case .openCode: return "opencode"
        case .orca, .paseo, .external: return nil
        }
    }

    public var defaultAccentColorHex: String {
        switch self {
        case .claudeCode: return "#DC8464"
        case .codex: return "#68AD7D"
        case .deepseekHarness: return "#6C9BD2"
        case .antigravity: return "#8D7AC4"
        case .cursor: return "#58A8A8"
        case .geminiCLI: return "#7E8EC9"
        case .openCode: return "#D99B52"
        case .orca: return "#5E90B5"
        case .paseo: return "#4E9F8E"
        case .external: return "#CC9D68"
        }
    }

    public var defaultHeadgear: ProceduralHeadgearStyle {
        switch self {
        case .claudeCode: return .catEars
        case .codex: return .headphones
        case .deepseekHarness: return .beretCap
        case .antigravity: return .ahoge
        case .cursor: return .headphones
        case .geminiCLI: return .catEars
        case .openCode: return .beretCap
        case .orca: return .ahoge
        case .paseo: return .headphones
        case .external: return .beretCap
        }
    }

    public var requiresHookTrustStep: Bool {
        self == .codex
    }

    public var supportsPreToolHook: Bool {
        switch self {
        case .claudeCode, .codex, .deepseekHarness, .geminiCLI, .openCode:
            return true
        case .antigravity, .cursor, .orca, .paseo, .external:
            return false
        }
    }

    public var trustInstruction: String? {
        switch self {
        case .codex:
            return "Open Codex and run /hooks to trust the newly added hooks."
        default:
            return nil
        }
    }

    public var integrationNote: String? {
        switch self {
        case .codex:
            return "Requires /hooks trust confirmation inside Codex before the first event fires."
        case .antigravity:
            return "Emits PreInvocation, PostToolUse, and Stop hooks (no PreToolUse)."
        case .deepseekHarness:
            return "Requires a hook bridge plugin to load hooks.json."
        case .cursor:
            return "Registers beforeSubmitPrompt, postToolUse, postToolUseFailure, preCompact, and stop."
        default:
            return nil
        }
    }
}

// MARK: - Urgency, Watchdog TTL & Aggregation Policy

/// Five canonical urgency levels ordered strictly as `asking > failed > working > done > idle`.
public enum UrgencyLevel: Int, CaseIterable, Comparable, Equatable, Hashable, Sendable, Codable {
    case idle = 0
    case done = 1
    case working = 2
    case failed = 3
    case asking = 4

    public static func < (lhs: UrgencyLevel, rhs: UrgencyLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var wireName: String {
        switch self {
        case .idle: return "idle"
        case .done: return "done"
        case .working: return "working"
        case .failed: return "failed"
        case .asking: return "asking"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "idle": self = .idle
        case "done": self = .done
        case "working": self = .working
        case "failed": self = .failed
        case "asking": self = .asking
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown urgency level: \(raw)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireName)
    }

    public static func from(state: AgentEventState) -> UrgencyLevel {
        switch state {
        case .asking, .waiting, .blocked:
            return .asking
        case .failed:
            return .failed
        case .working:
            return .working
        case .done:
            return .done
        case .idle:
            return .idle
        }
    }

    public var ttlSeconds: TimeInterval {
        SessionAggregationPolicy.ttlSeconds(for: self)
    }

    public var ttlMs: Int64 {
        SessionAggregationPolicy.ttlMs(for: self)
    }

    /// Only `asking` and `working` count toward the concurrent session badge (`×N`).
    public var countsTowardBadge: Bool {
        self == .asking || self == .working
    }

    public var isActive: Bool {
        self != .idle
    }
}

public enum SessionAggregationPolicy {
    public static let askingTTLSec: TimeInterval = 600.0
    public static let failedTTLSec: TimeInterval = 12.0
    public static let workingTTLSec: TimeInterval = 180.0
    public static let doneTTLSec: TimeInterval = 6.0
    public static let idleTTLSec: TimeInterval = 0.0

    public static let eventDedupWindowSec: TimeInterval = 600.0
    public static let maxDedupEntriesPerHarness: Int = 1024
    public static let maxFutureSkewMs: Int64 = 30_000
    public static let maxEventAgeMs: Int64 = 600_000
    public static let hostStartTimeToleranceMs: Int64 = 1_000
    public static let menuBarMaxVisibleSessions: Int = 5
    public static let badgeMinimumActiveSessions: Int = 2

    public static func ttlSeconds(for urgency: UrgencyLevel) -> TimeInterval {
        switch urgency {
        case .asking: return askingTTLSec
        case .failed: return failedTTLSec
        case .working: return workingTTLSec
        case .done: return doneTTLSec
        case .idle: return idleTTLSec
        }
    }

    public static func ttlMs(for urgency: UrgencyLevel) -> Int64 {
        Int64((ttlSeconds(for: urgency) * 1000.0).rounded())
    }

    public static func expiresAtMs(urgency: UrgencyLevel, occurredAtMs: Int64) -> Int64? {
        guard urgency.isActive else { return nil }
        return occurredAtMs + ttlMs(for: urgency)
    }

    /// Counts sessions whose urgency is `asking` or `working` only.
    public static func badgeCount<S: Sequence>(urgencies: S) -> Int where S.Element == UrgencyLevel {
        var count = 0
        for urgency in urgencies where urgency.countsTowardBadge {
            count += 1
        }
        return count
    }

    public static func shouldShowBadge(count: Int) -> Bool {
        count >= badgeMinimumActiveSessions
    }

    public struct ArbitrationKey: Equatable, Sendable {
        public let urgency: UrgencyLevel
        public let occurredAtMs: Int64
        public let eventId: String
        public let sessionKey: SessionKey

        public init(urgency: UrgencyLevel, occurredAtMs: Int64, eventId: String, sessionKey: SessionKey) {
            self.urgency = urgency
            self.occurredAtMs = occurredAtMs
            self.eventId = eventId
            self.sessionKey = sessionKey
        }
    }

    /// Deterministic arbitration: highest urgency, then newest `occurredAtMs`, then lexicographically smallest `eventId`, then `sessionKey.canonicalKey`.
    public static func isHigherPriority(_ lhs: ArbitrationKey, than rhs: ArbitrationKey) -> Bool {
        if lhs.urgency != rhs.urgency {
            return lhs.urgency > rhs.urgency
        }
        if lhs.occurredAtMs != rhs.occurredAtMs {
            return lhs.occurredAtMs > rhs.occurredAtMs
        }
        if lhs.eventId != rhs.eventId {
            return lhs.eventId < rhs.eventId
        }
        return lhs.sessionKey.canonicalKey < rhs.sessionKey.canonicalKey
    }

    /// Checks whether an incoming event is strictly older than the current state of the same session.
    /// Uses `(turnId, seq)` when both events belong to the same turn and carry sequences; otherwise compares `occurredAtMs`.
    public static func isLateEvent(
        incomingTurnId: String?,
        incomingSeq: UInt64?,
        incomingOccurredAtMs: Int64,
        currentTurnId: String?,
        currentSeq: UInt64?,
        currentOccurredAtMs: Int64
    ) -> Bool {
        if let inTurn = incomingTurnId, !inTurn.isEmpty,
           let curTurn = currentTurnId, inTurn == curTurn,
           let inSeq = incomingSeq, let curSeq = currentSeq {
            return inSeq < curSeq
        }
        return incomingOccurredAtMs < currentOccurredAtMs
    }
}

// MARK: - Session Identity & Namespacing

/// Canonical aggregation key.
/// Non-Orca harnesses aggregate strictly by `(harness, sessionId)`.
/// Only Orca may carry a named `botNamespace`.
public struct SessionKey: Codable, Equatable, Hashable, Sendable {
    public static let anonymousPrefix: String = "anon:"
    public static let defaultAnonymousSessionId: String = "anon:default"

    public let harness: HarnessID
    public let sessionId: String
    public let botNamespace: String?

    enum CodingKeys: String, CodingKey {
        case harness
        case sessionId = "session_id"
        case botNamespace = "bot_namespace"
    }

    public init(harness: HarnessID, sessionId: String?, botNamespace: String? = nil) {
        self.harness = harness
        let normalizedInput = harness.isOrca ? Self.normalizeOrcaSessionHandle(sessionId) : sessionId
        if let sanitized = Self.sanitizeIdentifier(normalizedInput, maxLength: StageProtocol.maxIdentifierLength) {
            self.sessionId = sanitized
        } else {
            self.sessionId = Self.defaultAnonymousSessionId
        }
        if harness.isOrca {
            self.botNamespace = BotIdNormalizer.canonicalOrcaBotSlug(from: botNamespace)
        } else {
            self.botNamespace = nil
        }
    }

    /// Strips a single leading `orca_session_id:` prefix (case-insensitive) and lowercases UUIDs
    /// so Orca plugin events, `OrcaStructuredWorkerReader`, and nested `parent_session_id` hooks align.
    public static func normalizeOrcaSessionHandle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefix = "orca_session_id:"
        let stripped: String
        if trimmed.lowercased().hasPrefix(prefix) {
            let tail = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tail.isEmpty else { return nil }
            stripped = tail
        } else {
            stripped = trimmed
        }
        if UUID(uuidString: stripped) != nil {
            return stripped.lowercased()
        }
        return stripped
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let harness = try container.decode(HarnessID.self, forKey: .harness)
        let sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        let botNamespace = try container.decodeIfPresent(String.self, forKey: .botNamespace)
        self.init(harness: harness, sessionId: sessionId, botNamespace: botNamespace)
    }

    /// Deterministic fallback session ID when a hook event omits `session_id`.
    /// Priority: `connection_id` -> `(host_pid, host_started_at)` -> `anon:default`.
    public static func anonymous(
        harness: HarnessID,
        connectionId: String? = nil,
        hostPid: Int32? = nil,
        hostStartedAtMs: Int64? = nil,
        botNamespace: String? = nil
    ) -> SessionKey {
        let fallbackId: String
        if let conn = sanitizeIdentifier(connectionId, maxLength: 64) {
            fallbackId = "\(anonymousPrefix)conn:\(conn)"
        } else if let pid = hostPid, pid > 0, let started = hostStartedAtMs, started > 0 {
            fallbackId = "\(anonymousPrefix)host:\(pid):\(started)"
        } else {
            fallbackId = defaultAnonymousSessionId
        }
        return SessionKey(harness: harness, sessionId: fallbackId, botNamespace: botNamespace)
    }

    public var isAnonymous: Bool {
        sessionId.hasPrefix(Self.anonymousPrefix)
    }

    public var isIsolatedExternal: Bool {
        harness.isIsolatedExternal
    }

    /// Visual pet grouping identifier (`"orca:<bot>"` for split Orca bots, otherwise `harness.rawValue`).
    public var entityId: String {
        if harness.isOrca, let botNamespace {
            return "orca:\(botNamespace)"
        }
        return harness.rawValue
    }

    public var canonicalKey: String {
        if harness.isOrca, let botNamespace {
            return "\(harness.rawValue)/\(botNamespace)/\(sessionId)"
        }
        return "\(harness.rawValue)/\(sessionId)"
    }

    fileprivate static func sanitizeIdentifier(_ raw: String?, maxLength: Int) -> String? {
        guard let raw, maxLength > 0 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(min(trimmed.count, maxLength))
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || v == 0x2F || v == 0x5C {
                continue
            }
            if scalar.properties.isWhitespace {
                continue
            }
            out.unicodeScalars.append(scalar)
            if out.count >= maxLength {
                break
            }
        }
        return out.isEmpty ? nil : out
    }
}

// MARK: - Validation Errors

public enum ContractValidationError: Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidEventId
    case nonPositiveTimestamp(Int64)
    case timestampTooFarInFuture(Int64)
    case invalidBasename
    case invalidHostBundle
    case invalidHostPid(Int32)
    case invalidHostStartedAt(Int64)
    case sequenceOutOfSafeRange(UInt64)
    case negativeToolCount(Int)
    case invalidBotIdentifier
    case invalidDisplayName
}

// MARK: - v2 Wire Event

/// Optional origin tag for `Event.summary` bubble lines.
/// `agent_say` marks an agent-authored persona bubble produced by `stage.say` / the built-in MCP `stage_say` tool.
public enum BubbleSource: String, Codable, Equatable, Hashable, Sendable {
    case agentSay = "agent_say"
    case auto = "auto"
    case summary = "summary"
}

/// Typed v2 `POST /event` payload using strict snake_case JSON keys.
/// Excludes free-form prompts, messages, transcripts, tool arguments, full paths, and credentials by design.
public struct Event: Codable, Equatable, Sendable {
    public let v: Int
    public let type: StageEventType
    public let source: EventSource
    public let harness: HarnessID
    public let eventId: String
    public let occurredAtMs: Int64
    public let state: AgentEventState

    public let sessionId: String?
    public let turnId: String?
    public let seq: UInt64?
    public let activity: BotActivityKind?
    public let cwdBasename: String?
    public let hostBundle: String?
    public let hostPid: Int32?
    public let hostStartedAt: Int64?
    public let connectionId: String?
    public let callId: String?
    public let parentSessionId: String?
    public let bot: String?
    public let displayName: String?
    public let outcome: EventOutcome?
    public let toolCount: Int?
    public let bigTask: Bool?
    public let summary: String?
    public let bubbleSource: BubbleSource?
    public let providerSessionDigest: String?
    public let adapterProvider: String?

    enum CodingKeys: String, CodingKey {
        case v
        case type
        case source
        case harness
        case eventId = "event_id"
        case occurredAtMs = "occurred_at_ms"
        case state
        case sessionId = "session_id"
        case turnId = "turn_id"
        case seq
        case activity
        case cwdBasename = "cwd_basename"
        case hostBundle = "host_bundle"
        case hostPid = "host_pid"
        case hostStartedAt = "host_started_at"
        case connectionId = "connection_id"
        case callId = "call_id"
        case parentSessionId = "parent_session_id"
        case bot
        case displayName = "display_name"
        case outcome
        case toolCount = "tool_count"
        case bigTask = "big_task"
        case summary
        case bubbleSource = "bubble_source"
        case providerSessionDigest = "provider_session_digest"
        case adapterProvider = "adapter_provider"
    }

    public init(
        v: Int = StageProtocol.eventVersion,
        type: StageEventType = .agentStatus,
        source: EventSource,
        harness: HarnessID,
        eventId: String,
        occurredAtMs: Int64,
        state: AgentEventState,
        sessionId: String? = nil,
        turnId: String? = nil,
        seq: UInt64? = nil,
        activity: BotActivityKind? = nil,
        cwdBasename: String? = nil,
        hostBundle: String? = nil,
        hostPid: Int32? = nil,
        hostStartedAt: Int64? = nil,
        connectionId: String? = nil,
        callId: String? = nil,
        parentSessionId: String? = nil,
        bot: String? = nil,
        displayName: String? = nil,
        outcome: EventOutcome? = nil,
        toolCount: Int? = nil,
        bigTask: Bool? = nil,
        summary: String? = nil,
        bubbleSource: BubbleSource? = nil,
        providerSessionDigest: String? = nil,
        adapterProvider: String? = nil
    ) {
        self.v = v
        self.type = type
        self.source = source
        self.harness = harness
        self.eventId = eventId
        self.occurredAtMs = occurredAtMs
        self.state = state
        self.sessionId = sessionId
        self.turnId = turnId
        self.seq = seq
        self.activity = activity
        self.cwdBasename = cwdBasename
        self.hostBundle = hostBundle
        self.hostPid = hostPid
        self.hostStartedAt = hostStartedAt
        self.connectionId = connectionId
        self.callId = callId
        self.parentSessionId = parentSessionId
        self.bot = bot
        self.displayName = displayName
        self.outcome = outcome
        self.toolCount = toolCount
        self.bigTask = bigTask
        self.bubbleSource = bubbleSource
        self.providerSessionDigest = providerSessionDigest
        self.adapterProvider = adapterProvider
        let summaryLimit = bubbleSource == .agentSay
            ? BubbleLineSanitizer.agentSayMaxLength
            : BubbleLineSanitizer.defaultMaxLength
        self.summary = BubbleLineSanitizer.sanitize(summary, maxLength: summaryLimit)
    }

    public var urgency: UrgencyLevel {
        UrgencyLevel.from(state: state)
    }

    public var dedupKey: String {
        "\(harness.rawValue)|\(eventId)"
    }

    public var isNestedUnderParent: Bool {
        guard let parentSessionId else { return false }
        return !parentSessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var sessionKey: SessionKey {
        let trimmed = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return SessionKey.anonymous(
                harness: harness,
                connectionId: connectionId,
                hostPid: hostPid,
                hostStartedAtMs: hostStartedAt,
                botNamespace: bot
            )
        }
        return SessionKey(harness: harness, sessionId: trimmed, botNamespace: bot)
    }

    public var hostBinding: HostBinding {
        HostBinding.fromEvent(
            hostBundle: hostBundle,
            hostPid: hostPid,
            hostStartedAtMs: hostStartedAt
        )
    }

    /// Validates structural contract invariants without decoding legacy formats.
    public func validate(nowMs: Int64? = nil) -> [ContractValidationError] {
        var errors: [ContractValidationError] = []

        if v != StageProtocol.eventVersion {
            errors.append(.unsupportedVersion(v))
        }

        let trimmedEventId = eventId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEventId.isEmpty
            || trimmedEventId.count > StageProtocol.maxEventIdLength
            || Self.containsControlCharacter(trimmedEventId) {
            errors.append(.invalidEventId)
        }

        if occurredAtMs <= 0 {
            errors.append(.nonPositiveTimestamp(occurredAtMs))
        } else if let nowMs, occurredAtMs > nowMs + SessionAggregationPolicy.maxFutureSkewMs {
            errors.append(.timestampTooFarInFuture(occurredAtMs))
        }

        if let cwdBasename {
            if !Self.isSafeBasename(cwdBasename) {
                errors.append(.invalidBasename)
            }
        }

        if let hostBundle {
            if !Self.isSafeBundleId(hostBundle) {
                errors.append(.invalidHostBundle)
            }
        }

        if let hostPid, hostPid <= 0 {
            errors.append(.invalidHostPid(hostPid))
        }

        if let hostStartedAt, hostStartedAt <= 0 {
            errors.append(.invalidHostStartedAt(hostStartedAt))
        }

        if let seq, seq > StageProtocol.maxSafeJSONInteger {
            errors.append(.sequenceOutOfSafeRange(seq))
        }

        if let toolCount, toolCount < 0 {
            errors.append(.negativeToolCount(toolCount))
        }

        if let bot {
            if BotIdNormalizer.normalize(bot) == nil {
                errors.append(.invalidBotIdentifier)
            }
        }

        if let displayName {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty
                || trimmed.count > StageProtocol.maxDisplayNameLength
                || Self.containsControlCharacter(trimmed) {
                errors.append(.invalidDisplayName)
            }
        }

        return errors
    }

    public static func isSafeBasename(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= StageProtocol.maxBasenameLength,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !containsControlCharacter(trimmed) else {
            return false
        }
        return true
    }

    public static func isSafeBundleId(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= StageProtocol.maxBundleIdLength,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !containsControlCharacter(trimmed),
              !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
            return false
        }
        return true
    }

    private static func containsControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

// MARK: - Host Binding (No Mis-Jump to Orca)

public enum HostBindingConfidence: String, Codable, Equatable, Hashable, Sendable {
    case exactPID = "exact_pid"
    case bundleOnly = "bundle_only"
    case terminalHint = "terminal_hint"
    case unbound = "unbound"
}

public enum HostUnavailableReason: String, Codable, Equatable, Sendable {
    case unbound = "unbound"
    case hostNotRunning = "host_not_running"
    case pidMismatch = "pid_mismatch"
    case bundleMismatch = "bundle_mismatch"
}

public enum HostFocusResult: Equatable, Sendable {
    case focused(bundleId: String, pid: Int32)
    case unavailable(reason: HostUnavailableReason)
}

/// Captures the real owning host app/terminal for a session so double-click / "Jump to App"
/// validates identity and PID lifetime instead of falling back to Orca.
public struct HostBinding: Codable, Equatable, Hashable, Sendable {
    public let bundleId: String?
    public let pid: Int32?
    public let startedAtMs: Int64?
    public let displayName: String?
    public let confidence: HostBindingConfidence
    public let verified: Bool

    public static let unbound = HostBinding(
        bundleId: nil,
        pid: nil,
        startedAtMs: nil,
        displayName: nil,
        confidence: .unbound,
        verified: false
    )

    enum CodingKeys: String, CodingKey {
        case bundleId = "bundle_id"
        case pid
        case startedAtMs = "started_at_ms"
        case displayName = "display_name"
        case confidence
        case verified
    }

    public init(
        bundleId: String? = nil,
        pid: Int32? = nil,
        startedAtMs: Int64? = nil,
        displayName: String? = nil,
        confidence: HostBindingConfidence,
        verified: Bool
    ) {
        // Preserve raw invalid bundle strings and non-positive PID/start timestamps instead of silently scrubbing them to nil.
        let trimmedBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bundleId = (trimmedBundle?.isEmpty == false) ? trimmedBundle : nil
        self.pid = pid
        self.startedAtMs = startedAtMs
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        self.confidence = confidence
        self.verified = verified
    }

    /// Strict reverse-DNS macOS bundle ID validator aligned with `WindowTrackerCore.validateReverseDNSBundleId`.
    /// Requires at least two dot-separated `[A-Za-z0-9_-]+` segments and rejects bare harness slugs, paths, spaces, and control chars.
    public static func isReverseDNSBundleId(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Event.isSafeBundleId(trimmed), trimmed.contains(".") else { return false }
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        for seg in segments {
            guard !seg.isEmpty else { return false }
            let valid = seg.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D
                    || v == 0x5F
            }
            if !valid { return false }
        }
        return true
    }

    public static func fromEvent(
        hostBundle: String?,
        hostPid: Int32?,
        hostStartedAtMs: Int64?,
        displayName: String? = nil
    ) -> HostBinding {
        let trimmedBundle = hostBundle?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bundle = trimmedBundle, !bundle.isEmpty, isReverseDNSBundleId(bundle) else {
            return .unbound
        }

        if hostPid == nil && hostStartedAtMs == nil {
            return HostBinding(
                bundleId: bundle,
                pid: nil,
                startedAtMs: nil,
                displayName: displayName,
                confidence: .bundleOnly,
                verified: true
            )
        }

        if let pid = hostPid, pid > 0,
           let started = hostStartedAtMs, started > 0 {
            return HostBinding(
                bundleId: bundle,
                pid: pid,
                startedAtMs: started,
                displayName: displayName,
                confidence: .exactPID,
                verified: true
            )
        }

        // Preserve half-missing or non-positive PID/start metadata with verified=false and non-focusable confidence
        // so callers and `WindowTrackerCore.validateBindingStructure` reject it as `.partialPidPairing` rather than degrading to bundle-only.
        return HostBinding(
            bundleId: bundle,
            pid: hostPid,
            startedAtMs: hostStartedAtMs,
            displayName: displayName,
            confidence: .terminalHint,
            verified: false
        )
    }

    /// True when either `pid` or `startedAtMs` is present without forming a valid positive pair,
    /// or when PID/start metadata is attached to `.bundleOnly` / `.terminalHint`.
    public var hasPartialOrInvalidPIDMetadata: Bool {
        guard pid != nil || startedAtMs != nil else {
            return false
        }
        guard confidence == .exactPID,
              let pid, pid > 0,
              let startedAtMs, startedAtMs > 0 else {
            return true
        }
        return false
    }

    /// Structurally valid exact PID + start timestamp candidate (still requires live-process re-check before activation).
    public var isExactPIDCandidate: Bool {
        guard confidence == .exactPID,
              verified,
              Self.isReverseDNSBundleId(bundleId),
              let pid, pid > 0,
              let startedAtMs, startedAtMs > 0 else {
            return false
        }
        return true
    }

    /// Structurally valid pure reverse-DNS bundle candidate with no PID or start timestamp.
    /// Does NOT guarantee allowlist trust or uniqueness; live-process re-check via `WindowTrackerCore.focusHost` is still mandatory.
    public var isPureBundleCandidate: Bool {
        guard Self.isReverseDNSBundleId(bundleId),
              pid == nil,
              startedAtMs == nil else {
            return false
        }
        switch confidence {
        case .bundleOnly:
            return verified
        case .terminalHint:
            return true
        case .exactPID, .unbound:
            return false
        }
    }

    /// Structural pre-check aligned with `WindowTrackerCore.validateBindingStructure`.
    /// This only distinguishes valid candidates (`isExactPIDCandidate || isPureBundleCandidate`) from invalid/partial bindings;
    /// final allowlist, UID, top-level `.app`, `Info.plist`, PID lifetime, and instance-uniqueness checks must run on live processes.
    public var canSafelyFocus: Bool {
        isExactPIDCandidate || isPureBundleCandidate
    }

    private static func startTimesMatch(_ lhs: Int64, _ rhs: Int64, toleranceMs: Int64) -> Bool {
        let diff: UInt64 = lhs >= rhs
            ? UInt64(bitPattern: lhs) &- UInt64(bitPattern: rhs)
            : UInt64(bitPattern: rhs) &- UInt64(bitPattern: lhs)
        return diff <= UInt64(max(0, toleranceMs))
    }

    /// Rejects stale PID matches when process start timestamps diverge beyond tolerance (PID reuse guard).
    public func matchesRunningProcess(
        bundleId candidateBundle: String?,
        pid candidatePid: Int32?,
        startedAtMs candidateStartMs: Int64?,
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostUnavailableReason? {
        guard canSafelyFocus, let expectedBundle = self.bundleId?.lowercased() else {
            return .unbound
        }
        guard Self.isReverseDNSBundleId(candidateBundle),
              let actual = candidateBundle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              actual == expectedBundle else {
            return .bundleMismatch
        }
        guard let candidatePid, candidatePid > 0 else {
            return self.pid != nil ? .pidMismatch : .hostNotRunning
        }
        if let expectedPid = self.pid {
            guard candidatePid == expectedPid else {
                return .pidMismatch
            }
        }
        if let expectedStart = self.startedAtMs {
            guard let candidateStartMs, candidateStartMs > 0,
                  Self.startTimesMatch(candidateStartMs, expectedStart, toleranceMs: toleranceMs) else {
                return .pidMismatch
            }
        }
        return nil
    }
}

// MARK: - Handshake & Read-Only Snapshot Models

public enum ConnectionState: String, Codable, Equatable, Hashable, Sendable {
    case notConnected = "not_connected"
    case pendingHandshake = "pending_handshake"
    case connected = "connected"
    case error = "error"
}

public struct HarnessConnectionSnapshot: Codable, Equatable, Sendable {
    public let state: ConnectionState
    public let connectionId: String?
    public let hookWrittenAtMs: Int64?
    public let lastHandshakeAtMs: Int64?
    public let lastEventAtMs: Int64?
    public let note: String?
    public let errorCode: String?

    enum CodingKeys: String, CodingKey {
        case state
        case connectionId = "connection_id"
        case hookWrittenAtMs = "hook_written_at_ms"
        case lastHandshakeAtMs = "last_handshake_at_ms"
        case lastEventAtMs = "last_event_at_ms"
        case note
        case errorCode = "error_code"
    }

    public init(
        state: ConnectionState,
        connectionId: String? = nil,
        hookWrittenAtMs: Int64? = nil,
        lastHandshakeAtMs: Int64? = nil,
        lastEventAtMs: Int64? = nil,
        note: String? = nil,
        errorCode: String? = nil
    ) {
        self.state = state
        self.connectionId = connectionId
        self.hookWrittenAtMs = hookWrittenAtMs
        self.lastHandshakeAtMs = lastHandshakeAtMs
        self.lastEventAtMs = lastEventAtMs
        self.note = note
        self.errorCode = errorCode
    }

    /// True only after a real event arrives at or after the latest hook installation timestamp.
    public var isHandshakeVerified: Bool {
        guard state == .connected, let lastHandshakeAtMs else {
            return false
        }
        if let hookWrittenAtMs {
            return lastHandshakeAtMs >= hookWrittenAtMs
        }
        return true
    }
}

public enum TokenHealth: String, Codable, Equatable, Sendable {
    case ok = "ok"
    case missing = "missing"
    case unreadable = "unreadable"
    case invalidFormat = "invalid_format"
}

public enum StageRuntimeState: String, Codable, Equatable, Sendable {
    case running = "running"
    case paused = "paused"
    case disabled = "disabled"
}

public struct SessionSnapshot: Codable, Equatable, Sendable {
    public let key: SessionKey
    public let state: AgentEventState
    public let urgency: UrgencyLevel
    public let activity: BotActivityKind?
    public let cwdBasename: String?
    public let turnId: String?
    public let seq: UInt64?
    public let lastEventId: String
    public let occurredAtMs: Int64
    public let expiresAtMs: Int64?
    public let parentSessionId: String?
    public let hostBinding: HostBinding?
    public let summary: String?
    /// Optional origin tag for `summary` (e.g. `agent_say` persona bubble latched across the working turn).
    public let bubbleSource: BubbleSource?
    /// Event id that produced the current `summary` (change detection for `agent_say` bubbles).
    public let summaryEventId: String?
    /// `true` when an `agent_say` summary must stay pinned until the turn reaches `done`/`failed`.
    public let agentSayHoldUntilDone: Bool?

    enum CodingKeys: String, CodingKey {
        case key
        case state
        case urgency
        case activity
        case cwdBasename = "cwd_basename"
        case turnId = "turn_id"
        case seq
        case lastEventId = "last_event_id"
        case occurredAtMs = "occurred_at_ms"
        case expiresAtMs = "expires_at_ms"
        case parentSessionId = "parent_session_id"
        case hostBinding = "host_binding"
        case summary
        case bubbleSource = "bubble_source"
        case summaryEventId = "summary_event_id"
        case agentSayHoldUntilDone = "agent_say_hold_until_done"
    }

    public init(
        key: SessionKey,
        state: AgentEventState,
        urgency: UrgencyLevel? = nil,
        activity: BotActivityKind? = nil,
        cwdBasename: String? = nil,
        turnId: String? = nil,
        seq: UInt64? = nil,
        lastEventId: String,
        occurredAtMs: Int64,
        expiresAtMs: Int64? = nil,
        parentSessionId: String? = nil,
        hostBinding: HostBinding? = nil,
        summary: String? = nil,
        bubbleSource: BubbleSource? = nil,
        summaryEventId: String? = nil,
        agentSayHoldUntilDone: Bool? = nil
    ) {
        let resolvedUrgency = urgency ?? UrgencyLevel.from(state: state)
        self.key = key
        self.state = state
        self.urgency = resolvedUrgency
        self.activity = activity
        self.cwdBasename = cwdBasename
        self.turnId = turnId
        self.seq = seq
        self.lastEventId = lastEventId
        self.occurredAtMs = occurredAtMs
        self.expiresAtMs = expiresAtMs ?? SessionAggregationPolicy.expiresAtMs(
            urgency: resolvedUrgency,
            occurredAtMs: occurredAtMs
        )
        self.parentSessionId = parentSessionId
        self.hostBinding = hostBinding
        self.bubbleSource = bubbleSource
        self.summaryEventId = summaryEventId
        self.agentSayHoldUntilDone = agentSayHoldUntilDone
        let summaryLimit = bubbleSource == .agentSay
            ? BubbleLineSanitizer.agentSayMaxLength
            : BubbleLineSanitizer.defaultMaxLength
        self.summary = BubbleLineSanitizer.sanitize(summary, maxLength: summaryLimit)
    }

    public var isAnonymous: Bool { key.isAnonymous }
}

public struct NamedBotSnapshot: Codable, Equatable, Sendable {
    public let botId: String
    public let displayName: String
    public let accentColorHex: String
    public let urgency: UrgencyLevel
    public let activity: BotActivityKind?
    public let badgeCount: Int
    public let sessions: [SessionSnapshot]
    public let assignedPetPackId: String
    public let assignedPetName: String
    public let isProcedural: Bool
    public let hidden: Bool
    public let anchored: Bool
    public let peekEdge: PeekEdge

    enum CodingKeys: String, CodingKey {
        case botId = "bot_id"
        case displayName = "display_name"
        case accentColorHex = "accent_color"
        case urgency
        case activity
        case badgeCount = "badge_count"
        case sessions
        case assignedPetPackId = "assigned_pet_pack_id"
        case assignedPetName = "assigned_pet_name"
        case isProcedural = "is_procedural"
        case hidden
        case anchored
        case peekEdge = "peek_edge"
    }

    public init(
        botId: String,
        displayName: String,
        accentColorHex: String,
        urgency: UrgencyLevel,
        activity: BotActivityKind? = nil,
        badgeCount: Int,
        sessions: [SessionSnapshot] = [],
        assignedPetPackId: String,
        assignedPetName: String,
        isProcedural: Bool,
        hidden: Bool = false,
        anchored: Bool = false,
        peekEdge: PeekEdge = .none
    ) {
        self.botId = BotIdNormalizer.canonicalOrcaBotSlug(from: botId) ?? BotIdNormalizer.normalize(botId) ?? botId.lowercased()
        self.displayName = displayName
        self.accentColorHex = accentColorHex
        self.urgency = urgency
        self.activity = activity
        self.badgeCount = max(0, badgeCount)
        self.sessions = sessions
        self.assignedPetPackId = assignedPetPackId
        self.assignedPetName = assignedPetName
        self.isProcedural = isProcedural
        self.hidden = hidden
        self.anchored = anchored
        self.peekEdge = peekEdge
    }
}

public struct HarnessSnapshot: Codable, Equatable, Sendable {
    public let harness: HarnessID
    public let displayName: String
    public let detected: Bool
    public let connection: HarnessConnectionSnapshot
    public let urgency: UrgencyLevel
    public let activity: BotActivityKind?
    public let activeSessionCount: Int
    public let badgeCount: Int
    public let sessions: [SessionSnapshot]
    public let namedBots: [NamedBotSnapshot]
    public let selectedPetPackId: String?
    public let assignedPetPackId: String
    public let assignedPetName: String
    public let isProcedural: Bool
    public let proxyBotId: String?
    public let pinnedAlwaysVisible: Bool
    public let hidden: Bool
    public let anchored: Bool
    public let peekEdge: PeekEdge
    public let hostBinding: HostBinding?

    enum CodingKeys: String, CodingKey {
        case harness
        case displayName = "display_name"
        case detected
        case connection
        case urgency
        case activity
        case activeSessionCount = "active_session_count"
        case badgeCount = "badge_count"
        case sessions
        case namedBots = "named_bots"
        case selectedPetPackId = "selected_pet_pack_id"
        case assignedPetPackId = "assigned_pet_pack_id"
        case assignedPetName = "assigned_pet_name"
        case isProcedural = "is_procedural"
        case proxyBotId = "proxy_bot_id"
        case pinnedAlwaysVisible = "pinned_always_visible"
        case hidden
        case anchored
        case peekEdge = "peek_edge"
        case hostBinding = "host_binding"
    }

    public init(
        harness: HarnessID,
        displayName: String? = nil,
        detected: Bool = false,
        connection: HarnessConnectionSnapshot,
        urgency: UrgencyLevel = .idle,
        activity: BotActivityKind? = nil,
        activeSessionCount: Int = 0,
        badgeCount: Int = 0,
        sessions: [SessionSnapshot] = [],
        namedBots: [NamedBotSnapshot] = [],
        selectedPetPackId: String? = nil,
        assignedPetPackId: String,
        assignedPetName: String,
        isProcedural: Bool,
        proxyBotId: String? = nil,
        pinnedAlwaysVisible: Bool = false,
        hidden: Bool = false,
        anchored: Bool = false,
        peekEdge: PeekEdge = .none,
        hostBinding: HostBinding? = nil
    ) {
        self.harness = harness
        self.displayName = displayName ?? harness.displayName
        self.detected = detected
        self.connection = connection
        self.urgency = urgency
        self.activity = activity
        self.activeSessionCount = max(0, activeSessionCount)
        self.badgeCount = max(0, badgeCount)
        self.sessions = sessions
        self.namedBots = harness.isOrca ? namedBots : []
        self.selectedPetPackId = selectedPetPackId
        self.assignedPetPackId = assignedPetPackId
        self.assignedPetName = assignedPetName
        self.isProcedural = isProcedural
        self.proxyBotId = BotIdNormalizer.normalize(proxyBotId)
        self.pinnedAlwaysVisible = pinnedAlwaysVisible
        self.hidden = hidden
        self.anchored = anchored
        self.peekEdge = peekEdge
        self.hostBinding = hostBinding
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            harness: try container.decode(HarnessID.self, forKey: .harness),
            displayName: try container.decodeIfPresent(String.self, forKey: .displayName),
            detected: try container.decodeIfPresent(Bool.self, forKey: .detected) ?? false,
            connection: try container.decode(HarnessConnectionSnapshot.self, forKey: .connection),
            urgency: try container.decodeIfPresent(UrgencyLevel.self, forKey: .urgency) ?? .idle,
            activity: try container.decodeIfPresent(BotActivityKind.self, forKey: .activity),
            activeSessionCount: try container.decodeIfPresent(Int.self, forKey: .activeSessionCount) ?? 0,
            badgeCount: try container.decodeIfPresent(Int.self, forKey: .badgeCount) ?? 0,
            sessions: try container.decodeIfPresent([SessionSnapshot].self, forKey: .sessions) ?? [],
            namedBots: try container.decodeIfPresent([NamedBotSnapshot].self, forKey: .namedBots) ?? [],
            selectedPetPackId: try container.decodeIfPresent(String.self, forKey: .selectedPetPackId),
            assignedPetPackId: try container.decode(String.self, forKey: .assignedPetPackId),
            assignedPetName: try container.decode(String.self, forKey: .assignedPetName),
            isProcedural: try container.decode(Bool.self, forKey: .isProcedural),
            proxyBotId: try container.decodeIfPresent(String.self, forKey: .proxyBotId),
            pinnedAlwaysVisible: try container.decodeIfPresent(Bool.self, forKey: .pinnedAlwaysVisible) ?? false,
            hidden: try container.decodeIfPresent(Bool.self, forKey: .hidden) ?? false,
            anchored: try container.decodeIfPresent(Bool.self, forKey: .anchored) ?? false,
            peekEdge: try container.decodeIfPresent(PeekEdge.self, forKey: .peekEdge) ?? .none,
            hostBinding: try container.decodeIfPresent(HostBinding.self, forKey: .hostBinding)
        )
    }

    public var shouldShowBadge: Bool {
        SessionAggregationPolicy.shouldShowBadge(count: badgeCount)
    }
}

public struct InteractionSummary: Codable, Equatable, Sendable {
    public let id: String
    public let fromBot: String
    public let toBot: String
    public let kind: BotInteractionKind
    public let summary: String
    public let replySummary: String
    public let source: String
    public let startedAtMs: Int64
    public let expiresAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case fromBot = "from_bot"
        case toBot = "to_bot"
        case kind
        case summary
        case replySummary = "reply_summary"
        case source
        case startedAtMs = "started_at_ms"
        case expiresAtMs = "expires_at_ms"
    }

    public init(
        id: String,
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind,
        summary: String = "",
        replySummary: String = "",
        source: String = "snapshot",
        startedAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.id = id
        self.fromBot = fromBot
        self.toBot = toBot
        self.kind = kind
        self.summary = StageInteraction.sanitizeSummary(summary)
        self.replySummary = BubbleLineSanitizer.sanitize(replySummary, maxLength: StageInteraction.maxReplySummaryLength) ?? ""
        self.source = PetEventOrigin.sanitizeSourceLabel(source, fallback: "snapshot")
        self.startedAtMs = startedAtMs
        self.expiresAtMs = expiresAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let fromBot = try c.decode(String.self, forKey: .fromBot)
        let toBot = try c.decode(String.self, forKey: .toBot)
        let kind = try c.decode(BotInteractionKind.self, forKey: .kind)
        let summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        var replySummary = try c.decodeIfPresent(String.self, forKey: .replySummary) ?? ""
        if replySummary.isEmpty {
            let dyn = try decoder.container(keyedBy: DynamicCodingKey.self)
            if let key = DynamicCodingKey(stringValue: "replySummary"),
               let camel = try dyn.decodeIfPresent(String.self, forKey: key) {
                replySummary = camel
            }
        }
        let startedAtMs = try c.decode(Int64.self, forKey: .startedAtMs)
        let expiresAtMs = try c.decode(Int64.self, forKey: .expiresAtMs)
        self.init(
            id: id,
            fromBot: fromBot,
            toBot: toBot,
            kind: kind,
            summary: summary,
            replySummary: replySummary,
            source: try c.decodeIfPresent(String.self, forKey: .source) ?? "snapshot",
            startedAtMs: startedAtMs,
            expiresAtMs: expiresAtMs
        )
    }

    public init(from interaction: StageInteraction) {
        self.init(
            id: interaction.id,
            fromBot: interaction.fromBot,
            toBot: interaction.toBot,
            kind: interaction.kind,
            summary: interaction.summary,
            replySummary: interaction.replySummary,
            source: interaction.source,
            startedAtMs: Int64((interaction.startedAt * 1000.0).rounded()),
            expiresAtMs: Int64((interaction.expiresAt * 1000.0).rounded())
        )
    }
}

/// Non-sensitive diagnostics summary safe for display or copy-to-clipboard.
public struct DiagnosticsSummary: Codable, Equatable, Sendable {
    public let port: UInt16
    public let tokenHealth: TokenHealth
    public let uptimeSec: Double
    public let configPathDisplay: String
    public let petAssetsCount: Int
    public let usingProceduralFallback: Bool
    public let lastConfigError: String?

    enum CodingKeys: String, CodingKey {
        case port
        case tokenHealth = "token_health"
        case uptimeSec = "uptime_sec"
        case configPathDisplay = "config_path_display"
        case petAssetsCount = "pet_assets_count"
        case usingProceduralFallback = "using_procedural_fallback"
        case lastConfigError = "last_config_error"
    }

    public init(
        port: UInt16 = StageProtocol.defaultPort,
        tokenHealth: TokenHealth,
        uptimeSec: Double,
        configPathDisplay: String,
        petAssetsCount: Int,
        usingProceduralFallback: Bool,
        lastConfigError: String? = nil
    ) {
        self.port = port
        self.tokenHealth = tokenHealth
        self.uptimeSec = max(0.0, uptimeSec)
        self.configPathDisplay = PathRedactor.redact(configPathDisplay)
        self.petAssetsCount = max(0, petAssetsCount)
        self.usingProceduralFallback = usingProceduralFallback
        self.lastConfigError = lastConfigError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            port: try container.decodeIfPresent(UInt16.self, forKey: .port) ?? StageProtocol.defaultPort,
            tokenHealth: try container.decode(TokenHealth.self, forKey: .tokenHealth),
            uptimeSec: try container.decodeIfPresent(Double.self, forKey: .uptimeSec) ?? 0.0,
            configPathDisplay: try container.decode(String.self, forKey: .configPathDisplay),
            petAssetsCount: try container.decodeIfPresent(Int.self, forKey: .petAssetsCount) ?? 0,
            usingProceduralFallback: try container.decodeIfPresent(Bool.self, forKey: .usingProceduralFallback) ?? false,
            lastConfigError: try container.decodeIfPresent(String.self, forKey: .lastConfigError)
        )
    }
}

/// Read-only view snapshot shared by the menu bar, settings window, CLI status, and slim Orca status card.
public struct Snapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAtMs: Int64
    public let runtimeState: StageRuntimeState
    public let pausedUntilMs: Int64?
    public let visible: Bool
    public let visibilityReason: String
    public let language: StageLanguage
    public let hasAnyAsking: Bool
    public let totalActiveSessions: Int
    public let totalBadgeCount: Int
    public let connectedHarnessCount: Int
    public let harnesses: [HarnessSnapshot]
    public let activeInteractions: [InteractionSummary]
    public let orcaSplitNamedBots: Bool
    public let firstRunOnboardingNeeded: Bool
    public let diagnostics: DiagnosticsSummary

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAtMs = "generated_at_ms"
        case runtimeState = "runtime_state"
        case pausedUntilMs = "paused_until_ms"
        case visible
        case visibilityReason = "visibility_reason"
        case language
        case hasAnyAsking = "has_any_asking"
        case totalActiveSessions = "total_active_sessions"
        case totalBadgeCount = "total_badge_count"
        case connectedHarnessCount = "connected_harness_count"
        case harnesses
        case activeInteractions = "active_interactions"
        case orcaSplitNamedBots = "orca_split_named_bots"
        case firstRunOnboardingNeeded = "first_run_onboarding_needed"
        case diagnostics
    }

    public init(
        schemaVersion: Int = StageProtocol.snapshotSchemaVersion,
        generatedAtMs: Int64,
        runtimeState: StageRuntimeState,
        pausedUntilMs: Int64? = nil,
        visible: Bool,
        visibilityReason: String,
        language: StageLanguage,
        harnesses: [HarnessSnapshot],
        activeInteractions: [InteractionSummary] = [],
        orcaSplitNamedBots: Bool = true,
        diagnostics: DiagnosticsSummary
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAtMs = generatedAtMs
        self.runtimeState = runtimeState
        self.pausedUntilMs = pausedUntilMs
        self.visible = visible
        self.visibilityReason = visibilityReason
        self.language = language
        self.harnesses = harnesses
        self.hasAnyAsking = harnesses.contains { $0.urgency == .asking }
        self.totalActiveSessions = harnesses.reduce(0) { $0 + $1.activeSessionCount }
        self.totalBadgeCount = harnesses.reduce(0) { $0 + $1.badgeCount }
        let verifiedCount = harnesses.filter { $0.connection.isHandshakeVerified }.count
        self.connectedHarnessCount = verifiedCount
        self.activeInteractions = activeInteractions
        self.orcaSplitNamedBots = orcaSplitNamedBots
        self.firstRunOnboardingNeeded = (verifiedCount == 0)
        self.diagnostics = diagnostics
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            schemaVersion: try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? StageProtocol.snapshotSchemaVersion,
            generatedAtMs: try container.decode(Int64.self, forKey: .generatedAtMs),
            runtimeState: try container.decode(StageRuntimeState.self, forKey: .runtimeState),
            pausedUntilMs: try container.decodeIfPresent(Int64.self, forKey: .pausedUntilMs),
            visible: try container.decode(Bool.self, forKey: .visible),
            visibilityReason: try container.decode(String.self, forKey: .visibilityReason),
            language: try container.decode(StageLanguage.self, forKey: .language),
            harnesses: try container.decode([HarnessSnapshot].self, forKey: .harnesses),
            activeInteractions: try container.decodeIfPresent([InteractionSummary].self, forKey: .activeInteractions) ?? [],
            orcaSplitNamedBots: try container.decodeIfPresent(Bool.self, forKey: .orcaSplitNamedBots) ?? true,
            diagnostics: try container.decode(DiagnosticsSummary.self, forKey: .diagnostics)
        )
    }
}

// MARK: - Unified Menu & Stage Actions

public enum SettingsTab: String, Codable, CaseIterable, Equatable, Sendable {
    case pets = "pets"
    case behavior = "behavior"
    case advanced = "advanced"
}

public enum PetTarget: Equatable, Hashable, Sendable {
    case harness(HarnessID)
    case orcaBot(botId: String)

    public var identifier: String {
        switch self {
        case .harness(let id):
            return id.rawValue
        case .orcaBot(let botId):
            return "orca:\(botId)"
        }
    }

    /// Adapts legacy flat bot identifiers without silently treating Orca bots as first-class harnesses.
    public static func fromLegacyBotId(_ raw: String) -> PetTarget {
        let normalized = BotIdNormalizer.normalize(raw) ?? raw.lowercased()
        if let harness = HarnessID(rawValue: normalized) {
            return .harness(harness)
        }
        return .orcaBot(botId: normalized)
    }
}

/// Shared action model for the menu bar icon, pet context menu, slim Orca panel, and CLI helper.
/// Every hide/pause operation has a direct reversible counterpart in the menu bar.
public enum StageAction: Equatable, Sendable {
    case focusHost(target: PetTarget, binding: HostBinding?)
    case focusSession(key: SessionKey)
    case openSettings(tab: SettingsTab = .pets, focusHarness: HarnessID? = nil)
    case selectSkin(target: PetTarget, packId: String?)
    case setProxyBot(harness: HarnessID, botId: String?)
    case setPinnedAlwaysVisible(target: PetTarget, pinned: Bool)
    case setHidden(target: PetTarget, hidden: Bool)
    case unpeek(target: PetTarget)
    case freeRoam(target: PetTarget)
    /// Unhides all hidden pets and resets positions in a single reversible action.
    case recallAllPets
    case pause(durationSec: Double?)
    case resume
    case connectHarness(harness: HarnessID)
    case disconnectHarness(harness: HarnessID)
    case setOrcaSplitNamedBots(split: Bool)
    case quit

    /// Bridges legacy `PetContextMenuAction` values while replacing the old one-way close with reversible pause.
    public static func fromLegacy(_ legacy: PetContextMenuAction) -> StageAction {
        switch legacy {
        case .freeRoam(let botId):
            return .freeRoam(target: .fromLegacyBotId(botId))
        case .unpeek(let botId):
            return .unpeek(target: .fromLegacyBotId(botId))
        case .hideBot(let botId):
            return .setHidden(target: .fromLegacyBotId(botId), hidden: true)
        case .resetPositions:
            return .recallAllPets
        case .closeStage:
            return .pause(durationSec: nil)
        }
    }
}

// MARK: - In-Process Settings Intents (No Duplicate Config Model / Not HTTP-Exposed)

/// User intents emitted by the native Settings window to the App controller (the sole writer of config.json).
/// Intentionally NOT `Codable` so privileged intents cannot be serialized over HTTP.
public enum SettingsIntent: Equatable, Sendable {
    public enum VoiceSelection: Equatable, Sendable {
        case off
        case system
        case custom(endpointOrCommand: String)

        public var redactedDescription: String {
            switch self {
            case .off: return "off"
            case .system: return "system"
            case .custom: return "custom:[redacted]"
            }
        }
    }

    // Pets tab
    case selectSkin(harness: HarnessID, packId: String?)
    case setProxyBot(harness: HarnessID, botId: String?)
    case setPinnedAlwaysVisible(harness: HarnessID, pinned: Bool)
    case previewIntegration(harness: HarnessID)
    case applyIntegration(planId: String)
    case uninstallIntegration(harness: HarnessID)
    case setOrcaSplitNamedBots(split: Bool)

    // Behavior tab (<= 4 main controls)
    case setFollowHostApps(follow: Bool)
    case setAlerts(askingSound: Bool, doneSound: Bool)
    case setVoice(VoiceSelection)
    case setLaunchAtLogin(enabled: Bool)

    // Advanced tab
    case openConfigFile
    case openPetsDirectory
    case copyDiagnostics
    case uninstallAllIntegrations
    case resetAllState

    public var tab: SettingsTab {
        switch self {
        case .selectSkin, .setProxyBot, .setPinnedAlwaysVisible,
             .previewIntegration, .applyIntegration, .uninstallIntegration,
             .setOrcaSplitNamedBots:
            return .pets
        case .setFollowHostApps, .setAlerts, .setVoice, .setLaunchAtLogin:
            return .behavior
        case .openConfigFile, .openPetsDirectory, .copyDiagnostics,
             .uninstallAllIntegrations, .resetAllState:
            return .advanced
        }
    }

    /// True for operations strictly restricted to the local App process (never reachable over HTTP).
    public var requiresLocalPrivilege: Bool {
        switch self {
        case .setVoice(.custom),
             .applyIntegration,
             .uninstallIntegration,
             .uninstallAllIntegrations,
             .openConfigFile,
             .openPetsDirectory:
            return true
        default:
            return false
        }
    }

    public var redactedDescription: String {
        switch self {
        case .setVoice(let selection):
            return "setVoice(\(selection.redactedDescription))"
        case .selectSkin(let harness, let packId):
            return "selectSkin(\(harness.rawValue), \(packId ?? "auto"))"
        case .setProxyBot(let harness, let botId):
            return "setProxyBot(\(harness.rawValue), \(botId ?? "none"))"
        case .setPinnedAlwaysVisible(let harness, let pinned):
            return "setPinnedAlwaysVisible(\(harness.rawValue), \(pinned))"
        case .previewIntegration(let harness):
            return "previewIntegration(\(harness.rawValue))"
        case .applyIntegration(let planId):
            return "applyIntegration(\(planId))"
        case .uninstallIntegration(let harness):
            return "uninstallIntegration(\(harness.rawValue))"
        case .setOrcaSplitNamedBots(let split):
            return "setOrcaSplitNamedBots(\(split))"
        case .setFollowHostApps(let follow):
            return "setFollowHostApps(\(follow))"
        case .setAlerts(let asking, let done):
            return "setAlerts(asking:\(asking), done:\(done))"
        case .setLaunchAtLogin(let enabled):
            return "setLaunchAtLogin(\(enabled))"
        case .openConfigFile:
            return "openConfigFile"
        case .openPetsDirectory:
            return "openPetsDirectory"
        case .copyDiagnostics:
            return "copyDiagnostics"
        case .uninstallAllIntegrations:
            return "uninstallAllIntegrations"
        case .resetAllState:
            return "resetAllState"
        }
    }
}

// MARK: - Hook Integration Plan (Diff Preview, Backup & Real Handshake)

public enum IntegrationOperation: String, Codable, Equatable, Sendable {
    case install = "install"
    case uninstall = "uninstall"
}

public struct IntegrationFileChange: Codable, Equatable, Sendable {
    public enum ChangeKind: String, Codable, Equatable, Sendable {
        case create = "create"
        case modify = "modify"
        case delete = "delete"
        case unchanged = "unchanged"
    }

    public let targetPath: String
    public let changeKind: ChangeKind
    public let backupPath: String?
    public let unifiedDiff: String
    public let preservesExistingEntries: Bool

    enum CodingKeys: String, CodingKey {
        case targetPath = "target_path"
        case changeKind = "change_kind"
        case backupPath = "backup_path"
        case unifiedDiff = "unified_diff"
        case preservesExistingEntries = "preserves_existing_entries"
    }

    public init(
        targetPath: String,
        changeKind: ChangeKind,
        backupPath: String? = nil,
        unifiedDiff: String,
        preservesExistingEntries: Bool = true
    ) {
        self.targetPath = targetPath
        self.changeKind = changeKind
        self.backupPath = backupPath
        self.unifiedDiff = unifiedDiff
        self.preservesExistingEntries = preservesExistingEntries
    }
}

public struct IntegrationPlan: Codable, Equatable, Sendable {
    public let planId: String
    public let harness: HarnessID
    public let operation: IntegrationOperation
    public let createdAtMs: Int64
    public let stableHelperPath: String
    public let files: [IntegrationFileChange]
    public let requiresUserTrustStep: Bool
    public let trustInstruction: String?
    public let bridgeNote: String?
    public let expectedConnectionId: String
    public let handshakeRequired: Bool
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case harness
        case operation
        case createdAtMs = "created_at_ms"
        case stableHelperPath = "stable_helper_path"
        case files
        case requiresUserTrustStep = "requires_user_trust_step"
        case trustInstruction = "trust_instruction"
        case bridgeNote = "bridge_note"
        case expectedConnectionId = "expected_connection_id"
        case handshakeRequired = "handshake_required"
        case warnings
    }

    public init(
        planId: String,
        harness: HarnessID,
        operation: IntegrationOperation,
        createdAtMs: Int64,
        stableHelperPath: String,
        files: [IntegrationFileChange],
        requiresUserTrustStep: Bool? = nil,
        trustInstruction: String? = nil,
        bridgeNote: String? = nil,
        expectedConnectionId: String,
        handshakeRequired: Bool = true,
        warnings: [String] = []
    ) {
        self.planId = planId
        self.harness = harness
        self.operation = operation
        self.createdAtMs = createdAtMs
        self.stableHelperPath = stableHelperPath
        self.files = files
        self.requiresUserTrustStep = requiresUserTrustStep ?? harness.requiresHookTrustStep
        self.trustInstruction = trustInstruction ?? harness.trustInstruction
        self.bridgeNote = bridgeNote ?? harness.integrationNote
        self.expectedConnectionId = expectedConnectionId
        self.handshakeRequired = handshakeRequired
        self.warnings = warnings
    }

    public var hasFileChanges: Bool {
        files.contains { $0.changeKind != .unchanged }
    }
}

public struct IntegrationApplyResult: Codable, Equatable, Sendable {
    public let planId: String
    public let harness: HarnessID
    public let operation: IntegrationOperation
    public let applied: Bool
    public let backupPaths: [String]
    public let connectionState: ConnectionState
    public let expectedConnectionId: String?
    public let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case harness
        case operation
        case applied
        case backupPaths = "backup_paths"
        case connectionState = "connection_state"
        case expectedConnectionId = "expected_connection_id"
        case errorMessage = "error_message"
    }

    public init(
        planId: String,
        harness: HarnessID,
        operation: IntegrationOperation,
        applied: Bool,
        backupPaths: [String] = [],
        connectionState: ConnectionState,
        expectedConnectionId: String? = nil,
        errorMessage: String? = nil
    ) {
        self.planId = planId
        self.harness = harness
        self.operation = operation
        self.applied = applied
        self.backupPaths = backupPaths
        self.connectionState = connectionState
        self.expectedConnectionId = expectedConnectionId
        self.errorMessage = errorMessage
    }
}
