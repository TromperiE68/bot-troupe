import CoreFoundation
import CryptoKit
import Foundation

// MARK: - Protocol Version & Provenance

public enum EventProtocolVersion: Int, Equatable, Sendable {
    case v1 = 1
    case v2 = 2
}

/// Transport channel through which an event reached the App process.
/// Only `.loopbackHTTP` and `.orcaPlugin` (when authenticated and non-synthetic) may verify a handshake.
public enum EventTransportKind: String, Equatable, Sendable {
    case loopbackHTTP = "loopback_http"
    case orcaPlugin = "orca_plugin"
    case manualCLI = "manual_cli"
    case internalDemo = "internal_demo"
    case replay = "replay"

    public var isEligibleForHandshake: Bool {
        switch self {
        case .loopbackHTTP, .orcaPlugin:
            return true
        case .manualCLI, .internalDemo, .replay:
            return false
        }
    }
}

/// Server-side provenance metadata attached by the caller (never accepted from the wire payload).
public struct EventProvenance: Equatable, Sendable {
    public let isAuthenticated: Bool
    public let transport: EventTransportKind
    public let isSimulated: Bool
    public let isReplay: Bool
    public let authenticatedSource: EventSource?
    public let receivedAtMs: Int64?

    public init(
        isAuthenticated: Bool,
        transport: EventTransportKind,
        isSimulated: Bool = false,
        isReplay: Bool = false,
        authenticatedSource: EventSource? = nil,
        receivedAtMs: Int64? = nil
    ) {
        self.isAuthenticated = isAuthenticated
        self.transport = transport
        self.isSimulated = isSimulated
        self.isReplay = isReplay
        self.authenticatedSource = authenticatedSource
        self.receivedAtMs = receivedAtMs
    }

    public static let authenticatedHookHTTP = EventProvenance(
        isAuthenticated: true,
        transport: .loopbackHTTP,
        authenticatedSource: .hook
    )

    public static let authenticatedHTTP = EventProvenance(
        isAuthenticated: true,
        transport: .loopbackHTTP
    )

    public static let authenticatedOrcaPlugin = EventProvenance(
        isAuthenticated: true,
        transport: .orcaPlugin,
        authenticatedSource: .orca
    )

    public static let manualCLI = EventProvenance(
        isAuthenticated: true,
        transport: .manualCLI
    )

    public static let unauthenticated = EventProvenance(
        isAuthenticated: false,
        transport: .loopbackHTTP
    )

    public static let simulated = EventProvenance(
        isAuthenticated: false,
        transport: .internalDemo,
        isSimulated: true
    )

    public static let replay = EventProvenance(
        isAuthenticated: true,
        transport: .replay,
        isReplay: true
    )
}

// MARK: - Basename & Display Text Sanitization

public enum BasenameSanitizer {
    public static let defaultBubbleMaxLength: Int = 24

    /// Returns true if a scalar is a C0/C1 control char or Unicode bidi/formatting override.
    public static func isUnsafeControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
            return true
        }
        if v == 0x061C || v == 0x200E || v == 0x200F || v == 0xFEFF {
            return true
        }
        if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) {
            return true
        }
        return false
    }

    public static func containsUnsafeControl(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUnsafeControlScalar)
    }

    /// Strict v2 wire basename validation (<= 64 chars, no slashes, dot segments, controls, or bidi overrides).
    public static func isValidWireBasename(_ raw: String) -> Bool {
        guard Event.isSafeBasename(raw), !containsUnsafeControl(raw) else {
            return false
        }
        return true
    }

    /// Extracts only the final directory name from a legacy v1 `cwd` path, immediately discarding the prefix.
    /// Rejects traversal paths (`..`), empty segments, `.`, `..`, and control-only values.
    public static func extractLegacyBasename(fromCwd raw: String?) -> String? {
        guard let raw else { return nil }
        let bounded = raw.count > 4096 ? String(raw.prefix(4096)) : raw
        let trimmed = bounded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Split on both POSIX and Windows separators and reject explicit parent traversal segments.
        let segments = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        guard !segments.isEmpty else { return nil }
        if segments.contains(where: { $0 == ".." }) {
            return nil
        }
        guard let last = segments.last else { return nil }
        return sanitizeBasename(String(last), maxLength: StageProtocol.maxBasenameLength)
    }

    /// Sanitizes a basename candidate by stripping control/bidi chars, slashes, and collapsing whitespace.
    public static func sanitizeBasename(_ raw: String?, maxLength: Int = StageProtocol.maxBasenameLength) -> String? {
        guard let raw, maxLength > 0 else { return nil }
        let bounded = raw.count > maxLength * 8 ? String(raw.prefix(maxLength * 8)) : raw
        var filtered = ""
        filtered.reserveCapacity(min(bounded.count, maxLength * 2))
        for scalar in bounded.unicodeScalars {
            if isUnsafeControlScalar(scalar) {
                continue
            }
            if scalar == "/" || scalar == "\\" {
                continue
            }
            if scalar.properties.isWhitespace {
                filtered.append(" ")
            } else {
                filtered.unicodeScalars.append(scalar)
            }
        }
        let collapsed = filtered
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty, collapsed != ".", collapsed != ".." else {
            return nil
        }
        return truncate(collapsed, maxLength: maxLength)
    }

    /// Sanitizes a basename for compact bubble display (hard-capped at 24 characters by default).
    public static func sanitizeForBubble(
        _ raw: String?,
        maxLength: Int = defaultBubbleMaxLength
    ) -> String? {
        sanitizeBasename(raw, maxLength: maxLength)
    }

    /// Sanitizes a short display label without allowing control characters or bidi overrides.
    public static func sanitizeDisplayName(
        _ raw: String?,
        maxLength: Int = StageProtocol.maxDisplayNameLength
    ) -> String? {
        guard let raw, maxLength > 0 else { return nil }
        let bounded = raw.count > maxLength * 8 ? String(raw.prefix(maxLength * 8)) : raw
        var filtered = ""
        filtered.reserveCapacity(min(bounded.count, maxLength * 2))
        for scalar in bounded.unicodeScalars {
            if isUnsafeControlScalar(scalar) {
                continue
            }
            if scalar.properties.isWhitespace {
                filtered.append(" ")
            } else {
                filtered.unicodeScalars.append(scalar)
            }
        }
        let collapsed = filtered
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return truncate(collapsed, maxLength: maxLength)
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        if maxLength <= 1 {
            return "…"
        }
        return String(text.prefix(maxLength - 1)) + "…"
    }
}

// MARK: - Bubble Summary Line Sanitizer (Contract §1.1.C)

/// Strict sanitizer for optional short status/reply bubble lines (`Event.summary`, `Interaction.replySummary`).
/// Strips controls, bidi overrides, markdown syntax, code blocks/snippets, credentials/tokens, and absolute paths,
/// then collapses whitespace and truncates cleanly to at most `maxLength` Unicode characters (default 40).
public enum BubbleLineSanitizer {
    public static let maxRawInputLength: Int = 256
    public static let defaultMaxLength: Int = 40
    /// Slightly wider cap used exclusively for `bubble_source: "agent_say"` persona lines (15–45 natural chars).
    public static let agentSayMaxLength: Int = 48

