import Foundation
import os

// MARK: - Interaction Event & Audit Diagnostics (Zero-Body, Zero-Credentials)

/// Protocol-agnostic cross-bot interaction emitted by any adapter (Orca Inbox CLI today,
/// Paseo / OpenBot Bridge in the future). Never carries message `body` or credentials.
public struct InteractionEvent: Equatable, Sendable {
    public let eventId: String
    public let fromBot: String
    public let toBot: String
    public let kind: BotInteractionKind
    public let summary: String
    public let source: String
    public let durationSec: Double
    public let occurredAt: String

    static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    public var occurredAtMs: Int64? {
        Self.parseDate(occurredAt).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    public init(
        eventId: String,
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind,
        summary: String,
        source: String,
        durationSec: Double = 6.0,
        occurredAt: String = InteractionAuditEntry.formatTimestamp(Date())
    ) {
        self.eventId = eventId
        self.fromBot = fromBot
        self.toBot = toBot
        self.kind = kind
        self.summary = StageInteraction.sanitizeSummary(summary, maxLength: StageInteraction.maxSummaryLength)
        self.source = source
        self.durationSec = durationSec
        self.occurredAt = occurredAt
    }
}

public enum InteractionAuditStatus: String, Codable, Equatable, Sendable {
    case accepted, deduped, dropped
}

/// Redacted diagnostic record returned by `GET /interactions` (zero `body`, zero tokens, zero paths).
public struct InteractionAuditEntry: Codable, Equatable, Sendable {
    public let eventId: String
    public let occurredAtMs: Int64?
    public let timestamp: String
    public let fromBot: String
    public let toBot: String
    public let kind: String
    public let summary: String
    public let source: String
    public let status: InteractionAuditStatus
    public let reason: String

    enum CodingKeys: String, CodingKey {
        case occurredAtMs = "occurred_at_ms"
        case eventId = "event_id", timestamp, fromBot = "from_bot", toBot = "to_bot"
        case kind, summary, source, status, reason
    }

    public init(
        eventId: String,
        timestamp: String,
        occurredAtMs: Int64? = nil,
        fromBot: String,
        toBot: String,
        kind: String,
        summary: String,
        source: String,
        status: InteractionAuditStatus,
        reason: String = ""
    ) {
        let accepted = status == .accepted
        self.eventId = accepted && Self.validID(eventId) ? eventId : ""
        self.timestamp = timestamp
        self.occurredAtMs = occurredAtMs ?? InteractionEvent.parseDate(timestamp).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        self.fromBot = accepted && Self.validID(fromBot) ? fromBot : ""
        self.toBot = accepted && Self.validID(toBot) ? toBot : ""
        self.kind = accepted ? BotInteractionKind(fuzzy: kind)?.rawValue ?? "" : ""
        self.summary = accepted ? InteractionSummarySanitizer.sanitize(summary) : ""
        self.source = accepted && Self.validID(source, limit: 48) ? source : ""
        self.status = status
        self.reason = reason
    }

    static func validID(_ id: String, limit: Int = 128) -> Bool {
        (1...limit).contains(id.utf8.count) &&
            id.range(of: #"\A[A-Za-z0-9_.:-]+\z"#, options: .regularExpression) != nil
    }

    public func jsonObject() -> [String: Any] {
        var result: [String: Any] = [
            "event_id": eventId, "timestamp": timestamp, "from_bot": fromBot, "to_bot": toBot,
            "kind": kind, "summary": summary, "source": source, "status": status.rawValue, "reason": reason
        ]
        result["occurred_at_ms"] = occurredAtMs
        return result
    }

    public static func formatTimestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f.string(from: date)
    }
}

/// Redacts secrets, tokens, filesystem paths, and control/bidi characters from short `subject` summaries.
public enum InteractionSummarySanitizer {
    public static let defaultMaxLength = 60
    private static let secretAssignRE = try? NSRegularExpression(
        pattern: #"\b[a-z0-9_]*(?:token|api[ _-]?key|secret|password|passwd|auth(?:orization)?|cookie|bearer)[a-z0-9_]*\s*[:=]\s*(?:"[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let secretValRE = try? NSRegularExpression(
        pattern: #"(?i)(?:-----BEGIN [A-Z0-9 ]+-----|\bBearer\s+(?!(?:authentication|auth|token|tokens|scheme)\b(?![-._~+/=]))[A-Za-z0-9._~+/=-]+|\bBasic\s+[A-Za-z0-9+/]{8,}={0,2}(?=\s|$)|\bAIza[0-9A-Za-z_-]{35}\b|\b(?:sk|pk|ghp|gho|ghu|ghs|ghr|xox[baprs]|glpat)[-_][A-Za-z0-9_-]{12,}|\bAKIA[0-9A-Z]{16}\b|\b[A-Fa-f0-9]{32,}\b|\b[A-Za-z0-9+/=_-]{40,}\b)"#
    )
    private static let pathRE = try? NSRegularExpression(
        pattern: #"(?:(?:^|(?<=[\s=:"'(\[]))~\/[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))[A-Za-z]:\\[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))\/(?:Users|home|private|var|tmp|opt|etc|Volumes)\/[^\s"'`,;)]+|(?:^|(?<=[\s=:"'(\[]))\/[A-Za-z0-9._-]+(?:\/[A-Za-z0-9._-]+)+)"#
    )
    private static let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":;,.!?()[]{}\"'`-_\\/"))

    public static func sanitize(_ raw: String?, maxLength: Int = defaultMaxLength) -> String {
        guard let raw, maxLength > 0 else { return "" }
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            let v = s.value
            if v == 0x0A || v == 0x0D || v == 0x09 { scalars.append(Unicode.Scalar(0x20)!) }
            else if v < 0x20 || (v >= 0x7F && v <= 0x9F) || v == 0x061C || v == 0x200E || v == 0x200F
                || (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) || v == 0xFEFF { continue }
            else { scalars.append(s) }
        }
        var text = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return "" }
        let range = NSRange(text.startIndex..., in: text)
        guard secretAssignRE?.firstMatch(in: text, range: range) == nil,
              secretValRE?.firstMatch(in: text, range: range) == nil else { return "" }
        if let pathRE {
            text = pathRE.stringByReplacingMatches(in: text, range: range, withTemplate: "[path]")
        }
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let remaining = text.replacingOccurrences(of: "[redacted]", with: "")
            .replacingOccurrences(of: "[path]", with: "")
            .trimmingCharacters(in: trimSet)
        guard !remaining.isEmpty else { return "" }
        guard text.count > maxLength else { return text }
        return maxLength == 1 ? "…" : String(text.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Thread-safe bounded ring buffer (default 50 entries) powering `GET /interactions` + structured `os.Logger`.
public final class InteractionAuditBuffer: @unchecked Sendable {
    public static let defaultCapacity = 50
    private static let logger = Logger(subsystem: "com.local.orca-pet-stage", category: "interactions")

    private let lock = NSLock()
    private let capacity: Int
    private let emitOSLog: Bool
    private var entries: [InteractionAuditEntry] = []

    public init(capacity: Int = defaultCapacity, emitOSLog: Bool = true) {
        self.capacity = max(1, capacity)
        self.emitOSLog = emitOSLog
        entries.reserveCapacity(self.capacity)
    }

    public func record(_ entry: InteractionAuditEntry) {
        lock.lock()
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        lock.unlock()

        if emitOSLog {
            Self.logger.info("\(Self.logLine(entry), privacy: .public)")
        }
    }

    static func logLine(_ entry: InteractionAuditEntry) -> String {
        let reason = entry.reason.isEmpty ? "-" : entry.reason
        return "interaction status=\(entry.status.rawValue) source=\(entry.source) event_id=\(entry.eventId) from=\(entry.fromBot) to=\(entry.toBot) kind=\(entry.kind) reason=\(reason)"
    }

    public func snapshot() -> [InteractionAuditEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.reversed()
    }

    public func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

// MARK: - Official Orca CLI Runner

public enum OrcaCLIResult: Equatable, Sendable {
    case success(Data), executableMissing, timeout, failed(exitCode: Int32)
}

public protocol OrcaCLIRunning: AnyObject, Sendable {
    func resolveExecutablePath() -> String?
    func runJSON(executablePath: String, arguments: [String], timeoutSec: TimeInterval) -> OrcaCLIResult
}

/// Read bounded stdout in memory. Never forward CLI stderr or log raw output.
public final class SystemOrcaCLIRunner: OrcaCLIRunning, @unchecked Sendable {
    public static let maxOutputBytes = 2 * 1024 * 1024
    private static let fallbackPaths = [
        "/Applications/Orca.app/Contents/Resources/bin/orca",
        "/opt/homebrew/bin/orca",
        "/usr/local/bin/orca"
    ]

    private let environment: [String: String]
    private let homeDirectory: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
    }

    public func resolveExecutablePath() -> String? {
        let fm = FileManager.default
        if let override = environment["ORCA_PET_STAGE_ORCA_CLI"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return fm.isExecutableFile(atPath: override) ? override : nil
        }
        let pathCandidates = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/orca" }
        let localBin = homeDirectory.appendingPathComponent(".local/bin/orca").path
        return (pathCandidates + Self.fallbackPaths + [localBin]).first { fm.isExecutableFile(atPath: $0) }
    }

    public func runJSON(executablePath: String, arguments: [String], timeoutSec: TimeInterval) -> OrcaCLIResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return .executableMissing }
        let output = pipe.fileHandleForReading
        defer { try? output.close() }
        func stop(_ result: OrcaCLIResult) -> OrcaCLIResult {
            if process.isRunning {
                process.terminate()
                if done.wait(timeout: .now() + 0.3) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = done.wait(timeout: .now() + 0.5)
                }
            }
            return result
        }

        // Drain while the child runs. A single deadline also bounds a pipe held by a descendant.
        let deadline = DispatchTime.now() + max(0.2, timeoutSec)
        var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 16384)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return stop(.timeout) }
            let ms = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let ready = poll(&descriptor, 1, Int32(clamping: ms))
            if ready == 0 { return stop(.timeout) }
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return stop(.failed(exitCode: -1)) }
            let count = read(descriptor.fd, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, data.count + count <= Self.maxOutputBytes else { return stop(.failed(exitCode: -1)) }
            if count == 0 { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        guard done.wait(timeout: deadline) == .success else { return stop(.timeout) }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            return .failed(exitCode: process.terminationStatus)
        }
        return .success(data)
    }
}