    private static let secretAssignmentRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:api[ _-]?key|access[_-]?token|refresh[_-]?token|session[_-]?token|token|secret|password|passwd|authorization)\s*[:=]\s*\S+"#
    )
    private static let bearerRegex = try! NSRegularExpression(
        pattern: #"(?i)\bbearer\s+(?!(?:authentication|auth|token|tokens|scheme)\b(?![-._~+/=]))[A-Za-z0-9._~+/=-]+"#
    )
    private static let tokenLiteralRegex = try! NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{8,}|xox[baprs]-[A-Za-z0-9-]{8,}|AKIA[0-9A-Z]{8,}|AIza[0-9A-Za-z_-]{12,})\b"#
    )
    private static let fileURLRegex = try! NSRegularExpression(
        pattern: #"(?i)file://\S+"#
    )
    private static let markdownLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\([^)]*\)"#
    )
    private static let leadingMarkdownPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:\s*(?:#{1,6}|>+|\*+|-|\d+\.)\s+)+"#
    )
    private static let markdownEmphasisRegex = try! NSRegularExpression(
        pattern: #"\*\*|__|~~"#
    )
    private static let absPathRegex = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\["'：:,，；;]))(?:~/[^\s'"\])]+|[A-Za-z]:[\\/][^\s'"\])]+|/(?:Users|home|tmp|var|etc|opt|usr|System|Library|Applications|private|Volumes|dev|proc|bin|sbin)(?:/[^\s'"\])]*)?|/[A-Za-z0-9._-]+/[A-Za-z0-9._/\-]+)"#
    )
    private static let fencedCodeRegex = try! NSRegularExpression(
        pattern: #"```[\s\S]*?```"#
    )
    private static let inlineCodeRegex = try! NSRegularExpression(
        pattern: #"`[^`]*`"#
    )
    private static let braceCodeRegex = try! NSRegularExpression(
        pattern: #"\{[^{}]*[;=][^{}]*\}"#
    )
    private static let placeholderOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:\[redacted\]|redacted|\.\.\.|…|[\p{P}\p{S}\s]+)$"#,
        options: [.caseInsensitive]
    )

    public static func sanitize(_ raw: String?, maxLength: Int = defaultMaxLength) -> String? {
        guard let raw, maxLength > 0 else { return nil }
        let bounded = raw.count > maxRawInputLength ? String(raw.prefix(maxRawInputLength)) : raw

        // 1. Strip unsafe control chars and bidi overrides; normalize CR/LF/TAB to spaces.
        var cleaned = ""
        cleaned.reserveCapacity(min(bounded.count, maxLength * 2))
        for scalar in bounded.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 {
                cleaned.append(" ")
            } else if BasenameSanitizer.isUnsafeControlScalar(scalar) {
                continue
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }

        // 2. Strip fenced/inline code blocks and brace-code blocks.
        cleaned = replacing(fencedCodeRegex, in: cleaned, with: " ")
        cleaned = replacing(inlineCodeRegex, in: cleaned, with: " ")
        cleaned = cleaned.replacingOccurrences(of: "`", with: " ")
        cleaned = replacing(braceCodeRegex, in: cleaned, with: " ")

        // 3. Unwrap markdown links and strip heading/quote/bold/strikethrough syntax.
        cleaned = replacing(markdownLinkRegex, in: cleaned, with: "$1")
        cleaned = replacing(leadingMarkdownPrefixRegex, in: cleaned, with: "")
        cleaned = replacing(markdownEmphasisRegex, in: cleaned, with: "")

        // 4. Redact secrets, tokens, bearer strings, file URLs, and absolute/home paths.
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        guard ![bearerRegex, secretAssignmentRegex, tokenLiteralRegex].contains(where: {
            $0.firstMatch(in: cleaned, range: range) != nil
        }) else { return nil }
        cleaned = replacing(fileURLRegex, in: cleaned, with: " ")
        cleaned = replacing(absPathRegex, in: cleaned, with: " ")

        // 5. Collapse whitespace and trim.
        var collapsed = cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Trim dangling separators introduced by redaction.
        let danglingEdge = CharacterSet(charactersIn: "·|-:;,.，；：")
        while let first = collapsed.unicodeScalars.first, danglingEdge.contains(first) {
            collapsed.unicodeScalars.removeFirst()
        }
        collapsed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = collapsed.unicodeScalars.last,
              CharacterSet(charactersIn: "·|-:;,").contains(last) {
            collapsed.unicodeScalars.removeLast()
        }
        collapsed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !collapsed.isEmpty else { return nil }

        // 6. Drop leftover placeholder/punctuation-only text or code-dense snippets.
        let fullRange = NSRange(collapsed.startIndex..., in: collapsed)
        if placeholderOnlyRegex.firstMatch(in: collapsed, options: [], range: fullRange) != nil {
            return nil
        }
        if looksLikeCodeSnippet(collapsed) {
            return nil
        }

        guard collapsed.count > maxLength else { return collapsed }
        if maxLength == 1 { return "…" }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func looksLikeCodeSnippet(_ text: String) -> Bool {
        if text.contains("=>") || text.contains("::") || text.contains("===") || text.contains("!==") {
            return true
        }
        let codePunct: Set<Character> = ["{", "}", "[", "]", ";", "=", "<", ">", "$", "|", "&", "\\"]
        var punctCount = 0
        var wordCount = 0
        for ch in text {
            if codePunct.contains(ch) {
                punctCount += 1
            } else if ch.isLetter || ch.isNumber {
                wordCount += 1
            }
        }
        if punctCount >= 3 && Double(punctCount) / Double(max(1, punctCount + wordCount)) >= 0.25 {
            return true
        }
        let lower = text.lowercased()
        let codePrefixes = ["const ", "let ", "var ", "func ", "function ", "def ", "class ", "import ", "export ", "return "]
        if codePrefixes.contains(where: { lower.hasPrefix($0) }) && punctCount >= 1 {
            return true
        }
        return false
    }
}

// MARK: - Decoded Envelope Types

public struct DecodedAgentStatus: Equatable, Sendable {
    public let event: Event
    public let protocolVersion: EventProtocolVersion
    public let hadExplicitEventId: Bool
    public let hadExplicitOccurredAtMs: Bool
    public let hadExplicitSessionId: Bool
    /// Deterministic SHA-256 fingerprint used for 2s deduplication when `event_id` is omitted.
    public let fingerprint: String
    /// Sanitized lowercase source tag for non-sensitive diagnostics/policy checks.
    public let rawSourceTag: String?
    /// True when the payload originates from manual CLI, smoke, test, demo, simulation, or replay tags.
    public let isManualOrSynthetic: Bool
    public let isSimulated: Bool
    public let isReplay: Bool
    /// True when the session key came from an explicit `session_id`, `connection_id`, or `(host_pid, host_started_at)`.
    public let hasReliableInstanceIdentity: Bool
    /// Count of legacy v1 sensitive fields dropped without persisting, echoing, or logging their values.
    public let droppedSensitiveFieldCount: Int
    /// Normalized slug of the legacy `bot` field if provided.
    public let normalizedBotSlug: String?
    /// Optional `bot` attribution for confirmed parent matching (never used as non-Orca SessionKey namespace).
    public let hasParentAttribution: Bool
    /// Server-side provenance attached when decoding.
    public let provenance: EventProvenance

    public init(
        event: Event,
        protocolVersion: EventProtocolVersion,
        hadExplicitEventId: Bool,
        hadExplicitOccurredAtMs: Bool,
        hadExplicitSessionId: Bool,
        fingerprint: String,
        rawSourceTag: String?,
        isManualOrSynthetic: Bool,
        isSimulated: Bool,
        isReplay: Bool,
        hasReliableInstanceIdentity: Bool,
        droppedSensitiveFieldCount: Int,
        normalizedBotSlug: String?,
        hasParentAttribution: Bool,
        provenance: EventProvenance
    ) {
        self.event = event
        self.protocolVersion = protocolVersion
        self.hadExplicitEventId = hadExplicitEventId
        self.hadExplicitOccurredAtMs = hadExplicitOccurredAtMs
        self.hadExplicitSessionId = hadExplicitSessionId
        self.fingerprint = fingerprint
        self.rawSourceTag = rawSourceTag
        self.isManualOrSynthetic = isManualOrSynthetic
        self.isSimulated = isSimulated
        self.isReplay = isReplay
        self.hasReliableInstanceIdentity = hasReliableInstanceIdentity
        self.droppedSensitiveFieldCount = droppedSensitiveFieldCount
        self.normalizedBotSlug = normalizedBotSlug
        self.hasParentAttribution = hasParentAttribution
        self.provenance = provenance
    }

    /// True only if the event itself and its provenance allow handshake verification.
    /// The SessionStore additionally checks connection ID, generation, hook timestamp, freshness, and acceptance.
    public var isEligibleForHandshake: Bool {
        protocolVersion == .v2
            && provenance.isAuthenticated
            && provenance.transport.isEligibleForHandshake
            && !provenance.isSimulated
            && !provenance.isReplay
            && !isSimulated
            && !isReplay
            && !isManualOrSynthetic
            && event.harness.isFirstClass
            && !event.harness.isPaseo
            && event.source == (event.harness.isOrca ? .orca : .hook)
            && (provenance.authenticatedSource == nil || provenance.authenticatedSource == event.source)
    }