// MARK: - Concise CLI metadata
// stdout transiently contains up to 200 preview characters per message. No DTO declares
// body. Discard it at decode and opt into metadata-only output when Orca provides it.

private struct OrcaEnvelope<T: Decodable>: Decodable { let ok: Bool; let result: T? }
private struct OrcaInboxPayload: Decodable {
    let messages: [OrcaInboxMessageMetadata]

    // A malformed row must not poison its neighbours. Envelope failures still retry the poll.
    private enum CodingKeys: String, CodingKey { case messages }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var rows = try container.nestedUnkeyedContainer(forKey: .messages)
        var result: [OrcaInboxMessageMetadata] = []
        while !rows.isAtEnd {
            let row = try rows.superDecoder()
            if let metadata = try? OrcaInboxMessageMetadata(from: row) { result.append(metadata) }
        }
        messages = result
    }
}
private struct OrcaBotListPayload: Decodable { let bots: [BotItem]; struct BotItem: Decodable { let name: String } }
private struct OrcaBotChatsPayload: Decodable { let chats: [ChatItem]; struct ChatItem: Decodable { let id: String } }
private struct OrcaRunListPayload: Decodable {
    let runs: [RunItem]
    struct RunItem: Decodable {
        let id: String
        let coordinatorHandle: String?
        enum CodingKeys: String, CodingKey { case id, coordinatorHandle = "coordinator_handle" }
    }
}
private struct OrcaWorkerListPayload: Decodable {
    let workers: [WorkerItem]
    struct WorkerItem: Decodable {
        let dispatchId: String?, agentTerminalHandle: String?, terminal: String?, runId: String?, coordinatedFrom: String?
        let projection: Projection?
        struct Projection: Decodable {
            let parent: Parent?
            struct Parent: Decodable { let id: String?; let dispatchId: String? }
        }
    }
}

public struct OrcaInboxMessageMetadata: Decodable, Equatable, Sendable {
    public let id: String?
    public let sequence: Int64?
    public let type: String?
    public let fromHandle: String?
    public let toHandle: String?
    public let subject: String?
    fileprivate let replyRequestID: String?
    public let runId: String?
    public let occurredAt: String?
    public let occurredAtMs: Int64?
    public let createdAt: String?
    public let deliveredAt: String?

    enum CodingKeys: String, CodingKey {
        case id, sequence, type, kind, subject, from, to, payload
        case fromHandle = "from_handle", toHandle = "to_handle"
        case occurredAt = "occurred_at", occurredAtMs = "occurred_at_ms"
        case runId = "run_id", createdAt = "created_at", deliveredAt = "delivered_at"
    }

    private enum PayloadKey: String, CodingKey { case runId = "run_id", requestId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? { try? c.decode(String.self, forKey: key) }
        let ids = try? c.nestedContainer(keyedBy: PayloadKey.self, forKey: .payload)
        sequence = try c.decodeIfPresent(Int64.self, forKey: .sequence)
        id = string(.id)
        let wireType = string(.type)
        type = wireType == "status" ? wireType : string(.kind) ?? wireType
        fromHandle = string(.from) ?? string(.fromHandle)
        toHandle = string(.to) ?? string(.toHandle)
        let requestID = try? ids?.decode(String.self, forKey: .requestId)
        replyRequestID = wireType == "status" && requestID?.nonEmptyTrimmed != nil ? requestID : nil
        subject = type == "status" ? nil : string(.subject)
        runId = string(.runId) ?? (try? ids?.decode(String.self, forKey: .runId))
        occurredAt = string(.occurredAt)
        occurredAtMs = try? c.decode(Int64.self, forKey: .occurredAtMs)
        createdAt = string(.createdAt)
        deliveredAt = string(.deliveredAt)
    }
}

// MARK: - Cursor Store

public struct OrcaInboxCursorState: Codable, Equatable, Sendable {
    public var initialized: Bool
    public var lastSequence: Int64
    public init(initialized: Bool = false, lastSequence: Int64 = 0) {
        self.initialized = initialized
        self.lastSequence = lastSequence
    }
}

/// Optional JSON cursor store (`~/.local/share/orca-pet-stage/inbox-cursor.json`); stores sequence only.
public final class OrcaInboxCursorStore: @unchecked Sendable {
    public let fileURL: URL?

    public static func defaultURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory.appendingPathComponent(".local/share/orca-pet-stage/inbox-cursor.json")
    }

    public init(fileURL: URL?) { self.fileURL = fileURL }

    public func load() -> OrcaInboxCursorState {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(OrcaInboxCursorState.self, from: data) else {
            return OrcaInboxCursorState()
        }
        return state
    }

    public func save(_ state: OrcaInboxCursorState) {
        guard let fileURL, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic])
    }
}

// MARK: - Orca Inbox JSON Cursor Adapter

public enum OrcaInboxPollOutcome: Equatable, Sendable {
    case initializedCursor(lastSequence: Int64)
    case processed(emitted: [InteractionEvent], lastSequence: Int64)
    case skippedInFlight, skippedBackoff, skippedMissingCLI
    case failed(reason: String)
}

/// Single-flight adapter for concise Orca CLI JSON.
/// Zero private DB access, zero `body` decoding, silent backoff when `orca` is absent.
public final class OrcaInboxAdapter: @unchecked Sendable {
    public static let sourceLabel = "orca-inbox"
    public static let defaultPollIntervalSec: TimeInterval = 2.0
    private static let maxResolutionDepth = 8
    private static let logger = Logger(subsystem: "com.local.orca-pet-stage", category: "orca-inbox")

    public let pollIntervalSec: TimeInterval
    private let inboxLimit: Int
    private let cliTimeoutSec: TimeInterval
    private let botRefreshCooldownSec: TimeInterval
    private let workerRefreshCooldownSec: TimeInterval
    private let maxBackoffSec: TimeInterval
    private let missingCLIBackoffSec: TimeInterval
    private let maxSeenEventIds: Int

    private let cliRunner: OrcaCLIRunning
    private let cursorStore: OrcaInboxCursorStore
    private let auditBuffer: InteractionAuditBuffer
    private let nowProvider: () -> TimeInterval
    private let deliver: (InteractionEvent) -> Bool
    // Accessed only inside the single-flight poll.
    private var mappingUnavailable = false
    private var refreshedWorkersThisPoll = false
    private var refreshedBotsThisPoll = false
    private struct Pending {
        let row: OrcaInboxMessageMetadata
        let occurred: TimeInterval
        var expires: TimeInterval { occurred + 6 }

        init(row: OrcaInboxMessageMetadata, firstSeen: TimeInterval) {
            self.row = row
            let timestamp = row.occurredAt ?? row.createdAt ?? row.deliveredAt
            let reported = row.occurredAtMs.map { Double($0) / 1000 }
                ?? timestamp.flatMap { InteractionEvent.parseDate($0)?.timeIntervalSince1970 }
            occurred = min(reported ?? firstSeen, firstSeen)
        }
    }
    // Concise rows have no monotonic cursor or timestamp. Baseline each process
    // on its first successful poll, even when an older sequence cursor exists.
    private var conciseIDs: [String]?
    private var retryWindow: [Pending] = []

    private let lock = NSLock()
    private var cursor: OrcaInboxCursorState
    private var isPolling = false
    private var consecutiveFailures = 0
    private var nextAllowedPollAt: TimeInterval = -.greatestFiniteMagnitude
    private var missingCLILogged = false

    private var sessionToBotSlug: [String: String] = [:]
    private var botNameSet = Set<String>()
    private var lastBotRefreshAt: TimeInterval = -.greatestFiniteMagnitude
    private var workerByTerminal: [String: WorkerLink] = [:]
    private var workerByDispatchId: [String: WorkerLink] = [:]
    private var runCoordinatorById: [String: String] = [:]
    private var lastWorkerRefreshAt: TimeInterval = -.greatestFiniteMagnitude
    private var seenEventIds = Set<String>()
    private var seenEventOrder: [String] = []
    // Concise run-list may omit coordinator_handle. Keep only delivered endpoints,
    // bounded by the seen-ID window and a ten-minute lifetime.
    private var recentRequests: [String: (sender: String, recipient: String, expires: TimeInterval)] = [:]

    private struct WorkerLink { let runId: String?; let coordinatorHandle: String? }