    public static func computeFingerprint(
        harness: HarnessID,
        sessionKey: SessionKey,
        state: AgentEventState,
        activity: BotActivityKind?,
        cwdBasename: String?,
        turnId: String?,
        seq: UInt64?,
        outcome: EventOutcome?,
        toolCount: Int?,
        bigTask: Bool?,
        callId: String?,
        parentSessionId: String?
    ) -> String {
        let components: [String] = [
            harness.rawValue,
            sessionKey.canonicalKey,
            state.rawValue,
            UrgencyLevel.from(state: state).wireName,
            activity?.rawValue ?? "",
            cwdBasename ?? "",
            turnId ?? "",
            seq.map(String.init) ?? "",
            outcome?.rawValue ?? "",
            toolCount.map(String.init) ?? "",
            bigTask.map { $0 ? "1" : "0" } ?? "",
            callId ?? "",
            parentSessionId ?? ""
        ]
        // Null-byte separator prevents boundary ambiguity across fields.
        let joined = components.joined(separator: "\0")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public struct LegacySyncEntry: Equatable, Sendable {
    public let bot: String
    public let displayName: String?
    public let state: AgentEventState
    public let sessionId: String?
    public let turnId: String?
    public let occurredAtMs: Int64?

    public init(
        bot: String,
        displayName: String? = nil,
        state: AgentEventState,
        sessionId: String? = nil,
        turnId: String? = nil,
        occurredAtMs: Int64? = nil
    ) {
        self.bot = bot
        self.displayName = displayName
        self.state = state
        self.sessionId = sessionId
        self.turnId = turnId
        self.occurredAtMs = occurredAtMs
    }
}

public struct LegacySyncPayload: Equatable, Sendable {
    public let source: EventSource
    public let focusedBot: String?
    public let focusedBotProvided: Bool
    public let engagedBots: [String: Int64]?
    public let isComplete: Bool
    public let entries: [LegacySyncEntry]
    public let occurredAtMs: Int64?
    public let isSimulated: Bool
    public let droppedSensitiveFieldCount: Int
    public let provenance: EventProvenance

    public init(
        source: EventSource = .orca,
        focusedBot: String? = nil,
        focusedBotProvided: Bool = false,
        engagedBots: [String: Int64]? = nil,
        entries: [LegacySyncEntry] = [],
        isComplete: Bool = true,
        occurredAtMs: Int64? = nil,
        isSimulated: Bool = false,
        droppedSensitiveFieldCount: Int = 0,
        provenance: EventProvenance = .authenticatedOrcaPlugin
    ) {
        self.source = source
        self.focusedBot = focusedBot
        self.focusedBotProvided = focusedBotProvided
        self.engagedBots = engagedBots
        self.isComplete = isComplete
        self.entries = entries
        self.occurredAtMs = occurredAtMs
        self.isSimulated = isSimulated
        self.droppedSensitiveFieldCount = droppedSensitiveFieldCount
        self.provenance = provenance
    }
}

public struct LegacyWorkspaceChangedPayload: Equatable, Sendable {
    public let source: EventSource
    public let bot: String?
    public let displayName: String?
    public let workspaceId: String?
    public let occurredAtMs: Int64?
    public let provenance: EventProvenance

    public init(
        source: EventSource = .orca,
        bot: String? = nil,
        displayName: String? = nil,
        workspaceId: String? = nil,
        occurredAtMs: Int64? = nil,
        provenance: EventProvenance = .authenticatedOrcaPlugin
    ) {
        self.source = source
        self.bot = bot
        self.displayName = displayName
        self.workspaceId = workspaceId
        self.occurredAtMs = occurredAtMs
        self.provenance = provenance
    }
}

public enum DecodedStagePayload: Equatable, Sendable {
    case agentStatus(DecodedAgentStatus)
    case legacySync(LegacySyncPayload)
    case legacyWorkspaceChanged(LegacyWorkspaceChangedPayload)
}

// MARK: - Decode Errors (Non-Sensitive Descriptions Only)

public enum EventDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyPayload
    case payloadTooLarge
    case maxDepthExceeded
    case invalidJSON
    case duplicateKey(String)
    case unsupportedVersion
    case unsupportedEventType
    case missingRequiredField(String)
    case invalidFieldType(String)
    case invalidFieldValue(String)
    case invalidSourceHarnessPair
    case unexpectedField(String)
    case forbiddenSensitiveField(String)
    case forbiddenConfigField(String)
    case forbiddenPaseoField(String)
    case invalidOutcomeStatePair
    case selfReferencingParent
    case validationFailed([ContractValidationError])

    public var description: String {
        switch self {
        case .emptyPayload: return "empty_payload"
        case .payloadTooLarge: return "payload_too_large"
        case .maxDepthExceeded: return "max_depth_exceeded"
        case .invalidJSON: return "invalid_json"
        case .duplicateKey(let key): return "duplicate_key(\(key))"
        case .unsupportedVersion: return "unsupported_version"
        case .unsupportedEventType: return "unsupported_event_type"
        case .missingRequiredField(let field): return "missing_required_field(\(field))"
        case .invalidFieldType(let field): return "invalid_field_type(\(field))"
        case .invalidFieldValue(let field): return "invalid_field_value(\(field))"
        case .invalidSourceHarnessPair: return "invalid_source_harness_pair"
        case .unexpectedField(let field): return "unexpected_field(\(field))"
        case .forbiddenSensitiveField(let field): return "forbidden_sensitive_field(\(field))"
        case .forbiddenConfigField(let field): return "forbidden_config_field(\(field))"
        case .forbiddenPaseoField(let field): return "forbidden_paseo_field(\(field))"
        case .invalidOutcomeStatePair: return "invalid_outcome_state_pair"
        case .selfReferencingParent: return "self_referencing_parent"
        case .validationFailed(let errs): return "validation_failed(\(errs.count))"
        }
    }
}

// MARK: - EventDecoder

/// Strict v2 event decoder with bounded legacy v1 / old notify compatibility.
/// Rejects forbidden sensitive fields and forged config/attestation keys in v2 payloads,
/// strips legacy v1 sensitive payloads without persisting or echoing them,
/// and never allows untrusted fields to upgrade handshake provenance.
public enum EventDecoder {
    public static let maxJSONDepth: Int = HookLimits.maxJSONDepth
    public static let maxPayloadBytes: Int = StageProtocol.maxPayloadBytes

    private static let v2AllowedKeys: Set<String> = [
        "v",
        "type",
        "source",
        "harness",
        "event_id",
        "occurred_at_ms",
        "state",
        "session_id",
        "turn_id",
        "seq",
        "activity",
        "cwd_basename",
        "host_bundle",
        "host_pid",
        "host_started_at",
        "connection_id",
        "call_id",
        "parent_session_id",
        "bot",
        "display_name",
        "outcome",
        "tool_count",
        "big_task",
        "summary",
        "bubble_source",
        "provider_session_digest",
        "adapter_provider",
        // Optional monotonic downgrade flags (can only mark an event synthetic/untrusted for handshake).
        "simulated",
        "is_simulated",
        "replay",
        "is_replay",
        "demo",
        "is_demo"
    ]

    private static let paseoForbiddenKeys: Set<String> = [
        "bot",
        "display_name",
        "parent_session_id",
        "summary",
        "cwd_basename",
        "host_bundle",
        "host_pid"
    ]

    private static let sensitiveKeysLower: Set<String> = {
        var set = Set(StageProtocol.forbiddenSensitiveFieldNames.map { $0.lowercased() })
        set.formUnion([
            "lastassistantmessage",
            "toolinput",
            "tooloutput",
            "fullpath",
            "apikey",
            "access_token",
            "accesstoken",
            "refresh_token",
            "refreshtoken",
            "password",
            "passwd",
            "private_key",
            "privatekey",
            "cookie",
            "cookies",
            "session_token",
            "sessiontoken",
            "bearer"
        ])
        return set
    }()

    /// Privileged configuration and forged attestation keys rejected in BOTH v2 and v1 payloads.
    private static let forgedConfigKeysLower: Set<String> = [
        "schemaversion", "schema_version",
        "ttsstatusurl", "tts_status_url",
        "ttsspeakurl", "tts_speak_url",
        "ttsspeakcommand", "tts_speak_command",
        "allownonloopbacktts", "allow_non_loopback_tts",
        "ttscommandconfirmedhash", "tts_command_confirmed_hash",
        "ttscommandpendingconfirmation", "tts_command_pending_confirmation",
        "petsdirs", "pets_dirs",
        "customhostapps", "custom_host_apps",
        "crosspetbridgeenabled", "crosspet_bridge_enabled",
        "crosspetstatedir", "crosspet_state_dir",
        "botpets", "bot_pets",
        "botcolors", "bot_colors",
        "displaymode", "display_mode",
        "bubblestyle", "bubble_style",
        "maxconcurrentpets", "max_concurrent_pets",
        "maxvisiblepets", "max_visible_pets",
        "keepvisiblewhileworking", "keep_visible_while_working",
        "lingerseconds", "linger_seconds",
        "botkeepvisiblewhileworking", "bot_keep_visible_while_working",
        "botlingerseconds", "bot_linger_seconds",
        "hostmode", "host_mode",
        "dockedge", "dock_edge",
        "appearancescope", "appearance_scope",
        "showdiscoveredbots", "show_discovered_bots",
        "pinnedbots", "pinned_bots",
        "dutybot", "duty_bot",
        "paused",
        "pauseuntil", "pause_until",
        "enabled",
        "config", "config_patch", "configpatch", "settings",
        "trusted", "verified", "is_verified", "isverified",
        "handshake_verified", "handshakeverified",
        "connection_state", "connectionstate",
        "hook_written_at_ms", "hookwrittenatms",
        "auth_token", "authtoken",
        "authenticated", "is_authenticated", "isauthenticated",
        "provenance", "origin_verified", "originverified"
    ]

    private static let manualOrSyntheticSources: Set<String> = [
        "manual", "cli", "user", "external", "test", "demo",
        "sim", "simulated", "replay", "smoke"
    ]

    private static let simulatedSourceTags: Set<String> = [
        "demo", "sim", "simulated", "smoke"
    ]

    private static let knownHookSourceTags: Set<String> = [
        "hook", "claude", "claude-code", "claude_code",
        "codex", "dsh", "deepseek", "deepseek-harness", "deepseek_harness",
        "antigravity", "cursor", "gemini", "gemini-cli", "gemini_cli",
        "opencode", "open-code", "open_code"
    ]

    // MARK: - Public Decoding Entry Points