    public init(
        cliRunner: OrcaCLIRunning = SystemOrcaCLIRunner(),
        cursorStore: OrcaInboxCursorStore = OrcaInboxCursorStore(fileURL: OrcaInboxCursorStore.defaultURL()),
        auditBuffer: InteractionAuditBuffer = InteractionAuditBuffer(),
        pollIntervalSec: TimeInterval = defaultPollIntervalSec,
        inboxLimit: Int = 100,
        cliTimeoutSec: TimeInterval = 5.0,
        // A cache miss must be refreshable before a six-second interaction expires.
        botRefreshCooldownSec: TimeInterval = 2.0,
        workerRefreshCooldownSec: TimeInterval = 2.0,
        maxBackoffSec: TimeInterval = 60.0,
        missingCLIBackoffSec: TimeInterval = 30.0,
        maxSeenEventIds: Int = 512,
        nowProvider: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        deliver: ((InteractionEvent) -> Bool)? = nil,
        onInteraction: ((InteractionEvent) -> Void)? = nil
    ) {
        self.cliRunner = cliRunner
        self.cursorStore = cursorStore
        self.auditBuffer = auditBuffer
        self.pollIntervalSec = max(0.2, pollIntervalSec)
        self.inboxLimit = max(1, min(100, inboxLimit))
        self.cliTimeoutSec = max(0.2, cliTimeoutSec)
        self.botRefreshCooldownSec = max(0.0, botRefreshCooldownSec)
        self.workerRefreshCooldownSec = max(0.0, workerRefreshCooldownSec)
        self.maxBackoffSec = max(self.pollIntervalSec, maxBackoffSec)
        self.missingCLIBackoffSec = max(1.0, missingCLIBackoffSec)
        self.maxSeenEventIds = max(16, maxSeenEventIds)
        self.nowProvider = nowProvider
        self.deliver = deliver ?? { onInteraction?($0); return true }
        self.cursor = cursorStore.load()
    }

    public var currentCursor: OrcaInboxCursorState { lock.lock(); defer { lock.unlock() }; return cursor }

    @discardableResult
    public func pollOnce() -> OrcaInboxPollOutcome {
        let now = nowProvider()
        lock.lock()
        if isPolling { lock.unlock(); return .skippedInFlight }
        if now < nextAllowedPollAt { lock.unlock(); return .skippedBackoff }
        isPolling = true
        lock.unlock()
        defer { lock.lock(); isPolling = false; lock.unlock() }

        guard let exe = cliRunner.resolveExecutablePath() else { return markMissingCLI(now: now) }

        let messages: [OrcaInboxMessageMetadata]
        switch cliRunner.runJSON(executablePath: exe, arguments: ["orchestration", "inbox", "--limit", "\(inboxLimit)", "--json"], timeoutSec: cliTimeoutSec) {
        case .executableMissing: return markMissingCLI(now: now)
        case .timeout: return markFailure(now: now, reason: "cli_timeout")
        case .failed(let code): return markFailure(now: now, reason: "cli_exit_\(code)")
        case .success(let data):
            guard let payload = decodeEnvelope(OrcaInboxPayload.self, from: data) else {
                return markFailure(now: now, reason: "invalid_inbox_json")
            }
            messages = payload.messages
        }

        lock.lock()
        consecutiveFailures = 0
        nextAllowedPollAt = -.greatestFiniteMagnitude
        missingCLILogged = false
        let initialized = cursor.initialized
        var lastSeq = cursor.lastSequence
        lock.unlock()

        var known = Set(conciseIDs ?? [])
        var fresh: [OrcaInboxMessageMetadata] = []
        var added: [String] = []
        for row in messages where row.sequence == nil {
            guard let id = row.id, InteractionAuditEntry.validID(id), known.insert(id).inserted else { continue }
            added.append(id)
            if conciseIDs != nil { fresh.append(row) }
        }
        conciseIDs = Array(((conciseIDs ?? []) + added).suffix(max(inboxLimit, maxSeenEventIds)))

        if !initialized {
            let anchor = messages.compactMap(\.sequence).max() ?? 0
            saveCursor(OrcaInboxCursorState(initialized: true, lastSequence: anchor))
            Self.logger.info("inbox cursor initialized at sequence=\(anchor, privacy: .public)")
            return .initializedCursor(lastSequence: anchor)
        }

        // Advance the high-water mark independently of transient failures.
        let sequenced = messages.filter { ($0.sequence ?? lastSeq) > lastSeq }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
        let incoming = retryWindow + (sequenced + fresh).map { Pending(row: $0, firstSeen: now) }
        retryWindow.removeAll()
        refreshedWorkersThisPoll = false
        refreshedBotsThisPoll = false
        guard !incoming.isEmpty else { return .processed(emitted: [], lastSequence: lastSeq) }

        var emitted: [InteractionEvent] = []
        // The concise inbox can return a reply before its request in the same poll.
        recentRequests = recentRequests.filter { $0.value.expires > now }
        func isRunReply(_ item: Pending) -> Bool {
            item.row.replyRequestID != nil && item.row.toHandle?.hasPrefix("run:") == true
        }
        for pending in incoming.filter({ !isRunReply($0) }) + incoming.filter(isRunReply) {
            let msg = pending.row
            if let sequence = msg.sequence { lastSeq = max(lastSeq, sequence) }
            mappingUnavailable = false
            let current = nowProvider()
            func drop(_ reason: String) {
                auditBuffer.record(.init(eventId: "", timestamp: InteractionAuditEntry.formatTimestamp(Date(timeIntervalSince1970: current)),
                    fromBot: "", toBot: "", kind: "", summary: "", source: "", status: .dropped, reason: reason))
            }
            guard current < pending.expires else { drop("expired"); continue }
            if let event = evaluate(msg, executablePath: exe, now: current, occurred: pending.occurred) {
                guard nowProvider() < pending.expires else { drop("expired"); continue }
                if deliver(event) {
                    recordDelivered(event, now: current)
                    emitted.append(event)
                    auditBuffer.record(InteractionAuditEntry(eventId: event.eventId, timestamp: event.occurredAt,
                        fromBot: event.fromBot, toBot: event.toBot, kind: event.kind.rawValue,
                        summary: event.summary, source: event.source, status: .accepted))
                    continue
                }
            } else if !mappingUnavailable { continue }
            guard nowProvider() < pending.expires else { drop("expired"); continue }
            if retryWindow.count < inboxLimit { retryWindow.append(pending) }
            else { drop("retry_capacity") }
        }
        if !sequenced.isEmpty { saveCursor(OrcaInboxCursorState(initialized: true, lastSequence: lastSeq)) }
        return .processed(emitted: emitted, lastSequence: lastSeq)
    }

    private func evaluate(_ msg: OrcaInboxMessageMetadata, executablePath: String, now: TimeInterval, occurred: TimeInterval) -> InteractionEvent? {
        let id = msg.id ?? ""
        let rawType = msg.type?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        func audit(_ status: InteractionAuditStatus, reason: String) {
            auditBuffer.record(.init(eventId: "", timestamp: InteractionAuditEntry.formatTimestamp(Date(timeIntervalSince1970: now)),
                fromBot: "", toBot: "", kind: "", summary: "", source: "", status: status, reason: reason))
        }

        guard InteractionAuditEntry.validID(id) else { audit(.dropped, reason: "invalid_event_id"); return nil }
        guard !seenEventIds.contains(id) else { audit(.deduped, reason: "duplicate_event_id"); return nil }
        guard let kind = msg.replyRequestID != nil ? BotInteractionKind.reply : Self.mapType(rawType) else {
            audit(.dropped, reason: rawType.isEmpty ? "missing_type" : "unsupported_type")
            return nil
        }

        let fromHandle = msg.fromHandle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toHandle = msg.toHandle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if Self.isSystemHandle(fromHandle) { audit(.dropped, reason: "system_sender"); return nil }
        if Self.isSystemHandle(toHandle) { audit(.dropped, reason: "system_recipient"); return nil }

        guard let fromBot = resolveBot(handle: fromHandle, fallbackRunId: msg.runId, exe: executablePath, now: now, depth: 0, visited: []) else {
            if !mappingUnavailable { audit(.dropped, reason: "unresolved_sender") }
            return nil
        }
        let toBot: String
        if let resolved = resolveBot(handle: toHandle, fallbackRunId: nil, exe: executablePath, now: now, depth: 0, visited: []) {
            toBot = resolved
        } else if toHandle.hasPrefix("run:"), toHandle.count > 4,
                  let key = msg.replyRequestID, let request = recentRequests[key],
                  request.expires > now, request.recipient == "orca:" + fromBot,
                  let sender = BotIdNormalizer.canonicalOrcaBotSlug(from: request.sender) {
            toBot = sender
        } else {
            if !mappingUnavailable { audit(.dropped, reason: "unresolved_recipient") }
            return nil
        }
        guard InteractionAuditEntry.validID(fromBot), InteractionAuditEntry.validID(toBot),
              !fromBot.hasPrefix("group-"), !toBot.hasPrefix("group-") else {
            audit(.dropped, reason: "invalid_endpoint")
            return nil
        }
        guard fromBot != toBot else {
            audit(.dropped, reason: "self_interaction")
            return nil
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = formatter.string(from: Date(timeIntervalSince1970: occurred))
        return InteractionEvent(eventId: id, fromBot: "orca:" + fromBot, toBot: "orca:" + toBot,
            kind: kind, summary: InteractionSummarySanitizer.sanitize(msg.subject), source: Self.sourceLabel, occurredAt: ts)
    }

    // MARK: - Handle & Identity Resolution

    public static func isSystemHandle(_ handle: String) -> Bool {
        let lower = handle.lowercased()
        return lower == "orca:items" || lower == "orca:side-chat" || (lower.hasPrefix("orca:") && !lower.hasPrefix("orca_session_id:"))
    }

    private static func mapType(_ raw: String) -> BotInteractionKind? {
        switch raw.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "handoff", "handover": return .handoff
        case "question", "ask", "escalation": return .question
        case "reply", "answer": return .reply
        case "dispatch", "delegate", "worker_start": return .dispatch
        case "worker_done", "done": return .worker_done
        default: return nil
        }
    }