    public static func decode(
        _ data: Data,
        provenance: EventProvenance = .authenticatedHTTP,
        nowMs: Int64? = nil,
        fallbackTimestampMs: Int64? = nil
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        guard !data.isEmpty else {
            return .failure(.emptyPayload)
        }
        guard data.count <= maxPayloadBytes else {
            return .failure(.payloadTooLarge)
        }
        guard !HookJSONInspector.exceedsMaxDepth(data, maxDepth: maxJSONDepth) else {
            return .failure(.maxDepthExceeded)
        }
        if let duplicateKey = findDuplicateJSONKey(in: data, maxDepth: maxJSONDepth) {
            return .failure(.duplicateKey(sanitizeErrorKey(duplicateKey)))
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let obj = raw as? [String: Any] else {
            return .failure(.invalidJSON)
        }
        return decodeObject(obj, provenance: provenance, nowMs: nowMs, fallbackTimestampMs: fallbackTimestampMs)
    }

    public static func decodeObject(
        _ obj: [String: Any],
        provenance: EventProvenance = .authenticatedHTTP,
        nowMs: Int64? = nil,
        fallbackTimestampMs: Int64? = nil
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        // 1. Always reject forged config / privilege / attestation keys anywhere in the object tree.
        if let forged = findForbiddenKey(in: obj, matchSet: forgedConfigKeysLower, maxDepth: maxJSONDepth) {
            return .failure(.forbiddenConfigField(sanitizeErrorKey(forged)))
        }

        // 2. Detect envelope version strictly.
        let version: EventProtocolVersion
        if let rawV = obj["v"], !(rawV is NSNull) {
            guard let intV = strictInt64(rawV) else {
                return .failure(.invalidFieldType("v"))
            }
            guard let parsed = EventProtocolVersion(rawValue: Int(intV)) else {
                return .failure(.unsupportedVersion)
            }
            version = parsed
        } else {
            version = .v1
        }

        let effectiveNowMs = nowMs ?? provenance.receivedAtMs
        let effectiveFallbackMs = fallbackTimestampMs ?? effectiveNowMs

        switch version {
        case .v2:
            return decodeV2(obj, provenance: provenance, nowMs: effectiveNowMs)
        case .v1:
            return decodeV1(obj, provenance: provenance, nowMs: effectiveFallbackMs)
        }
    }

    /// Resolves a canonical `HarnessID` from legacy v1 aliases (returns `.external` for unknown names).
    public static func normalizeLegacyHarnessAlias(_ raw: String?) -> HarnessID? {
        guard let raw else { return nil }
        let norm = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        guard !norm.isEmpty else { return nil }
        switch norm {
        case "claude", "claude-code", "claudecode":
            return .claudeCode
        case "codex", "codex-cli":
            return .codex
        case "dsh", "deepseek", "deepseek-harness", "deepseekharness":
            return .deepseekHarness
        case "antigravity":
            return .antigravity
        case "cursor":
            return .cursor
        case "gemini", "gemini-cli", "geminicli":
            return .geminiCLI
        case "opencode", "open-code":
            return .openCode
        case "orca", "orca-plugin":
            return .orca
        case "external":
            return .external
        default:
            return nil
        }
    }

    // MARK: - Strict v2 Decoder

    private static func decodeV2(
        _ obj: [String: Any],
        provenance: EventProvenance,
        nowMs: Int64?
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        // Reject any forbidden sensitive key anywhere in payload (top-level or nested).
        if let sensitive = findForbiddenKey(in: obj, matchSet: sensitiveKeysLower, maxDepth: maxJSONDepth) {
            return .failure(.forbiddenSensitiveField(sanitizeErrorKey(sensitive)))
        }

        // Reject any unknown or non-canonical (e.g. camelCase) top-level keys.
        for key in obj.keys.sorted() where !v2AllowedKeys.contains(key) {
            return .failure(.unexpectedField(sanitizeErrorKey(key)))
        }

        // Required: type == "agent.status"
        guard let rawType = obj["type"] else {
            return .failure(.missingRequiredField("type"))
        }
        guard let typeStr = strictString(rawType) else {
            return .failure(.invalidFieldType("type"))
        }
        guard let eventType = StageEventType(rawValue: typeStr) else {
            return .failure(.unsupportedEventType)
        }

        // Required: source ("hook" | "orca")
        guard let rawSource = obj["source"] else {
            return .failure(.missingRequiredField("source"))
        }
        guard let sourceStr = strictString(rawSource) else {
            return .failure(.invalidFieldType("source"))
        }
        guard let source = EventSource(rawValue: sourceStr) else {
            return .failure(.invalidFieldValue("source"))
        }

        // Required: harness (canonical only; no legacy aliases in v2)
        guard let rawHarness = obj["harness"] else {
            return .failure(.missingRequiredField("harness"))
        }
        guard let harnessStr = strictString(rawHarness) else {
            return .failure(.invalidFieldType("harness"))
        }
        guard let harness = HarnessID(rawValue: harnessStr) else {
            return .failure(.invalidFieldValue("harness"))
        }

        // Strict v2 pairing: source == .paseo <-> harness == .paseo, and non-paseo transports may not impersonate .paseo.
        if (source == .paseo) != (harness == .paseo) {
            return .failure(.invalidSourceHarnessPair)
        }
        if source == .paseo {
            if let authSource = provenance.authenticatedSource, authSource != .paseo {
                return .failure(.invalidSourceHarnessPair)
            }
            for key in obj.keys.sorted() where paseoForbiddenKeys.contains(key) {
                return .failure(.forbiddenPaseoField(sanitizeErrorKey(key)))
            }
        }

        // Optional: provider_session_digest (strict 64 lowercase hex chars)
        let providerSessionDigest: String?
        if let rawDigest = obj["provider_session_digest"], !(rawDigest is NSNull) {
            guard let digestStr = strictString(rawDigest) else {
                return .failure(.invalidFieldType("provider_session_digest"))
            }
            guard AdapterTupleDigest.isLowercaseHex64(digestStr) else {
                return .failure(.invalidFieldValue("provider_session_digest"))
            }
            providerSessionDigest = digestStr
        } else {
            providerSessionDigest = nil
        }

        // Optional: adapter_provider (ASCII [a-z0-9_-]{1,48}, permitted only when source == .paseo)
        let adapterProvider: String?
        if let rawProvider = obj["adapter_provider"], !(rawProvider is NSNull) {
            guard source == .paseo else {
                return .failure(.invalidFieldValue("adapter_provider"))
            }
            guard let providerStr = strictString(rawProvider) else {
                return .failure(.invalidFieldType("adapter_provider"))
            }
            guard AdapterTupleDigest.isValidAdapterProvider(providerStr) else {
                return .failure(.invalidFieldValue("adapter_provider"))
            }
            adapterProvider = providerStr
        } else {
            adapterProvider = nil
        }

        // Required: event_id
        guard let rawEventId = obj["event_id"] else {
            return .failure(.missingRequiredField("event_id"))
        }
        guard let eventId = strictString(rawEventId) else {
            return .failure(.invalidFieldType("event_id"))
        }
        let trimmedEventId = eventId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEventId.isEmpty
            || trimmedEventId.count > StageProtocol.maxEventIdLength
            || BasenameSanitizer.containsUnsafeControl(trimmedEventId) {
            return .failure(.invalidFieldValue("event_id"))
        }
        if source == .paseo, !AdapterTupleDigest.isValidPaseoEventId(trimmedEventId) {
            return .failure(.invalidFieldValue("event_id"))
        }

        // Required: occurred_at_ms (strict integer > 0)
        guard let rawOccurred = obj["occurred_at_ms"] else {
            return .failure(.missingRequiredField("occurred_at_ms"))
        }
        guard let occurredAtMs = strictInt64(rawOccurred) else {
            return .failure(.invalidFieldType("occurred_at_ms"))
        }
        if occurredAtMs <= 0 {
            return .failure(.invalidFieldValue("occurred_at_ms"))
        }

        // Optional: bubble_source ("agent_say" | "auto" | "summary")
        let bubbleSource: BubbleSource?
        if let rawBubbleSource = obj["bubble_source"], !(rawBubbleSource is NSNull) {
            guard let sourceStr = strictString(rawBubbleSource) else {
                return .failure(.invalidFieldType("bubble_source"))
            }
            guard let parsed = BubbleSource(rawValue: sourceStr) else {
                return .failure(.invalidFieldValue("bubble_source"))
            }
            bubbleSource = parsed
        } else {
            bubbleSource = nil
        }

        // Required: state (canonical only). `agent_say` bubbles may omit state and keep the active working turn.
        let state: AgentEventState
        if let rawState = obj["state"], !(rawState is NSNull) {
            guard let stateStr = strictString(rawState) else {
                return .failure(.invalidFieldType("state"))
            }
            guard let parsed = AgentEventState(rawValue: stateStr) else {
                return .failure(.invalidFieldValue("state"))
            }
            state = parsed
        } else if bubbleSource == .agentSay {
            state = .working
        } else if obj["state"] == nil {
            return .failure(.missingRequiredField("state"))
        } else {
            return .failure(.invalidFieldType("state"))
        }

        // Optional fields (strict type & invariant checks).
        let sessionId: String?
        switch parseOptionalStrictIdentifier(obj, key: "session_id", maxLength: StageProtocol.maxIdentifierLength, disallowSlashesAndSpaces: true) {
        case .success(let value): sessionId = value
        case .failure(let err): return .failure(err)
        }

        let turnId: String?
        switch parseOptionalStrictIdentifier(obj, key: "turn_id", maxLength: StageProtocol.maxIdentifierLength, disallowSlashesAndSpaces: false) {
        case .success(let value): turnId = value
        case .failure(let err): return .failure(err)
        }

        if source == .paseo {
            guard let sessionId else {
                return .failure(.missingRequiredField("session_id"))
            }
            guard AdapterTupleDigest.isValidPaseoSessionId(sessionId) else {
                return .failure(.invalidFieldValue("session_id"))
            }
            if let turnId, !AdapterTupleDigest.isValidPaseoTurnId(turnId) {
                return .failure(.invalidFieldValue("turn_id"))
            }
        }

        let seq: UInt64?
        if let rawSeq = obj["seq"], !(rawSeq is NSNull) {
            guard let seqInt = strictInt64(rawSeq) else {
                return .failure(.invalidFieldType("seq"))
            }
            guard seqInt >= 0, UInt64(seqInt) <= StageProtocol.maxSafeJSONInteger else {
                return .failure(.invalidFieldValue("seq"))
            }
            seq = UInt64(seqInt)
        } else {
            seq = nil
        }

        let activity: BotActivityKind?
        if let rawActivity = obj["activity"], !(rawActivity is NSNull) {
            guard let actStr = strictString(rawActivity) else {
                return .failure(.invalidFieldType("activity"))
            }
            guard let parsed = BotActivityKind(rawValue: actStr) else {
                return .failure(.invalidFieldValue("activity"))
            }
            activity = parsed
        } else {
            activity = nil
        }

        let cwdBasename: String?
        if let rawBase = obj["cwd_basename"], !(rawBase is NSNull) {
            guard let baseStr = strictString(rawBase) else {
                return .failure(.invalidFieldType("cwd_basename"))
            }
            guard BasenameSanitizer.isValidWireBasename(baseStr) else {
                return .failure(.invalidFieldValue("cwd_basename"))
            }
            cwdBasename = baseStr.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            cwdBasename = nil
        }

        let hostBundle: String?
        if let rawBundle = obj["host_bundle"], !(rawBundle is NSNull) {
            guard let bundleStr = strictString(rawBundle) else {
                return .failure(.invalidFieldType("host_bundle"))
            }
            guard Event.isSafeBundleId(bundleStr) else {
                return .failure(.invalidFieldValue("host_bundle"))
            }
            hostBundle = bundleStr.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            hostBundle = nil
        }

        let hostPid: Int32?
        if let rawPid = obj["host_pid"], !(rawPid is NSNull) {
            guard let pidInt = strictInt64(rawPid) else {
                return .failure(.invalidFieldType("host_pid"))
            }
            guard pidInt > 0, pidInt <= Int64(Int32.max) else {
                return .failure(.invalidFieldValue("host_pid"))
            }
            hostPid = Int32(pidInt)
        } else {
            hostPid = nil
        }

        let hostStartedAt: Int64?
        if let rawStart = obj["host_started_at"], !(rawStart is NSNull) {
            guard let startInt = strictInt64(rawStart) else {
                return .failure(.invalidFieldType("host_started_at"))
            }
            guard startInt > 0 else {
                return .failure(.invalidFieldValue("host_started_at"))
            }
            hostStartedAt = startInt
        } else {
            hostStartedAt = nil
        }

        let connectionId: String?
        switch parseOptionalStrictIdentifier(obj, key: "connection_id", maxLength: StageProtocol.maxIdentifierLength, disallowSlashesAndSpaces: true) {
        case .success(let value): connectionId = value
        case .failure(let err): return .failure(err)
        }

        let callId: String?
        switch parseOptionalStrictIdentifier(obj, key: "call_id", maxLength: StageProtocol.maxIdentifierLength, disallowSlashesAndSpaces: false) {
        case .success(let value): callId = value
        case .failure(let err): return .failure(err)
        }

        let parentSessionId: String?
        switch parseOptionalStrictIdentifier(obj, key: "parent_session_id", maxLength: StageProtocol.maxIdentifierLength, disallowSlashesAndSpaces: true) {
        case .success(let value): parentSessionId = value
        case .failure(let err): return .failure(err)
        }

        if let sessionId, let parentSessionId, sessionId == parentSessionId {
            return .failure(.selfReferencingParent)
        }

        let normalizedBot: String?
        if let rawBot = obj["bot"], !(rawBot is NSNull) {
            guard let botStr = strictString(rawBot) else {
                return .failure(.invalidFieldType("bot"))
            }
            guard let normalized = BotIdNormalizer.normalize(botStr) else {
                return .failure(.invalidFieldValue("bot"))
            }
            normalizedBot = normalized
        } else {
            normalizedBot = nil
        }

        let displayName: String?
        if let rawName = obj["display_name"], !(rawName is NSNull) {
            guard let nameStr = strictString(rawName) else {
                return .failure(.invalidFieldType("display_name"))
            }
            let trimmed = nameStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= StageProtocol.maxDisplayNameLength,
                  !BasenameSanitizer.containsUnsafeControl(trimmed) else {
                return .failure(.invalidFieldValue("display_name"))
            }
            displayName = trimmed
        } else {
            displayName = nil
        }

        let outcome: EventOutcome?
        if let rawOutcome = obj["outcome"], !(rawOutcome is NSNull) {
            guard let outStr = strictString(rawOutcome) else {
                return .failure(.invalidFieldType("outcome"))
            }
            guard let parsed = EventOutcome(rawValue: outStr) else {
                return .failure(.invalidFieldValue("outcome"))
            }
            outcome = parsed
        } else {
            outcome = nil
        }

        if source == .paseo, let outcome {
            if state == .done && outcome != .success {
                return .failure(.invalidOutcomeStatePair)
            }
            if state == .failed && outcome != .failure {
                return .failure(.invalidOutcomeStatePair)
            }
            if outcome == .cancellation && state != .idle {
                return .failure(.invalidOutcomeStatePair)
            }
        }

        let toolCount: Int?
        if let rawCount = obj["tool_count"], !(rawCount is NSNull) {
            guard let countInt = strictInt64(rawCount) else {
                return .failure(.invalidFieldType("tool_count"))
            }
            guard countInt >= 0, countInt <= Int64(Int.max) else {
                return .failure(.invalidFieldValue("tool_count"))
            }
            toolCount = Int(countInt)
        } else {
            toolCount = nil
        }

        let bigTask: Bool?
        if let rawBig = obj["big_task"], !(rawBig is NSNull) {
            guard let boolVal = JSONTypeHelper.bool(rawBig) else {
                return .failure(.invalidFieldType("big_task"))
            }
            bigTask = boolVal
        } else {
            bigTask = nil
        }

        let summary: String?
        if let rawSummary = obj["summary"], !(rawSummary is NSNull) {
            guard let summaryStr = strictString(rawSummary) else {
                return .failure(.invalidFieldType("summary"))
            }
            let summaryLimit = bubbleSource == .agentSay
                ? BubbleLineSanitizer.agentSayMaxLength
                : BubbleLineSanitizer.defaultMaxLength
            summary = BubbleLineSanitizer.sanitize(summaryStr, maxLength: summaryLimit)
        } else {
            summary = nil
        }

        let payloadSim: Bool
        switch parseOptionalDowngradeFlag(obj, keys: ["simulated", "is_simulated", "demo", "is_demo"]) {
        case .success(let flag): payloadSim = flag
        case .failure(let err): return .failure(err)
        }

        let payloadReplay: Bool
        switch parseOptionalDowngradeFlag(obj, keys: ["replay", "is_replay"]) {
        case .success(let flag): payloadReplay = flag
        case .failure(let err): return .failure(err)
        }

        let event = Event(
            v: StageProtocol.eventVersion,
            type: eventType,
            source: source,
            harness: harness,
            eventId: trimmedEventId,
            occurredAtMs: occurredAtMs,
            state: state,
            sessionId: sessionId,
            turnId: turnId,
            seq: seq,
            activity: activity,
            cwdBasename: cwdBasename,
            hostBundle: hostBundle,
            hostPid: hostPid,
            hostStartedAt: hostStartedAt,
            connectionId: connectionId,
            callId: callId,
            parentSessionId: parentSessionId,
            bot: normalizedBot,
            displayName: displayName,
            outcome: outcome,
            toolCount: toolCount,
            bigTask: bigTask,
            summary: summary,
            bubbleSource: bubbleSource,
            providerSessionDigest: providerSessionDigest,
            adapterProvider: adapterProvider
        )

        let validationErrors = event.validate(nowMs: nowMs)
        if !validationErrors.isEmpty {
            return .failure(.validationFailed(validationErrors))
        }

        let isSimulated = provenance.isSimulated || payloadSim
        let isReplay = provenance.isReplay || payloadReplay
        let hasReliableInstance = (sessionId != nil)
            || (connectionId != nil)
            || (hostPid != nil && hostStartedAt != nil)
        let sessionKey = event.sessionKey
        let fingerprint = DecodedAgentStatus.computeFingerprint(
            harness: harness,
            sessionKey: sessionKey,
            state: state,
            activity: activity,
            cwdBasename: cwdBasename,
            turnId: turnId,
            seq: seq,
            outcome: outcome,
            toolCount: toolCount,
            bigTask: bigTask,
            callId: callId,
            parentSessionId: parentSessionId
        )

        return .success(.agentStatus(DecodedAgentStatus(
            event: event,
            protocolVersion: .v2,
            hadExplicitEventId: true,
            hadExplicitOccurredAtMs: true,
            hadExplicitSessionId: sessionId != nil,
            fingerprint: fingerprint,
            rawSourceTag: source.rawValue,
            isManualOrSynthetic: isSimulated || isReplay,
            isSimulated: isSimulated,
            isReplay: isReplay,
            hasReliableInstanceIdentity: hasReliableInstance,
            droppedSensitiveFieldCount: 0,
            normalizedBotSlug: normalizedBot,
            hasParentAttribution: parentSessionId != nil,
            provenance: provenance
        )))
    }

    // MARK: - Legacy v1 Compatibility Decoder

    private static func decodeV1(
        _ obj: [String: Any],
        provenance: EventProvenance,
        nowMs: Int64?
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        let rawType = strictString(obj["type"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let resolvedType = (rawType == nil || rawType!.isEmpty) ? "agent.status" : rawType!

        switch resolvedType {
        case "workspace.changed":
            return decodeLegacyWorkspaceChanged(obj, provenance: provenance, nowMs: nowMs)
        case "sync":
            return decodeLegacySync(obj, provenance: provenance, nowMs: nowMs)
        case "agent.status":
            return decodeLegacyAgentStatus(obj, provenance: provenance, nowMs: nowMs)
        default:
            return .failure(.unsupportedEventType)
        }
    }

    private static func decodeLegacyWorkspaceChanged(
        _ obj: [String: Any],
        provenance: EventProvenance,
        nowMs: Int64?
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        let (source, _, _, _) = resolveLegacySource(obj)
        let bot = BotIdNormalizer.normalize(strictString(obj["bot"]))
        let displayName = BasenameSanitizer.sanitizeDisplayName(
            strictString(obj["display_name"] ?? obj["displayName"])
        )
        let workspaceId = sanitizeOptionalLegacyIdentifier(
            strictString(obj["workspace_id"] ?? obj["workspaceId"]),
            maxLength: StageProtocol.maxIdentifierLength,
            disallowSlashesAndSpaces: true
        )
        let (occurredAtMs, _) = resolveLegacyTimestampMs(obj, fallbackNowMs: nowMs ?? currentWallMs())
        return .success(.legacyWorkspaceChanged(LegacyWorkspaceChangedPayload(
            source: source,
            bot: bot,
            displayName: displayName,
            workspaceId: workspaceId,
            occurredAtMs: occurredAtMs,
            provenance: provenance
        )))
    }

    private static func decodeLegacySync(
        _ obj: [String: Any],
        provenance: EventProvenance,
        nowMs: Int64?
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        let droppedCount = countSensitiveKeys(in: obj, maxDepth: maxJSONDepth)
        let (source, _, isSim, isReplay) = resolveLegacySource(obj)
        let focusedBotProvided = obj.keys.contains("focused_bot") || obj.keys.contains("focusedBot")
        let focusedBot = BotIdNormalizer.normalize(strictString(obj["focused_bot"] ?? obj["focusedBot"]))

        var engagedBots: [String: Int64]? = nil
        if let rawEngaged = (obj["engaged_bots"] ?? obj["engagedBots"]) as? [String: Any] {
            var parsed: [String: Int64] = [:]
            for (rawId, rawVal) in rawEngaged {
                guard let botId = BotIdNormalizer.normalize(rawId),
                      let tsMs = numericTimestampToMs(rawVal) else {
                    continue
                }
                parsed[botId] = tsMs
            }
            engagedBots = parsed
        }

        var entries: [LegacySyncEntry] = []
        if let rawBots = obj["bots"] as? [[String: Any]] {
            entries.reserveCapacity(min(rawBots.count, 512))
            for item in rawBots.prefix(512) {
                guard let botId = BotIdNormalizer.normalize(strictString(item["bot"])),
                      let state = AgentEventState(fuzzy: strictString(item["state"])) else {
                    continue
                }
                let displayName = BasenameSanitizer.sanitizeDisplayName(
                    strictString(item["display_name"] ?? item["displayName"])
                )
                let sessionId = sanitizeLegacySessionId(
                    strictString(item["session_id"] ?? item["sessionId"])
                )
                let turnId = sanitizeOptionalLegacyIdentifier(
                    strictString(item["turn_id"] ?? item["turnId"]),
                    maxLength: StageProtocol.maxIdentifierLength,
                    disallowSlashesAndSpaces: false
                )
                let entryTs = resolveLegacyOptionalTimestampMs(item)
                entries.append(LegacySyncEntry(
                    bot: botId,
                    displayName: displayName,
                    state: state,
                    sessionId: sessionId,
                    turnId: turnId,
                    occurredAtMs: entryTs
                ))
            }
        }

        let (occurredAtMs, _) = resolveLegacyTimestampMs(obj, fallbackNowMs: nowMs ?? currentWallMs())
        let payloadSim = parseLenientBoolFlag(obj, keys: ["simulated", "is_simulated", "demo", "is_demo"])
        let payloadReplay = parseLenientBoolFlag(obj, keys: ["replay", "is_replay"])
        return .success(.legacySync(LegacySyncPayload(
            source: source,
            focusedBot: focusedBot,
            focusedBotProvided: focusedBotProvided,
            engagedBots: engagedBots,
            entries: entries,
            isComplete: (obj["complete"] as? Bool) == true && (obj["bots"] as? [Any])?.count == entries.count,
            occurredAtMs: occurredAtMs,
            isSimulated: provenance.isSimulated || isSim || payloadSim || provenance.isReplay || isReplay || payloadReplay,
            droppedSensitiveFieldCount: droppedCount,
            provenance: provenance
        )))
    }

    private static func decodeLegacyAgentStatus(
        _ obj: [String: Any],
        provenance: EventProvenance,
        nowMs: Int64?
    ) -> Result<DecodedStagePayload, EventDecodeError> {
        let droppedSensitiveCount = countSensitiveKeys(in: obj, maxDepth: maxJSONDepth)
        let (source, rawSourceTag, sourceIsSim, sourceIsReplay) = resolveLegacySource(obj)

        let rawBot = strictString(obj["bot"])
        let normalizedBot = BotIdNormalizer.normalize(rawBot)

        let harness: HarnessID
        if let rawHarness = strictString(obj["harness"]) {
            harness = normalizeLegacyHarnessAlias(rawHarness) ?? .external
        } else if source == .orca {
            harness = .orca
        } else if let botAlias = normalizeLegacyHarnessAlias(rawBot) {
            harness = botAlias
        } else {
            harness = .external
        }

        guard let state = AgentEventState(fuzzy: strictString(obj["state"])) else {
            return .failure(.invalidFieldValue("state"))
        }

        let rawActivity = strictString(obj["activity"])
        let rawTool = strictString(obj["tool"] ?? obj["tool_name"] ?? obj["toolName"])
        let activity = BotActivityKind(fuzzy: rawActivity) ?? BotActivityKind.classify(toolName: rawTool)

        // Extract only basename from legacy `cwd` (immediately discard directory prefix); prefer explicit `cwd_basename` if valid.
        let explicitBasename = BasenameSanitizer.sanitizeBasename(strictString(obj["cwd_basename"]))
        let extractedCwdBasename = BasenameSanitizer.extractLegacyBasename(fromCwd: strictString(obj["cwd"]))
        let cwdBasename = explicitBasename ?? extractedCwdBasename

        let (hostBundle, hostPid, hostStartedAt) = resolveLegacyHostIdentity(in: obj)

        let sessionId = sanitizeLegacySessionId(
            strictString(
                obj["session_id"] ?? obj["sessionId"]
                    ?? obj["conversation_id"] ?? obj["conversationId"]
                    ?? obj["thread_id"] ?? obj["threadId"]
            )
        )

        let turnId = sanitizeOptionalLegacyIdentifier(
            strictString(
                obj["turn_id"] ?? obj["turnId"]
                    ?? obj["invocation_id"] ?? obj["invocationId"]
            ),
            maxLength: StageProtocol.maxIdentifierLength,
            disallowSlashesAndSpaces: false
        )

        let connectionId: String? = {
            guard let raw = strictString(obj["connection_id"] ?? obj["connectionId"]) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= StageProtocol.maxIdentifierLength,
                  !BasenameSanitizer.containsUnsafeControl(trimmed),
                  !trimmed.contains("/"),
                  !trimmed.contains("\\"),
                  !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
                return nil
            }
            return trimmed
        }()

        let callId = sanitizeOptionalLegacyIdentifier(
            strictString(obj["call_id"] ?? obj["callId"]),
            maxLength: StageProtocol.maxIdentifierLength,
            disallowSlashesAndSpaces: false
        )

        let rawParent = sanitizeOptionalLegacyIdentifier(
            strictString(obj["parent_session_id"] ?? obj["parentSessionId"]),
            maxLength: StageProtocol.maxIdentifierLength,
            disallowSlashesAndSpaces: true
        )
        let parentSessionId = (rawParent != nil && rawParent != sessionId) ? rawParent : nil

        let seq: UInt64? = {
            if let v = strictInt64(obj["seq"]), v >= 0, UInt64(v) <= StageProtocol.maxSafeJSONInteger {
                return UInt64(v)
            }
            return nil
        }()

        let toolCount: Int? = {
            if let v = strictInt64(obj["tool_count"] ?? obj["toolCount"]), v >= 0, v <= Int64(Int.max) {
                return Int(v)
            }
            return nil
        }()

        let bigTask = JSONTypeHelper.bool(obj["big_task"] ?? obj["bigTask"])

        let summary: String? = BubbleLineSanitizer.sanitize(
            strictString(obj["summary"] ?? obj["line"]),
            maxLength: BubbleLineSanitizer.defaultMaxLength
        )

        let displayName = BasenameSanitizer.sanitizeDisplayName(
            strictString(obj["display_name"] ?? obj["displayName"])
        )

        let outcome = normalizeLegacyOutcome(strictString(obj["outcome"]))

        let (occurredAtMs, hadExplicitTimestamp) = resolveLegacyTimestampMs(obj, fallbackNowMs: nowMs ?? currentWallMs())

        let rawEventId = strictString(obj["event_id"] ?? obj["eventId"])
        let explicitEventId = sanitizeOptionalLegacyIdentifier(
            rawEventId,
            maxLength: StageProtocol.maxEventIdLength,
            disallowSlashesAndSpaces: false
        )

        let sessionKey: SessionKey = {
            if let sessionId {
                return SessionKey(harness: harness, sessionId: sessionId, botNamespace: normalizedBot)
            }
            return SessionKey.anonymous(
                harness: harness,
                connectionId: connectionId,
                hostPid: hostPid,
                hostStartedAtMs: hostStartedAt,
                botNamespace: normalizedBot
            )
        }()

        let fingerprint = DecodedAgentStatus.computeFingerprint(
            harness: harness,
            sessionKey: sessionKey,
            state: state,
            activity: activity,
            cwdBasename: cwdBasename,
            turnId: turnId,
            seq: seq,
            outcome: outcome,
            toolCount: toolCount,
            bigTask: bigTask,
            callId: callId,
            parentSessionId: parentSessionId
        )

        let resolvedEventId = explicitEventId ?? "fp:\(fingerprint.prefix(24))"
        let event = Event(
            v: StageProtocol.eventVersion,
            type: .agentStatus,
            source: source,
            harness: harness,
            eventId: resolvedEventId,
            occurredAtMs: occurredAtMs,
            state: state,
            sessionId: sessionId,
            turnId: turnId,
            seq: seq,
            activity: activity,
            cwdBasename: cwdBasename,
            hostBundle: hostBundle,
            hostPid: hostPid,
            hostStartedAt: hostStartedAt,
            connectionId: connectionId,
            callId: callId,
            parentSessionId: parentSessionId,
            bot: normalizedBot,
            displayName: displayName,
            outcome: outcome,
            toolCount: toolCount,
            bigTask: bigTask,
            summary: summary
        )

        let payloadSim = parseLenientBoolFlag(obj, keys: ["simulated", "is_simulated", "demo", "is_demo"])
        let payloadReplay = parseLenientBoolFlag(obj, keys: ["replay", "is_replay"])
        let isSimulated = provenance.isSimulated || sourceIsSim || payloadSim
        let isReplay = provenance.isReplay || sourceIsReplay || payloadReplay
        let tagIsManual = rawSourceTag.map { manualOrSyntheticSources.contains($0) } ?? true
        let isManualOrSynthetic = tagIsManual || isSimulated || isReplay || (provenance.transport == .manualCLI)
        let hasReliableInstance = (sessionId != nil)
            || (connectionId != nil)
            || (hostPid != nil && hostStartedAt != nil)

        return .success(.agentStatus(DecodedAgentStatus(
            event: event,
            protocolVersion: .v1,
            hadExplicitEventId: explicitEventId != nil,
            hadExplicitOccurredAtMs: hadExplicitTimestamp,
            hadExplicitSessionId: sessionId != nil,
            fingerprint: fingerprint,
            rawSourceTag: rawSourceTag,
            isManualOrSynthetic: isManualOrSynthetic,
            isSimulated: isSimulated,
            isReplay: isReplay,
            hasReliableInstanceIdentity: hasReliableInstance,
            droppedSensitiveFieldCount: droppedSensitiveCount,
            normalizedBotSlug: normalizedBot,
            hasParentAttribution: parentSessionId != nil,
            provenance: provenance
        )))
    }

    // MARK: - Helpers

    private static func resolveLegacySource(_ obj: [String: Any]) -> (source: EventSource, rawTag: String?, isSimulated: Bool, isReplay: Bool) {
        let raw = strictString(obj["source"] ?? obj["origin"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let raw, !raw.isEmpty else {
            return (.hook, nil, false, false)
        }
        let sanitized = String(raw.filter { !$0.unicodeScalars.contains(where: BasenameSanitizer.isUnsafeControlScalar) }.prefix(48))
        switch raw {
        case "orca", "orca-plugin", "orca_plugin":
            return (.orca, sanitized, false, false)
        case "replay":
            return (.hook, sanitized, false, true)
        default:
            let isSim = simulatedSourceTags.contains(raw)
            let isKnownHook = knownHookSourceTags.contains(raw)
            let tag = isKnownHook ? sanitized : sanitized
            return (.hook, tag, isSim, false)
        }
    }

    private static func resolveLegacyTimestampMs(_ obj: [String: Any], fallbackNowMs: Int64) -> (Int64, Bool) {
        if let parsed = resolveLegacyOptionalTimestampMs(obj) {
            return (parsed, true)
        }
        return (max(1, fallbackNowMs), false)
    }

    private static func resolveLegacyOptionalTimestampMs(_ obj: [String: Any]) -> Int64? {
        if let ms = strictInt64(obj["occurred_at_ms"]), ms > 0 {
            return ms
        }
        if let ts = numericTimestampToMs(obj["timestamp"]) {
            return ts
        }
        if let askTs = numericTimestampToMs(obj["async_ask_ts"] ?? obj["asyncAskTs"]) {
            return askTs
        }
        return nil
    }

    private static func numericTimestampToMs(_ raw: Any?) -> Int64? {
        guard let d = JSONTypeHelper.double(raw), d > 0 else { return nil }
        // Values below 10^10 are Unix epoch seconds (e.g. worker.ts sends Date.now() / 1000).
        let ms = d < 10_000_000_000.0 ? (d * 1000.0) : d
        guard ms.isFinite, ms > 0, ms <= Double(StageProtocol.maxSafeJSONInteger) else {
            return nil
        }
        return Int64(ms.rounded())
    }

    private static func normalizeLegacyOutcome(_ raw: String?) -> EventOutcome? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "success", "ok", "completed", "complete", "succeeded":
            return .success
        case "failure", "fail", "failed", "error":
            return .failure
        case "cancellation", "cancel", "canceled", "cancelled", "aborted":
            return .cancellation
        default:
            return nil
        }
    }

    /// Distinguishes legitimate legacy bundle-only hints (process identity omitted or explicitly null on all aliases)
    /// from events that explicitly provide invalid, out-of-range, wrong-typed, conflicting, or half-paired process identity.
    /// Any invalid/conflicting/partial host metadata strips all host fields `(nil, nil, nil)` so a scrubbed bundle never remains trusted.
    private static func resolveLegacyHostIdentity(
        in obj: [String: Any]
    ) -> (hostBundle: String?, hostPid: Int32?, hostStartedAt: Int64?) {
        let bundleAliases = ["host_bundle", "hostApp", "host_app"]
        let pidAliases = ["host_pid", "hostPid"]
        let startAliases = ["host_started_at", "hostStartedAt"]

        // 1. Parse bundle aliases (detecting wrong types, invalid IDs, null-vs-value conflicts, and disagreeing bundles).
        var bundleSawNull = false
        var resolvedBundle: String? = nil
        for key in bundleAliases {
            guard let raw = obj[key] else { continue }
            if raw is NSNull {
                bundleSawNull = true
                continue
            }
            guard let str = strictString(raw), isLikelyBundleId(str) else {
                return (nil, nil, nil)
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = resolvedBundle, existing.lowercased() != trimmed.lowercased() {
                return (nil, nil, nil)
            }
            if resolvedBundle == nil {
                resolvedBundle = trimmed
            }
        }
        if bundleSawNull && resolvedBundle != nil {
            return (nil, nil, nil)
        }

        // 2. Parse PID aliases strictly (positive Int32 integer only; reject -1, 0, >Int32.max, float/bool/string, conflicts).
        var pidSawNull = false
        var resolvedPid: Int32? = nil
        for key in pidAliases {
            guard let raw = obj[key] else { continue }
            if raw is NSNull {
                pidSawNull = true
                continue
            }
            guard let v = strictInt64(raw), v > 0, v <= Int64(Int32.max) else {
                return (nil, nil, nil)
            }
            let pid = Int32(v)
            if let existing = resolvedPid, existing != pid {
                return (nil, nil, nil)
            }
            resolvedPid = pid
        }
        if pidSawNull && resolvedPid != nil {
            return (nil, nil, nil)
        }

        // 3. Parse start-time aliases strictly (positive safe epoch ms integer only; reject -1, 0, >2^53-1, float/bool/string, conflicts).
        var startSawNull = false
        var resolvedStart: Int64? = nil
        for key in startAliases {
            guard let raw = obj[key] else { continue }
            if raw is NSNull {
                startSawNull = true
                continue
            }
            guard let v = strictInt64(raw), v > 0, UInt64(v) <= StageProtocol.maxSafeJSONInteger else {
                return (nil, nil, nil)
            }
            if let existing = resolvedStart, existing != v {
                return (nil, nil, nil)
            }
            resolvedStart = v
        }
        if startSawNull && resolvedStart != nil {
            return (nil, nil, nil)
        }

        // 4. Reject partial pairing or process identity without a valid reverse-DNS bundle.
        if (resolvedPid != nil) != (resolvedStart != nil) {
            return (nil, nil, nil)
        }
        if let resolvedPid, let resolvedStart {
            guard let resolvedBundle else {
                return (nil, nil, nil)
            }
            return (resolvedBundle, resolvedPid, resolvedStart)
        }

        // 5. Neither PID nor start-time was provided (absent or consistently null): allow valid pure bundle hint.
        return (resolvedBundle, nil, nil)
    }

    private static func isLikelyBundleId(_ raw: String) -> Bool {
        WindowTrackerCore.validateReverseDNSBundleId(raw) != nil
    }

    private static func sanitizeLegacySessionId(_ raw: String?) -> String? {
        guard let cleaned = sanitizeOptionalLegacyIdentifier(
            raw,
            maxLength: StageProtocol.maxIdentifierLength,
            disallowSlashesAndSpaces: true
        ) else {
            return nil
        }
        if cleaned.lowercased() == "default" {
            return nil
        }
        return cleaned
    }

    private static func sanitizeOptionalLegacyIdentifier(
        _ raw: String?,
        maxLength: Int,
        disallowSlashesAndSpaces: Bool
    ) -> String? {
        guard let raw, maxLength > 0 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(min(trimmed.count, maxLength))
        for scalar in trimmed.unicodeScalars {
            if BasenameSanitizer.isUnsafeControlScalar(scalar) {
                continue
            }
            if disallowSlashesAndSpaces && (scalar == "/" || scalar == "\\" || scalar.properties.isWhitespace) {
                continue
            }
            out.unicodeScalars.append(scalar)
            if out.count >= maxLength {
                break
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func parseOptionalStrictIdentifier(
        _ obj: [String: Any],
        key: String,
        maxLength: Int,
        disallowSlashesAndSpaces: Bool
    ) -> Result<String?, EventDecodeError> {
        guard let raw = obj[key], !(raw is NSNull) else {
            return .success(nil)
        }
        guard let str = strictString(raw) else {
            return .failure(.invalidFieldType(key))
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxLength,
              !BasenameSanitizer.containsUnsafeControl(trimmed) else {
            return .failure(.invalidFieldValue(key))
        }
        if disallowSlashesAndSpaces {
            if trimmed.contains("/") || trimmed.contains("\\") || trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) {
                return .failure(.invalidFieldValue(key))
            }
        }
        return .success(trimmed)
    }

    private static func parseOptionalDowngradeFlag(
        _ obj: [String: Any],
        keys: [String]
    ) -> Result<Bool, EventDecodeError> {
        var result = false
        for key in keys {
            guard let raw = obj[key], !(raw is NSNull) else { continue }
            guard let b = JSONTypeHelper.bool(raw) else {
                return .failure(.invalidFieldType(key))
            }
            result = result || b
        }
        return .success(result)
    }

    private static func parseLenientBoolFlag(_ obj: [String: Any], keys: [String]) -> Bool {
        for key in keys {
            if JSONTypeHelper.bool(obj[key]) == true {
                return true
            }
        }
        return false
    }

    private static func strictString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        return str
    }

    private static func strictInt64(_ value: Any?) -> Int64? {
        guard let value,
              !JSONTypeHelper.isCFBoolean(value),
              let num = value as? NSNumber else {
            return nil
        }
        if CFNumberIsFloatType(num) {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite, d >= Double(Int64.min), d < Double(Int64.max) else {
            return nil
        }
        return num.int64Value
    }

    private static func findForbiddenKey(
        in value: Any,
        matchSet: Set<String>,
        maxDepth: Int,
        depth: Int = 0
    ) -> String? {
        guard depth <= maxDepth else { return nil }
        if let dict = value as? [String: Any] {
            for key in dict.keys.sorted() {
                if matchSet.contains(key.lowercased()) {
                    return key
                }
                if let child = dict[key],
                   let nested = findForbiddenKey(in: child, matchSet: matchSet, maxDepth: maxDepth, depth: depth + 1) {
                    return nested
                }
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                if let nested = findForbiddenKey(in: item, matchSet: matchSet, maxDepth: maxDepth, depth: depth + 1) {
                    return nested
                }
            }
        }
        return nil
    }

    private static func countSensitiveKeys(in value: Any, maxDepth: Int, depth: Int = 0) -> Int {
        guard depth <= maxDepth else { return 0 }
        var count = 0
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                if sensitiveKeysLower.contains(key.lowercased()) {
                    count += 1
                }
                count += countSensitiveKeys(in: child, maxDepth: maxDepth, depth: depth + 1)
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                count += countSensitiveKeys(in: item, maxDepth: maxDepth, depth: depth + 1)
            }
        }
        return count
    }

    private static func sanitizeErrorKey(_ raw: String) -> String {
        let asciiSafe = raw.unicodeScalars.compactMap { scalar -> Character? in
            let v = scalar.value
            if (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x5F || v == 0x2D || v == 0x2E {
                return Character(scalar)
            }
            return nil
        }
        if asciiSafe.isEmpty {
            return "invalid_key"
        }
        return String(asciiSafe.prefix(32))
    }

    /// Iterative UTF-8 JSON scanner that detects duplicate keys inside any object (bounded by `maxDepth`).
    private static func findDuplicateJSONKey(in data: Data, maxDepth: Int) -> String? {
        enum ContainerKind {
            case object(seen: Set<String>, expectingKey: Bool)
            case array
        }
        var stack: [ContainerKind] = []
        let bytes = Array(data)
        var i = 0
        let count = bytes.count

        func skipWhitespace() {
            while i < count {
                switch bytes[i] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    i += 1
                default:
                    return
                }
            }
        }

        func readJSONString() -> String? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            let start = i
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x5C { // '\'
                    i += 2
                    continue
                }
                if b == 0x22 { // '"'
                    i += 1
                    let slice = Data(bytes[start..<i])
                    if let decoded = try? JSONSerialization.jsonObject(with: slice, options: [.fragmentsAllowed]) as? String {
                        return decoded
                    }
                    return String(decoding: bytes[(start + 1)..<(i - 1)], as: UTF8.self)
                }
                i += 1
            }
            return nil
        }

        while i < count {
            skipWhitespace()
            guard i < count else { break }
            let b = bytes[i]
            switch b {
            case 0x7B: // '{'
                if stack.count >= maxDepth { return nil }
                if case .object(let seen, _) = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: false)
                }
                stack.append(.object(seen: [], expectingKey: true))
                i += 1
            case 0x5B: // '['
                if stack.count >= maxDepth { return nil }
                if case .object(let seen, _) = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: false)
                }
                stack.append(.array)
                i += 1
            case 0x7D, 0x5D: // '}' or ']'
                if !stack.isEmpty {
                    stack.removeLast()
                }
                i += 1
            case 0x2C: // ','
                if case .object(let seen, _) = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: true)
                }
                i += 1
            case 0x3A: // ':'
                if case .object(let seen, _) = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: false)
                }
                i += 1
            case 0x22: // '"'
                guard let str = readJSONString() else { return nil }
                if case .object(var seen, let expectingKey) = stack.last, expectingKey {
                    if seen.contains(str) {
                        return str
                    }
                    seen.insert(str)
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: false)
                }
            default:
                i += 1
            }
        }
        return nil
    }

    private static func currentWallMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }
}