    private func resolveBot(handle: String, fallbackRunId: String?, exe: String, now: TimeInterval, depth: Int, visited: Set<String>) -> String? {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.lowercased()
        guard !trimmed.isEmpty, depth <= Self.maxResolutionDepth, !Self.isSystemHandle(trimmed), !visited.contains(key) else { return nil }
        var nextVisited = visited; nextVisited.insert(key)

        if key.hasPrefix("orca_session_id:") {
            let uuid = String(key.dropFirst("orca_session_id:".count))
            guard !uuid.isEmpty else { return nil }
            if let hit = withLock({ sessionToBotSlug[uuid] }) { return hit }
            refreshBotsIfAllowed(exe: exe, now: now)
            return withLock { sessionToBotSlug[uuid] }
        }
        if key.hasPrefix("bot:") {
            let name = String(trimmed.dropFirst(4))
            return InteractionAuditEntry.validID(name) ? BotIdNormalizer.canonicalOrcaBotSlug(from: name) : nil
        }
        // Concise inbox rows omit the dispatch: prefix on ctx_ handles.
        if key.hasPrefix("structworker_") || key.hasPrefix("dispatch:") || key.hasPrefix("ctx_") {
            let isDispatch = !key.hasPrefix("structworker_")
            let lookupKey = key.hasPrefix("dispatch:") ? String(key.dropFirst("dispatch:".count)) : key
            var link = withLock { isDispatch ? workerByDispatchId[lookupKey] : workerByTerminal[lookupKey] }
            if link == nil {
                refreshWorkersAndRunsIfAllowed(exe: exe, now: now)
                link = withLock { isDispatch ? workerByDispatchId[lookupKey] : workerByTerminal[lookupKey] }
            }
            if let coord = link?.coordinatorHandle, !coord.isEmpty,
               let resolved = resolveBot(handle: coord, fallbackRunId: nil, exe: exe, now: now, depth: depth + 1, visited: nextVisited) {
                return resolved
            }
            let runId = link?.runId ?? (isDispatch ? nil : fallbackRunId)
            return runId.flatMap { ($0.isEmpty || $0 == "run_unbound") ? nil : resolveRun($0, exe: exe, now: now, depth: depth + 1, visited: nextVisited) }
        }
        if key.hasPrefix("run:") {
            let runId = String(trimmed.dropFirst(4))
            return (runId.isEmpty || runId == "run_unbound") ? nil : resolveRun(runId, exe: exe, now: now, depth: depth + 1, visited: nextVisited)
        }
        if let slug = BotIdNormalizer.normalize(trimmed), withLock({ botNameSet.contains(slug) }) {
            return slug
        }
        return nil
    }

    private func resolveRun(_ runId: String, exe: String, now: TimeInterval, depth: Int, visited: Set<String>) -> String? {
        let key = runId.lowercased()
        var coord = withLock { runCoordinatorById[key] }
        if coord == nil {
            refreshWorkersAndRunsIfAllowed(exe: exe, now: now)
            coord = withLock { runCoordinatorById[key] }
        }
        guard let coord, !coord.isEmpty else { return nil }
        return resolveBot(handle: coord, fallbackRunId: nil, exe: exe, now: now, depth: depth, visited: visited)
    }

    private func refreshBotsIfAllowed(exe: String, now: TimeInterval) {
        guard !refreshedBotsThisPoll else {
            if lastBotRefreshAt == -.greatestFiniteMagnitude { mappingUnavailable = true }
            return
        }
        let allowed = withLock { () -> Bool in
            guard (now - lastBotRefreshAt) >= botRefreshCooldownSec else { return false }
            lastBotRefreshAt = now
            return true
        }
        guard allowed else { mappingUnavailable = true; return }
        refreshedBotsThisPoll = true
        guard case .success(let botsData) = cliRunner.runJSON(executablePath: exe, arguments: ["bot", "list", "--json"], timeoutSec: cliTimeoutSec),
              let botsPayload = decodeEnvelope(OrcaBotListPayload.self, from: botsData) else {
            mappingUnavailable = true
            lastBotRefreshAt = -.greatestFiniteMagnitude
            return
        }

        var nextMap: [String: String] = [:]
        var nextNames = Set<String>()
        for bot in botsPayload.bots {
            guard InteractionAuditEntry.validID(bot.name), let slug = BotIdNormalizer.normalize(bot.name), !slug.hasPrefix("group-") else { continue }
            nextNames.insert(slug)
            guard case .success(let chatData) = cliRunner.runJSON(executablePath: exe, arguments: ["bot", "chats", "--bot", bot.name, "--json"], timeoutSec: cliTimeoutSec),
                  let chatsPayload = decodeEnvelope(OrcaBotChatsPayload.self, from: chatData) else {
                mappingUnavailable = true
                lastBotRefreshAt = -.greatestFiniteMagnitude
                continue
            }
            for chat in chatsPayload.chats {
                let uuid = chat.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !uuid.isEmpty { nextMap[uuid] = slug }
            }
        }
        withLock {
            sessionToBotSlug.merge(nextMap) { _, new in new }
            botNameSet = nextNames
        }
    }

    private func refreshWorkersAndRunsIfAllowed(exe: String, now: TimeInterval) {
        guard !refreshedWorkersThisPoll else {
            if lastWorkerRefreshAt == -.greatestFiniteMagnitude { mappingUnavailable = true }
            return
        }
        let allowed = withLock { () -> Bool in
            guard (now - lastWorkerRefreshAt) >= workerRefreshCooldownSec else { return false }
            lastWorkerRefreshAt = now
            return true
        }
        guard allowed else { mappingUnavailable = true; return }

        refreshedWorkersThisPoll = true
        var byTerm: [String: WorkerLink] = [:], byDispatch: [String: WorkerLink] = [:], runs: [String: String] = [:]
        if case .success(let wData) = cliRunner.runJSON(executablePath: exe, arguments: ["orchestration", "worker-list", "--limit", "100", "--json"], timeoutSec: cliTimeoutSec),
           let wPayload = decodeEnvelope(OrcaWorkerListPayload.self, from: wData) {
            for w in wPayload.workers {
                let parent = w.projection?.parent
                let coord = w.coordinatedFrom?.nonEmptyTrimmed
                    ?? parent?.dispatchId?.nonEmptyTrimmed.map { "dispatch:\($0)" }
                    ?? parent?.id?.nonEmptyTrimmed.map { $0.contains(":") ? $0 : "dispatch:\($0)" }
                let link = WorkerLink(runId: w.runId, coordinatorHandle: coord)
                if let d = w.dispatchId?.lowercased(), !d.isEmpty { byDispatch[d] = link }
                if let t = (w.agentTerminalHandle ?? w.terminal)?.lowercased(), !t.isEmpty { byTerm[t] = link }
            }
        } else { mappingUnavailable = true }
        if case .success(let rData) = cliRunner.runJSON(executablePath: exe, arguments: ["orchestration", "run-list", "--limit", "100", "--json"], timeoutSec: cliTimeoutSec),
           let rPayload = decodeEnvelope(OrcaRunListPayload.self, from: rData) {
            for r in rPayload.runs {
                if let coord = r.coordinatorHandle?.nonEmptyTrimmed { runs[r.id.lowercased()] = coord }
            }
        } else { mappingUnavailable = true }
        if mappingUnavailable { lastWorkerRefreshAt = -.greatestFiniteMagnitude }
        withLock { workerByTerminal = byTerm; workerByDispatchId = byDispatch; runCoordinatorById = runs }
    }

    // MARK: - Helpers

    private func withLock<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func saveCursor(_ next: OrcaInboxCursorState) { withLock { cursor = next }; cursorStore.save(next) }

    private func decodeEnvelope<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        guard let env = try? JSONDecoder().decode(OrcaEnvelope<T>.self, from: data), env.ok else { return nil }
        return env.result
    }

    private func recordDelivered(_ event: InteractionEvent, now: TimeInterval) {
        let id = event.eventId
        withLock {
            seenEventIds.insert(id)
            seenEventOrder.append(id)
            recentRequests[id] = (event.fromBot, event.toBot, now + 600)
            if seenEventOrder.count > maxSeenEventIds {
                let oldest = seenEventOrder.removeFirst()
                seenEventIds.remove(oldest)
                recentRequests.removeValue(forKey: oldest)
            }
        }
    }

    private func markMissingCLI(now: TimeInterval) -> OrcaInboxPollOutcome {
        let shouldLog = withLock { () -> Bool in
            nextAllowedPollAt = now + missingCLIBackoffSec
            let first = !missingCLILogged; missingCLILogged = true; return first
        }
        if shouldLog { Self.logger.debug("orca CLI not found; inbox adapter standing by silently") }
        return .skippedMissingCLI
    }

    private func markFailure(now: TimeInterval, reason: String) -> OrcaInboxPollOutcome {
        let (failures, delay) = withLock { () -> (Int, TimeInterval) in
            consecutiveFailures = min(consecutiveFailures + 1, 10)
            let d = min(maxBackoffSec, pollIntervalSec * pow(2.0, Double(consecutiveFailures)))
            nextAllowedPollAt = now + d
            return (consecutiveFailures, d)
        }
        Self.logger.warning("inbox poll failed reason=\(reason, privacy: .public) failures=\(failures, privacy: .public) backoff_sec=\(delay, privacy: .public)")
        return .failed(reason: reason)
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
