import CryptoKit
import Darwin
import Foundation

// MARK: - Errors & Diagnostics

/// Errors returned by `HookInstaller`. Descriptions redact home prefixes and never expose user config secrets.
public enum HookInstallerError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedHarness(HarnessID)
    case planNotFound(String)
    case planExpired(String)
    case planAlreadyApplied(String)
    case helperMissing(displayPath: String)
    case helperInsecure(displayPath: String, reason: String)
    case invalidHelperPath(reason: String)
    case invalidConnectionId
    case symlinkRejected(displayPath: String)
    case hardlinkRejected(displayPath: String, linkCount: Int)
    case notRegularFile(displayPath: String)
    case notDirectory(displayPath: String)
    case ownershipMismatch(displayPath: String, ownerUID: UInt32, expectedUID: UInt32)
    case insecurePermissions(displayPath: String, mode: UInt16)
    case fileTooLarge(displayPath: String, size: Int64, maxBytes: Int)
    case invalidUTF8(displayPath: String)
    case invalidJSON(displayPath: String, detail: String)
    case duplicateJSONKey(displayPath: String, key: String)
    case configConflict(displayPath: String, detail: String)
    case concurrentModification(displayPath: String, detail: String)
    case backupNotFound(String)
    case backupIntegrityFailure(String)
    case backupFailed(detail: String)
    case rollbackFailed(detail: String)
    case ioFailure(operation: String, errnoCode: Int32)

    public var errorCode: String {
        switch self {
        case .unsupportedHarness: return "unsupported_harness"
        case .planNotFound: return "plan_not_found"
        case .planExpired: return "plan_expired"
        case .planAlreadyApplied: return "plan_already_applied"
        case .helperMissing: return "helper_missing"
        case .helperInsecure: return "helper_insecure"
        case .invalidHelperPath: return "invalid_helper_path"
        case .invalidConnectionId: return "invalid_connection_id"
        case .symlinkRejected: return "symlink_rejected"
        case .hardlinkRejected: return "hardlink_rejected"
        case .notRegularFile: return "not_regular_file"
        case .notDirectory: return "not_directory"
        case .ownershipMismatch: return "ownership_mismatch"
        case .insecurePermissions: return "insecure_permissions"
        case .fileTooLarge: return "file_too_large"
        case .invalidUTF8: return "invalid_utf8"
        case .invalidJSON: return "invalid_json"
        case .duplicateJSONKey: return "duplicate_json_key"
        case .configConflict: return "config_conflict"
        case .concurrentModification: return "concurrent_modification"
        case .backupNotFound: return "backup_not_found"
        case .backupIntegrityFailure: return "backup_integrity_failure"
        case .backupFailed: return "backup_failed"
        case .rollbackFailed: return "rollback_failed"
        case .ioFailure: return "io_failure"
        }
    }

    public var description: String {
        switch self {
        case .unsupportedHarness(let harness):
            return "Unsupported harness for hook installation: \(harness.rawValue)"
        case .planNotFound(let id):
            return "Integration plan not found: \(id)"
        case .planExpired(let id):
            return "Integration plan expired: \(id)"
        case .planAlreadyApplied(let id):
            return "Integration plan already applied: \(id)"
        case .helperMissing(let displayPath):
            return "Stable hook helper is not installed at \(displayPath)"
        case .helperInsecure(let displayPath, let reason):
            return "Stable hook helper failed security check (\(displayPath)): \(reason)"
        case .invalidHelperPath(let reason):
            return "Invalid hook helper path: \(reason)"
        case .invalidConnectionId:
            return "Invalid connection_id format"
        case .symlinkRejected(let displayPath):
            return "Refusing to traverse or modify symlink: \(displayPath)"
        case .hardlinkRejected(let displayPath, let count):
            return "Refusing to modify hardlinked file (\(count) links): \(displayPath)"
        case .notRegularFile(let displayPath):
            return "Target is not a regular file: \(displayPath)"
        case .notDirectory(let displayPath):
            return "Parent path is not a directory: \(displayPath)"
        case .ownershipMismatch(let displayPath, let owner, let expected):
            return "Ownership mismatch at \(displayPath) (owner uid \(owner), expected \(expected))"
        case .insecurePermissions(let displayPath, let mode):
            return String(format: "Insecure writable permissions (0%o) at %@", mode, displayPath)
        case .fileTooLarge(let displayPath, let size, let maxBytes):
            return "File too large at \(displayPath) (\(size) bytes > \(maxBytes))"
        case .invalidUTF8(let displayPath):
            return "File is not valid UTF-8: \(displayPath)"
        case .invalidJSON(let displayPath, let detail):
            return "Invalid JSON in \(displayPath): \(detail)"
        case .duplicateJSONKey(let displayPath, let key):
            return "Duplicate JSON key '\(key)' in \(displayPath)"
        case .configConflict(let displayPath, let detail):
            return "Hook configuration conflict in \(displayPath): \(detail)"
        case .concurrentModification(let displayPath, let detail):
            return "File changed after preview at \(displayPath): \(detail)"
        case .backupNotFound(let id):
            return "Backup record not found: \(id)"
        case .backupIntegrityFailure(let detail):
            return "Backup integrity verification failed: \(detail)"
        case .backupFailed(let detail):
            return "Failed to create private backup: \(detail)"
        case .rollbackFailed(let detail):
            return "Rollback failed: \(detail)"
        case .ioFailure(let operation, let code):
            return "Filesystem error during \(operation) (errno \(code))"
        }
    }
}

// MARK: - Public Status, Generation, Backup & Notification Contracts

public struct HookToolStatus: Equatable, Sendable {
    public let harness: HarnessID
    public let detected: Bool
    public let configPathDisplay: String
    public let configExists: Bool
    public let configInstalled: Bool
    public let hookEntries: Int
    public let needsMigration: Bool
    public let legacyPathsDetected: [String]
    public let hasConflict: Bool
    public let conflictDetail: String?
    public let bridgeDetected: Bool?
    public let bridgeNote: String?
    public let requiresHookTrustStep: Bool
    public let trustInstruction: String?
    public let connection: HarnessConnectionSnapshot
    public let errorMessage: String?

    public init(
        harness: HarnessID,
        detected: Bool,
        configPathDisplay: String,
        configExists: Bool,
        configInstalled: Bool,
        hookEntries: Int,
        needsMigration: Bool = false,
        legacyPathsDetected: [String] = [],
        hasConflict: Bool = false,
        conflictDetail: String? = nil,
        bridgeDetected: Bool? = nil,
        bridgeNote: String? = nil,
        requiresHookTrustStep: Bool = false,
        trustInstruction: String? = nil,
        connection: HarnessConnectionSnapshot,
        errorMessage: String? = nil
    ) {
        self.harness = harness
        self.detected = detected
        self.configPathDisplay = configPathDisplay
        self.configExists = configExists
        self.configInstalled = configInstalled
        self.hookEntries = hookEntries
        self.needsMigration = needsMigration
        self.legacyPathsDetected = legacyPathsDetected
        self.hasConflict = hasConflict
        self.conflictDetail = conflictDetail
        self.bridgeDetected = bridgeDetected
        self.bridgeNote = bridgeNote
        self.requiresHookTrustStep = requiresHookTrustStep
        self.trustInstruction = trustInstruction
        self.connection = connection
        self.errorMessage = errorMessage
    }
}

public struct HookConnectionRecord: Codable, Equatable, Sendable {
    public let harness: HarnessID
    public var state: ConnectionState
    public var generation: UInt64
    public var connectionId: String?
    public var retiredConnectionIds: [String]
    public var hookWrittenAtMs: Int64?
    public var lastHandshakeAtMs: Int64?
    public var lastEventAtMs: Int64?
    public var configSHA256: String?
    public var note: String?
    public var errorCode: String?

    public init(
        harness: HarnessID,
        state: ConnectionState = .notConnected,
        generation: UInt64 = 0,
        connectionId: String? = nil,
        retiredConnectionIds: [String] = [],
        hookWrittenAtMs: Int64? = nil,
        lastHandshakeAtMs: Int64? = nil,
        lastEventAtMs: Int64? = nil,
        configSHA256: String? = nil,
        note: String? = nil,
        errorCode: String? = nil
    ) {
        self.harness = harness
        self.state = state
        self.generation = generation
        self.connectionId = connectionId
        self.retiredConnectionIds = retiredConnectionIds
        self.hookWrittenAtMs = hookWrittenAtMs
        self.lastHandshakeAtMs = lastHandshakeAtMs
        self.lastEventAtMs = lastEventAtMs
        self.configSHA256 = configSHA256
        self.note = note
        self.errorCode = errorCode
    }

    public var snapshot: HarnessConnectionSnapshot {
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

public enum HookConnectionChangeReason: String, Codable, Equatable, Sendable {
    case installedPendingHandshake = "installed_pending_handshake"
    case reconnectedPendingHandshake = "reconnected_pending_handshake"
    case idempotentUnchanged = "idempotent_unchanged"
    case disconnected = "disconnected"
    case uninstalled = "uninstalled"
    case restored = "restored"
    case handshakeVerified = "handshake_verified"
    case error = "error"
}

public struct HookConnectionChangeEvent: Equatable, Sendable {
    public let harness: HarnessID
    public let previous: HookConnectionRecord
    public let current: HookConnectionRecord
    public let reason: HookConnectionChangeReason
    public let changedAtMs: Int64

    public init(
        harness: HarnessID,
        previous: HookConnectionRecord,
        current: HookConnectionRecord,
        reason: HookConnectionChangeReason,
        changedAtMs: Int64
    ) {
        self.harness = harness
        self.previous = previous
        self.current = current
        self.reason = reason
        self.changedAtMs = changedAtMs
    }
}

public struct HookBackupRecord: Codable, Equatable, Sendable {
    public let backupId: String
    public let harness: HarnessID
    public let targetDisplayPath: String
    public let backupDisplayPath: String
    public let operation: IntegrationOperation
    public let originalExisted: Bool
    public let originalSHA256: String?
    public let originalMode: UInt16?
    public let originalSize: Int64?
    public var postApplySHA256: String?
    public var postApplyDevice: UInt64?
    public var postApplyInode: UInt64?
    public var postApplyExisted: Bool?
    public let createdAtMs: Int64
}

public struct HookBatchResult: Equatable, Sendable {
    public let results: [IntegrationApplyResult]
    public let rolledBackHarnesses: [HarnessID]
    public let rollbackSkippedConcurrentChanges: [String]
    public let rollbackFailedPaths: [String]
    public let retainedBackupPaths: [String]
    public let errorMessage: String?

    public init(
        results: [IntegrationApplyResult],
        rolledBackHarnesses: [HarnessID],
        rollbackSkippedConcurrentChanges: [String],
        rollbackFailedPaths: [String] = [],
        retainedBackupPaths: [String] = [],
        errorMessage: String?
    ) {
        self.results = results
        self.rolledBackHarnesses = rolledBackHarnesses
        self.rollbackSkippedConcurrentChanges = rollbackSkippedConcurrentChanges
        self.rollbackFailedPaths = rollbackFailedPaths
        self.retainedBackupPaths = retainedBackupPaths
        self.errorMessage = errorMessage
    }

    public var succeeded: Bool {
        errorMessage == nil
            && rolledBackHarnesses.isEmpty
            && rollbackSkippedConcurrentChanges.isEmpty
            && rollbackFailedPaths.isEmpty
    }
}

public struct HookInstallerConfig: Sendable {
    public let homeURL: URL
    public let expectedUID: uid_t
    public let planTTLMs: Int64
    public let requireInstalledHelper: Bool
    public let persistConnectionState: Bool
    public let nowMs: @Sendable () -> Int64
    public let connectionIdGenerator: @Sendable () -> String
    public let executableInPath: @Sendable (String) -> Bool

    public init(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        expectedUID: uid_t = getuid(),
        planTTLMs: Int64 = 15 * 60 * 1000,
        requireInstalledHelper: Bool = true,
        persistConnectionState: Bool = true,
        nowMs: @escaping @Sendable () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        },
        connectionIdGenerator: @escaping @Sendable () -> String = {
            "conn_\(AuthTokenManager.generateHexToken(byteCount: 8))"
        },
        executableInPath: @escaping @Sendable (String) -> Bool = { HookInstaller.defaultExecutableInPath($0) }
    ) {
        self.homeURL = homeURL
        self.expectedUID = expectedUID
        self.planTTLMs = max(1_000, planTTLMs)
        self.requireInstalledHelper = requireInstalledHelper
        self.persistConnectionState = persistConnectionState
        self.nowMs = nowMs
        self.connectionIdGenerator = connectionIdGenerator
        self.executableInPath = executableInPath
    }
}

// MARK: - Internal Test Fault Hooks

struct HookInstallerFaultHooks: Sendable {
    var beforeAtomicReplace: (@Sendable (HarnessID) throws -> Void)?
    var afterAtomicReplaceBeforeFinalize: (@Sendable (HarnessID) throws -> Void)?
    var beforePersistConnectionState: (@Sendable (HarnessID) throws -> Void)?
    var beforeRollbackVerify: (@Sendable (HarnessID) throws -> Void)?
    var onRollbackOrder: (@Sendable (HarnessID) -> Void)?
    var flockOverride: (@Sendable (Int32, Int32) -> (Int32, Int32))?
}

// MARK: - HookInstaller

/// Native Swift hook installer for the seven supported AI coding tools.
/// Zero Python, Orca, or developer-tool dependencies.
/// Production writes reference only `~/.local/share/orca-pet-stage/bin/notify-stage.sh` (with co-located `StageHelper`).
public final class HookInstaller: @unchecked Sendable {
    public static let marker = "orca-pet-stage"
    public static let relativeStableNotifyScriptPath = ".local/share/orca-pet-stage/bin/notify-stage.sh"
    public static let relativeStableStageHelperPath = ".local/share/orca-pet-stage/bin/StageHelper"
    static let relativeBackupsDirPath = ".local/share/orca-pet-stage/backups/hooks"
    static let relativeStateFilePath = ".local/share/orca-pet-stage/state/hook-connections.json"
    static let maxConfigBytes = 4 * 1024 * 1024
    static let maxPluginBytes = 256 * 1024
    static let maxRetiredIds = 32
    static let maxPendingPlans = 64
    static let maxFlockEINTRRetries = 1024

    static let claudeEvents = ["PreToolUse", "PostToolUse", "Stop", "StopFailure", "PreCompact", "Notification"]
    static let codexEvents = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Interrupt"]
    static let cursorEvents = ["beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop"]
    static let geminiEvents = ["BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "PreCompress", "Notification"]
    static let dshEvents = [
        "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "PermissionRequest", "PreCompact", "Notification", "Stop", "Interrupt"
    ]
    static let antigravityEvents = ["PreInvocation", "PostToolUse", "Stop"]
    static let knownOpenCodeEvents = [
        "session.created", "session.status", "session.idle", "session.error",
        "session.compacted", "permission.asked", "permission.updated",
        "question.asked", "file.edited", "tool.execute.before", "tool.execute.after"
    ]

    public let config: HookInstallerConfig
    let canonicalHomeURL: URL
    private let faultHooks: HookInstallerFaultHooks?
    private let lock = NSLock()
    private var records: [HarnessID: HookConnectionRecord] = [:]
    private var pendingPlans: [String: PendingPlan] = [:]
    private var consumedPlanIds: Set<String> = []
    private var observers: [UUID: @Sendable (HookConnectionChangeEvent) -> Void] = [:]

    private struct FileSnapshot: Equatable {
        let existed: Bool
        let revision: FileRevision?
        let rawData: Data?
        let mode: UInt16
        let parentDirDevice: UInt64?
        let parentDirInode: UInt64?
    }

    private struct PendingPlan {
        let plan: IntegrationPlan
        let harness: HarnessID
        let operation: IntegrationOperation
        let relativePath: String
        let snapshot: FileSnapshot
        let targetMode: UInt16
        let newData: Data?
        let backupId: String?
        let restoreRecord: HookBackupRecord?
        let isIdempotentNoOp: Bool
        let rotatedGeneration: Bool
        let previousConnectionId: String?
        let createdAtMs: Int64
    }

    private struct CommitJournalEntry {
        let harness: HarnessID
        let relativePath: String
        let preSnapshot: FileSnapshot
        let postExisted: Bool
        let postRevision: FileRevision?
        let previousRecord: HookConnectionRecord
        let backupDisplayPath: String?
    }

    private struct PostCommitFailure: Error {
        let underlying: Error
        let journalEntry: CommitJournalEntry
    }

    private struct RollbackReport {
        let rolledBackHarnesses: [HarnessID]
        let skippedConcurrentPaths: [String]
        let failedPaths: [String]
        let retainedBackupPaths: [String]
    }

    private struct PersistedConnectionState: Codable {
        let schemaVersion: Int
        let records: [String: HookConnectionRecord]
    }

    public init(config: HookInstallerConfig = HookInstallerConfig()) {
        self.config = config
        self.canonicalHomeURL = Self.resolveHomeRoot(config.homeURL)
        self.faultHooks = nil
        initializeRecordsAndLoadState()
    }

    init(config: HookInstallerConfig, faultHooks: HookInstallerFaultHooks) {
        self.config = config
        self.canonicalHomeURL = Self.resolveHomeRoot(config.homeURL)
        self.faultHooks = faultHooks
        initializeRecordsAndLoadState()
    }

    private static func resolveHomeRoot(_ raw: URL) -> URL {
        let standardized = raw.standardizedFileURL
        if let resolved = realpath(standardized.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        return standardized
    }

    private func initializeRecordsAndLoadState() {
        for harness in HarnessID.sevenTools {
            records[harness] = HookConnectionRecord(harness: harness)
        }
        guard config.persistConnectionState else { return }
        if let loaded = loadPersistedConnectionRecords() {
            for harness in HarnessID.sevenTools {
                if let rec = loaded[harness.rawValue] {
                    records[harness] = rec
                }
            }
        }
    }

    // MARK: - Canonical Paths & Allowlist

    public static func relativeConfigPath(for harness: HarnessID) -> String? {
        switch harness {
        case .claudeCode: return ".claude/settings.json"
        case .codex: return ".codex/hooks.json"
        case .deepseekHarness: return ".dsh/hooks.json"
        case .antigravity: return ".gemini/config/hooks.json"
        case .cursor: return ".cursor/hooks.json"
        case .geminiCLI: return ".gemini/settings.json"
        case .openCode: return ".config/opencode/plugins/\(marker).js"
        case .orca, .paseo, .external: return nil
        }
    }

    public static func defaultExecutableInPath(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0") else { return false }
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for entry in envPath.split(separator: ":") where !entry.isEmpty {
            let candidate = URL(fileURLWithPath: String(entry)).appendingPathComponent(name).path
            if access(candidate, X_OK) == 0 {
                var st = stat()
                if lstat(candidate, &st) == 0 && (st.st_mode & S_IFMT) != S_IFDIR {
                    return true
                }
            }
        }
        return false
    }

    private var stableNotifyScriptURL: URL {
        canonicalHomeURL.appendingPathComponent(Self.relativeStableNotifyScriptPath)
    }

    private var stableDisplayNotifyPath: String {
        "~/\(Self.relativeStableNotifyScriptPath)"
    }

    private func redactPath(_ raw: String) -> String {
        let home = canonicalHomeURL.path
        if raw == home { return "~" }
        if raw.hasPrefix(home + "/") {
            return "~/" + String(raw.dropFirst(home.count + 1))
        }
        let uncanonical = config.homeURL.standardizedFileURL.path
        if raw == uncanonical { return "~" }
        if raw.hasPrefix(uncanonical + "/") {
            return "~/" + String(raw.dropFirst(uncanonical.count + 1))
        }
        return PathRedactor.redact(raw)
    }

    private func displayPath(forRelative relativePath: String) -> String {
        "~/\(relativePath)"
    }

    private func requireSevenTool(_ harness: HarnessID) throws -> String {
        guard let rel = Self.relativeConfigPath(for: harness) else {
            throw HookInstallerError.unsupportedHarness(harness)
        }
        return rel
    }

    // MARK: - Observer Subscription (For Slices 11 / 13)

    @discardableResult
    public func addConnectionObserver(
        _ handler: @escaping @Sendable (HookConnectionChangeEvent) -> Void
    ) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    public func removeConnectionObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    private func notifyObservers(_ events: [HookConnectionChangeEvent]) {
        guard !events.isEmpty else { return }
        lock.lock()
        let handlers = Array(observers.values)
        lock.unlock()
        for event in events {
            for handler in handlers {
                handler(event)
            }
        }
    }

    // MARK: - Generation & Handshake Query / Update API (For Slices 11 / 13)

    public func currentConnection(for harness: HarnessID) -> HookConnectionRecord {
        lock.lock()
        defer { lock.unlock() }
        return records[harness] ?? HookConnectionRecord(harness: harness)
    }

    public func currentConnectionSnapshot(for harness: HarnessID) -> HarnessConnectionSnapshot {
        currentConnection(for: harness).snapshot
    }

    public func allConnectionSnapshots() -> [HarnessID: HarnessConnectionSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        var out: [HarnessID: HarnessConnectionSnapshot] = [:]
        for harness in HarnessID.sevenTools {
            out[harness] = (records[harness] ?? HookConnectionRecord(harness: harness)).snapshot
        }
        return out
    }

    public func currentConnectionId(for harness: HarnessID) -> String? {
        currentConnection(for: harness).connectionId
    }

    public func isCurrentConnectionId(_ candidate: String, for harness: HarnessID) -> Bool {
        guard Self.isValidConnectionId(candidate) else { return false }
        let rec = currentConnection(for: harness)
        guard let current = rec.connectionId, !current.isEmpty else { return false }
        return current == candidate
    }

    /// Marks a harness connected ONLY after a real authenticated v2 event arrives matching the
    /// current generation `connection_id` and timestamp `>= hook_written_at_ms`.
    @discardableResult
    public func recordVerifiedHandshake(
        harness: HarnessID,
        connectionId: String,
        eventOccurredAtMs: Int64
    ) -> Bool {
        guard HarnessID.sevenTools.contains(harness),
              Self.isValidConnectionId(connectionId),
              eventOccurredAtMs > 0 else {
            return false
        }

        let now = config.nowMs()
        let change: HookConnectionChangeEvent?

        lock.lock()
        var current = records[harness] ?? HookConnectionRecord(harness: harness)
        guard let activeId = current.connectionId, activeId == connectionId,
              let writtenAt = current.hookWrittenAtMs,
              eventOccurredAtMs >= writtenAt,
              current.state == .pendingHandshake || current.state == .connected else {
            lock.unlock()
            return false
        }

        let previous = current
        current.state = .connected
        if current.lastHandshakeAtMs == nil {
            current.lastHandshakeAtMs = eventOccurredAtMs
        }
        current.lastEventAtMs = max(current.lastEventAtMs ?? eventOccurredAtMs, eventOccurredAtMs)
        current.errorCode = nil
        current.note = nil
        records[harness] = current
        persistConnectionRecordsLocked()
        change = HookConnectionChangeEvent(
            harness: harness,
            previous: previous,
            current: current,
            reason: .handshakeVerified,
            changedAtMs: now
        )
        lock.unlock()

        if let change {
            notifyObservers([change])
        }
        return true
    }

    public func markConnectionError(harness: HarnessID, errorCode: String, note: String) {
        guard HarnessID.sevenTools.contains(harness) else { return }
        let now = config.nowMs()
        lock.lock()
        let previous = records[harness] ?? HookConnectionRecord(harness: harness)
        var current = previous
        current.state = .error
        current.errorCode = errorCode
        current.note = redactPath(note)
        records[harness] = current
        persistConnectionRecordsLocked()
        lock.unlock()

        notifyObservers([
            HookConnectionChangeEvent(
                harness: harness,
                previous: previous,
                current: current,
                reason: .error,
                changedAtMs: now
            )
        ])
    }

    // MARK: - Tool Detection & Status (Never Marks Connected From Files Alone)

    public func detectAllStatuses() -> [HookToolStatus] {
        HarnessID.sevenTools.map { detectStatus(for: $0) }
    }

    /// Read-only helper reporting whether our standalone CLI hook is installed for a canonical provider.
    /// Never writes, creates, or modifies any user hook configuration file.
    /// Returns `.unknown` when the provider cannot be mapped or its config cannot be safely inspected.
    public func standaloneHookInstallState(forProvider provider: String) -> StandaloneHookInstallState {
        let canon = AdapterTupleDigest.canonicalProvider(provider)
        let harness: HarnessID
        switch canon {
        case "claude-code": harness = .claudeCode
        case "codex": harness = .codex
        case "opencode": harness = .openCode
        case "cursor": harness = .cursor
        case "gemini-cli": harness = .geminiCLI
        case "deepseek-harness": harness = .deepseekHarness
        case "antigravity": harness = .antigravity
        default:
            return .unknown
        }
        let status = detectStatus(for: harness)
        if status.configInstalled || status.hookEntries > 0 || status.needsMigration {
            return .installed
        }
        if status.hasConflict || status.errorMessage != nil {
            return .unknown
        }
        return .notInstalled
    }

    public func detectStatus(for harness: HarnessID) -> HookToolStatus {
        guard let relativePath = Self.relativeConfigPath(for: harness) else {
            return HookToolStatus(
                harness: harness,
                detected: false,
                configPathDisplay: "",
                configExists: false,
                configInstalled: false,
                hookEntries: 0,
                connection: HarnessConnectionSnapshot(
                    state: .error,
                    note: "Unsupported harness.",
                    errorCode: "unsupported_harness"
                ),
                errorMessage: "Unsupported harness: \(harness.rawValue)"
            )
        }

        let display = displayPath(forRelative: relativePath)
        let detected = detectInstalled(for: harness)
        let bridgeDetected: Bool? = (harness == .deepseekHarness)
            ? Self.isDSHBridgeDetected(in: canonicalHomeURL, expectedUID: config.expectedUID)
            : nil
        let bridgeNote: String? = (harness == .deepseekHarness)
            ? (bridgeDetected == true
                ? "DSH hook bridge plugin detected."
                : "DSH requires a hook bridge plugin (e.g. @deepseek-ai/dsh-hooks-codex) to load hooks.json. Orca Pet Stage does not install it automatically.")
            : nil

        let savedRecord = currentConnection(for: harness)
        do {
            let maxBytes = (harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
            let snapshot = try readValidatedSnapshot(
                relativePath: relativePath,
                maxBytes: maxBytes,
                acquireLock: false
            )

            guard snapshot.existed, let rawData = snapshot.rawData else {
                // Config file absent: never report connected even if stale record existed.
                let conn = HarnessConnectionSnapshot(
                    state: .notConnected,
                    note: bridgeNote ?? harness.trustInstruction
                )
                return HookToolStatus(
                    harness: harness,
                    detected: detected,
                    configPathDisplay: display,
                    configExists: false,
                    configInstalled: false,
                    hookEntries: 0,
                    bridgeDetected: bridgeDetected,
                    bridgeNote: bridgeNote,
                    requiresHookTrustStep: harness.requiresHookTrustStep,
                    trustInstruction: harness.trustInstruction,
                    connection: conn
                )
            }

            let inspection = try inspectConfig(
                harness: harness,
                rawData: rawData,
                displayPath: display
            )

            let connSnapshot: HarnessConnectionSnapshot
            if inspection.hasConflict {
                connSnapshot = HarnessConnectionSnapshot(
                    state: .error,
                    connectionId: savedRecord.connectionId,
                    hookWrittenAtMs: savedRecord.hookWrittenAtMs,
                    note: inspection.conflictDetail,
                    errorCode: "config_conflict"
                )
            } else if !inspection.installed {
                connSnapshot = HarnessConnectionSnapshot(
                    state: .notConnected,
                    note: bridgeNote ?? harness.trustInstruction
                )
            } else if inspection.needsMigration {
                connSnapshot = HarnessConnectionSnapshot(
                    state: .error,
                    connectionId: savedRecord.connectionId,
                    hookWrittenAtMs: savedRecord.hookWrittenAtMs,
                    note: "Hooks require migration to the stable path with a generation connection_id.",
                    errorCode: "legacy_path_migration_required"
                )
            } else if let diskConnId = inspection.connectionId,
                      savedRecord.connectionId == diskConnId,
                      savedRecord.state == .connected,
                      savedRecord.snapshot.isHandshakeVerified {
                // Verified strictly via prior real event handshake matching this exact on-disk generation.
                connSnapshot = savedRecord.snapshot
            } else {
                // Config file presence alone ALWAYS reports pending_handshake, never connected.
                connSnapshot = HarnessConnectionSnapshot(
                    state: .pendingHandshake,
                    connectionId: inspection.connectionId,
                    hookWrittenAtMs: savedRecord.connectionId == inspection.connectionId ? savedRecord.hookWrittenAtMs : nil,
                    note: harness.trustInstruction ?? bridgeNote ?? "Waiting for the first real event handshake."
                )
            }

            return HookToolStatus(
                harness: harness,
                detected: detected,
                configPathDisplay: display,
                configExists: true,
                configInstalled: inspection.installed,
                hookEntries: inspection.hookEntries,
                needsMigration: inspection.needsMigration,
                legacyPathsDetected: inspection.legacyPaths.map(redactPath),
                hasConflict: inspection.hasConflict,
                conflictDetail: inspection.conflictDetail,
                bridgeDetected: bridgeDetected,
                bridgeNote: bridgeNote,
                requiresHookTrustStep: harness.requiresHookTrustStep,
                trustInstruction: harness.trustInstruction,
                connection: connSnapshot
            )
        } catch let err as HookInstallerError {
            return HookToolStatus(
                harness: harness,
                detected: detected,
                configPathDisplay: display,
                configExists: true,
                configInstalled: false,
                hookEntries: 0,
                hasConflict: true,
                conflictDetail: err.description,
                bridgeDetected: bridgeDetected,
                bridgeNote: bridgeNote,
                requiresHookTrustStep: harness.requiresHookTrustStep,
                trustInstruction: harness.trustInstruction,
                connection: HarnessConnectionSnapshot(
                    state: .error,
                    connectionId: savedRecord.connectionId,
                    note: err.description,
                    errorCode: err.errorCode
                ),
                errorMessage: err.description
            )
        } catch {
            let msg = redactPath(error.localizedDescription)
            return HookToolStatus(
                harness: harness,
                detected: detected,
                configPathDisplay: display,
                configExists: false,
                configInstalled: false,
                hookEntries: 0,
                hasConflict: true,
                conflictDetail: msg,
                bridgeDetected: bridgeDetected,
                bridgeNote: bridgeNote,
                requiresHookTrustStep: harness.requiresHookTrustStep,
                trustInstruction: harness.trustInstruction,
                connection: HarnessConnectionSnapshot(
                    state: .error,
                    note: msg,
                    errorCode: "io_failure"
                ),
                errorMessage: msg
            )
        }
    }

    private func detectInstalled(for harness: HarnessID) -> Bool {
        switch harness {
        case .claudeCode:
            return safeEntryExists(relativePath: ".claude") || config.executableInPath("claude")
        case .codex:
            return safeEntryExists(relativePath: ".codex") || config.executableInPath("codex")
        case .antigravity:
            return safeEntryExists(relativePath: ".gemini/config")
                || config.executableInPath("agy")
                || config.executableInPath("antigravity")
        case .cursor:
            return safeEntryExists(relativePath: ".cursor") || config.executableInPath("cursor")
        case .geminiCLI:
            // Strictly distinct from Antigravity (~/.gemini/config).
            return safeEntryExists(relativePath: ".gemini/settings.json")
                || config.executableInPath("gemini")
        case .deepseekHarness:
            return safeEntryExists(relativePath: ".dsh") || config.executableInPath("dsh")
        case .openCode:
            return safeEntryExists(relativePath: ".config/opencode") || config.executableInPath("opencode")
        case .orca, .paseo, .external:
            return false
        }
    }

    private func safeEntryExists(relativePath: String) -> Bool {
        var st = stat()
        let full = canonicalHomeURL.appendingPathComponent(relativePath).path
        return lstat(full, &st) == 0
    }

    public static func isDSHBridgeDetected(in homeURL: URL, expectedUID: uid_t = getuid()) -> Bool {
        let root = resolveHomeRoot(homeURL)
        let knownPackages = ["@deepseek-ai/dsh-hooks-codex", "@deepseek-ai/dsh-hooks-claude-code"]
        let fm = FileManager.default
        for pkg in knownPackages {
            let pkgDir = root.appendingPathComponent(".dsh/node_modules/\(pkg)")
            var st = stat()
            if lstat(pkgDir.path, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFDIR,
               st.st_uid == expectedUID {
                return true
            }
        }
        for manifestRel in [".dsh/package.json", ".dsh/config.json", ".dsh/dsh.json"] {
            let manifestURL = root.appendingPathComponent(manifestRel)
            guard fm.fileExists(atPath: manifestURL.path) else { continue }
            let fd = open(manifestURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == expectedUID,
                  st.st_nlink == 1,
                  (st.st_mode & 0o022) == 0,
                  st.st_size <= 256 * 1024 else {
                continue
            }
            if let data = try? readAllBytes(fd: fd, maxBytes: 256 * 1024),
               let text = String(data: data, encoding: .utf8),
               knownPackages.contains(where: { text.contains($0) }) {
                return true
            }
        }
        return false
    }

    // MARK: - Preview (Install / Uninstall / Restore)

    public func previewInstall(for harness: HarnessID) throws -> IntegrationPlan {
        let relativePath = try requireSevenTool(harness)
        let display = displayPath(forRelative: relativePath)
        try validateStableHelperLocation()

        let maxBytes = (harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
        let snapshot = try readValidatedSnapshot(
            relativePath: relativePath,
            maxBytes: maxBytes,
            acquireLock: false
        )

        let existingText = snapshot.rawData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if snapshot.existed && snapshot.rawData != nil && String(data: snapshot.rawData!, encoding: .utf8) == nil {
            throw HookInstallerError.invalidUTF8(displayPath: display)
        }

        let defaultMode: UInt16 = (harness == .openCode) ? 0o644 : 0o600
        let targetMode = snapshot.existed ? snapshot.mode : defaultMode
        let scriptPath = stableNotifyScriptURL.path

        // Validate POSIX shell quoting safety on stable path before generating anything.
        _ = try Self.shellQuotePOSIX(scriptPath)

        // First inspect existing config to see if an identical effective config already exists (idempotency).
        let currentRecord = currentConnection(for: harness)
        let existingInspection: ConfigInspection?
        if let rawData = snapshot.rawData {
            existingInspection = try inspectConfig(harness: harness, rawData: rawData, displayPath: display)
            if existingInspection?.hasConflict == true {
                throw HookInstallerError.configConflict(
                    displayPath: display,
                    detail: existingInspection?.conflictDetail ?? "Incompatible existing hook entry."
                )
            }
        } else {
            existingInspection = nil
        }

        let canReuseConnectionId: String? = {
            guard let insp = existingInspection,
                  insp.installed,
                  !insp.needsMigration,
                  !insp.hasConflict,
                  let existingId = insp.connectionId,
                  Self.isValidConnectionId(existingId),
                  !currentRecord.retiredConnectionIds.contains(existingId) else {
                return nil
            }
            return existingId
        }()

        let candidateConnectionId = canReuseConnectionId ?? mintFreshConnectionId(excluding: currentRecord)
        let buildResult = try buildInstalledContent(
            harness: harness,
            rawData: snapshot.rawData,
            displayPath: display,
            scriptPath: scriptPath,
            connectionId: candidateConnectionId
        )

        let isUnchanged: Bool
        if snapshot.existed, let rawData = snapshot.rawData {
            isUnchanged = (!buildResult.changed && buildResult.newData == rawData)
        } else {
            isUnchanged = false
        }

        let finalConnectionId: String
        let rotatedGeneration: Bool
        if isUnchanged, let reused = canReuseConnectionId {
            finalConnectionId = reused
            rotatedGeneration = false
        } else {
            // Re-build with a guaranteed fresh connection_id if config actually changes.
            finalConnectionId = (canReuseConnectionId == nil)
                ? candidateConnectionId
                : mintFreshConnectionId(excluding: currentRecord, alsoExcluding: [candidateConnectionId])
            rotatedGeneration = true
        }

        let finalBuild: BuildContentResult
        if finalConnectionId == candidateConnectionId {
            finalBuild = buildResult
        } else {
            finalBuild = try buildInstalledContent(
                harness: harness,
                rawData: snapshot.rawData,
                displayPath: display,
                scriptPath: scriptPath,
                connectionId: finalConnectionId
            )
        }

        let newText = String(data: finalBuild.newData, encoding: .utf8) ?? ""
        let changeKind: IntegrationFileChange.ChangeKind
        if isUnchanged {
            changeKind = .unchanged
        } else if snapshot.existed {
            changeKind = .modify
        } else {
            changeKind = .create
        }

        let now = config.nowMs()
        let planId = "plan_\(AuthTokenManager.generateHexToken(byteCount: 8))"
        let backupId = (snapshot.existed && !isUnchanged)
            ? makeBackupId(harness: harness, nowMs: now)
            : nil
        let backupDisplayPath = backupId.map {
            "~/\(Self.relativeBackupsDirPath)/\(harness.rawValue)/\($0).bak"
        }

        let diff = isUnchanged
            ? ""
            : Self.makeUnifiedDiff(
                oldText: existingText,
                newText: newText,
                displayPath: display,
                homePath: canonicalHomeURL.path
            )

        var warnings: [String] = []
        if let legacy = existingInspection?.legacyPaths, !legacy.isEmpty {
            warnings.append("Migrating \(legacy.count) legacy hook path(s) to the stable installed helper.")
        }
        if harness == .deepseekHarness && !Self.isDSHBridgeDetected(in: canonicalHomeURL, expectedUID: config.expectedUID) {
            warnings.append("No DSH hook bridge plugin detected; install one (e.g. @deepseek-ai/dsh-hooks-codex) manually if needed.")
        }
        if harness == .codex {
            warnings.append("Codex config.toml is never modified. Run /hooks inside Codex after applying.")
        }

        let fileChange = IntegrationFileChange(
            targetPath: display,
            changeKind: changeKind,
            backupPath: backupDisplayPath,
            unifiedDiff: diff,
            preservesExistingEntries: true
        )

        let bridgeNote: String? = (harness == .deepseekHarness)
            ? (Self.isDSHBridgeDetected(in: canonicalHomeURL, expectedUID: config.expectedUID)
                ? "DSH hook bridge plugin detected."
                : "Requires a DSH hook bridge plugin (e.g. @deepseek-ai/dsh-hooks-codex); not installed automatically.")
            : harness.integrationNote

        let plan = IntegrationPlan(
            planId: planId,
            harness: harness,
            operation: .install,
            createdAtMs: now,
            stableHelperPath: stableDisplayNotifyPath,
            files: [fileChange],
            requiresUserTrustStep: harness.requiresHookTrustStep,
            trustInstruction: harness.trustInstruction,
            bridgeNote: bridgeNote,
            expectedConnectionId: finalConnectionId,
            handshakeRequired: true,
            warnings: warnings
        )

        let pending = PendingPlan(
            plan: plan,
            harness: harness,
            operation: .install,
            relativePath: relativePath,
            snapshot: snapshot,
            targetMode: targetMode,
            newData: isUnchanged ? nil : finalBuild.newData,
            backupId: backupId,
            restoreRecord: nil,
            isIdempotentNoOp: isUnchanged,
            rotatedGeneration: rotatedGeneration,
            previousConnectionId: currentRecord.connectionId,
            createdAtMs: now
        )
        storePendingPlan(pending)
        return plan
    }

    public func previewUninstall(for harness: HarnessID) throws -> IntegrationPlan {
        let relativePath = try requireSevenTool(harness)
        let display = displayPath(forRelative: relativePath)
        let maxBytes = (harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
        let snapshot = try readValidatedSnapshot(
            relativePath: relativePath,
            maxBytes: maxBytes,
            acquireLock: false
        )

        let now = config.nowMs()
        let planId = "plan_\(AuthTokenManager.generateHexToken(byteCount: 8))"
        let currentRecord = currentConnection(for: harness)

        guard snapshot.existed, let rawData = snapshot.rawData else {
            let fileChange = IntegrationFileChange(
                targetPath: display,
                changeKind: .unchanged,
                backupPath: nil,
                unifiedDiff: "",
                preservesExistingEntries: true
            )
            let plan = IntegrationPlan(
                planId: planId,
                harness: harness,
                operation: .uninstall,
                createdAtMs: now,
                stableHelperPath: stableDisplayNotifyPath,
                files: [fileChange],
                requiresUserTrustStep: false,
                trustInstruction: nil,
                bridgeNote: nil,
                expectedConnectionId: "",
                handshakeRequired: false,
                warnings: []
            )
            storePendingPlan(PendingPlan(
                plan: plan,
                harness: harness,
                operation: .uninstall,
                relativePath: relativePath,
                snapshot: snapshot,
                targetMode: snapshot.mode,
                newData: nil,
                backupId: nil,
                restoreRecord: nil,
                isIdempotentNoOp: true,
                rotatedGeneration: currentRecord.connectionId != nil,
                previousConnectionId: currentRecord.connectionId,
                createdAtMs: now
            ))
            return plan
        }

        guard let oldText = String(data: rawData, encoding: .utf8) else {
            throw HookInstallerError.invalidUTF8(displayPath: display)
        }

        let removal = try buildUninstalledContent(
            harness: harness,
            rawData: rawData,
            displayPath: display
        )

        let isUnchanged = !removal.changed
        let backupId = isUnchanged ? nil : makeBackupId(harness: harness, nowMs: now)
        let backupDisplayPath = backupId.map {
            "~/\(Self.relativeBackupsDirPath)/\(harness.rawValue)/\($0).bak"
        }

        let changeKind: IntegrationFileChange.ChangeKind
        let newText: String
        if isUnchanged {
            changeKind = .unchanged
            newText = oldText
        } else if let newData = removal.newData {
            changeKind = .modify
            newText = String(data: newData, encoding: .utf8) ?? ""
        } else {
            changeKind = .delete
            newText = ""
        }

        let diff = isUnchanged
            ? ""
            : Self.makeUnifiedDiff(
                oldText: oldText,
                newText: newText,
                displayPath: display,
                homePath: canonicalHomeURL.path
            )

        let plan = IntegrationPlan(
            planId: planId,
            harness: harness,
            operation: .uninstall,
            createdAtMs: now,
            stableHelperPath: stableDisplayNotifyPath,
            files: [
                IntegrationFileChange(
                    targetPath: display,
                    changeKind: changeKind,
                    backupPath: backupDisplayPath,
                    unifiedDiff: diff,
                    preservesExistingEntries: true
                )
            ],
            requiresUserTrustStep: false,
            trustInstruction: nil,
            bridgeNote: nil,
            expectedConnectionId: "",
            handshakeRequired: false,
            warnings: []
        )

        storePendingPlan(PendingPlan(
            plan: plan,
            harness: harness,
            operation: .uninstall,
            relativePath: relativePath,
            snapshot: snapshot,
            targetMode: snapshot.mode,
            newData: isUnchanged ? nil : removal.newData,
            backupId: backupId,
            restoreRecord: nil,
            isIdempotentNoOp: isUnchanged,
            rotatedGeneration: (!isUnchanged || currentRecord.connectionId != nil),
            previousConnectionId: currentRecord.connectionId,
            createdAtMs: now
        ))
        return plan
    }

    public func previewRestore(backupId: String) throws -> IntegrationPlan {
        guard Self.isValidConnectionId(backupId) else {
            throw HookInstallerError.backupNotFound(backupId)
        }
        guard let backupRecord = findBackupRecord(backupId: backupId) else {
            throw HookInstallerError.backupNotFound(backupId)
        }
        let relativePath = try requireSevenTool(backupRecord.harness)
        let display = displayPath(forRelative: relativePath)
        let backupBytes = try readValidatedBackupBytes(record: backupRecord)
        let maxBytes = (backupRecord.harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
        let currentSnapshot = try readValidatedSnapshot(
            relativePath: relativePath,
            maxBytes: maxBytes,
            acquireLock: false
        )

        // Refuse restore if target changed since our backup was applied (protects later user edits).
        if let expectedSHA = backupRecord.postApplySHA256 {
            if currentSnapshot.existed, currentSnapshot.revision?.sha256 != expectedSHA {
                throw HookInstallerError.concurrentModification(
                    displayPath: display,
                    detail: "File was modified after the backup was created; refusing to overwrite later changes."
                )
            }
            if !currentSnapshot.existed && backupRecord.postApplyExisted != false {
                throw HookInstallerError.concurrentModification(
                    displayPath: display,
                    detail: "File was removed after the backup was created."
                )
            }
        } else if backupRecord.postApplyExisted == false && currentSnapshot.existed {
            throw HookInstallerError.concurrentModification(
                displayPath: display,
                detail: "A new file exists at target; refusing to overwrite it."
            )
        }

        let oldText = currentSnapshot.rawData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let newText = backupBytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let now = config.nowMs()
        let planId = "plan_\(AuthTokenManager.generateHexToken(byteCount: 8))"
        let changeKind: IntegrationFileChange.ChangeKind
        if let restoreData = backupBytes {
            changeKind = currentSnapshot.existed ? .modify : .create
            _ = restoreData
        } else {
            changeKind = currentSnapshot.existed ? .delete : .unchanged
        }
        let isUnchanged = (currentSnapshot.rawData == backupBytes && currentSnapshot.existed == backupRecord.originalExisted)
        let diff = isUnchanged
            ? ""
            : Self.makeUnifiedDiff(
                oldText: oldText,
                newText: newText,
                displayPath: display,
                homePath: canonicalHomeURL.path
            )

        let plan = IntegrationPlan(
            planId: planId,
            harness: backupRecord.harness,
            operation: .uninstall,
            createdAtMs: now,
            stableHelperPath: stableDisplayNotifyPath,
            files: [
                IntegrationFileChange(
                    targetPath: display,
                    changeKind: isUnchanged ? .unchanged : changeKind,
                    backupPath: backupRecord.backupDisplayPath,
                    unifiedDiff: diff,
                    preservesExistingEntries: true
                )
            ],
            requiresUserTrustStep: false,
            trustInstruction: nil,
            bridgeNote: nil,
            expectedConnectionId: "",
            handshakeRequired: false,
            warnings: ["Restoring backup \(backupRecord.backupId)."]
        )

        let restoreMode = backupRecord.originalMode ?? ((backupRecord.harness == .openCode) ? 0o644 : 0o600)
        storePendingPlan(PendingPlan(
            plan: plan,
            harness: backupRecord.harness,
            operation: .uninstall,
            relativePath: relativePath,
            snapshot: currentSnapshot,
            targetMode: restoreMode,
            newData: isUnchanged ? nil : backupBytes,
            backupId: nil,
            restoreRecord: backupRecord,
            isIdempotentNoOp: isUnchanged,
            rotatedGeneration: true,
            previousConnectionId: currentConnection(for: backupRecord.harness).connectionId,
            createdAtMs: now
        ))
        return plan
    }

    // MARK: - Apply, Disconnect, Uninstall All & Restore

    public func apply(planId: String) throws -> IntegrationApplyResult {
        let pending = try takePendingPlan(planId: planId)
        let (result, changeEvent, _) = try executePendingPlan(pending, rollbackOnPostFailure: true)
        if let changeEvent {
            notifyObservers([changeEvent])
        }
        return result
    }

    public func disconnect(harness: HarnessID) throws -> IntegrationApplyResult {
        let plan = try previewUninstall(for: harness)
        return try apply(planId: plan.planId)
    }

    public func restoreBackup(backupId: String) throws -> IntegrationApplyResult {
        let plan = try previewRestore(backupId: backupId)
        return try apply(planId: plan.planId)
    }

    /// Removes managed hooks across all seven tools atomically per file, with reverse-order rollback
    /// covering both the current failing item and all prior committed items without overwriting
    /// concurrent external modifications or publishing rolled-back notifications/generations.
    public func uninstallAll() -> HookBatchResult {
        var journal: [CommitJournalEntry] = []
        var results: [IntegrationApplyResult] = []
        var pendingEvents: [HookConnectionChangeEvent] = []

        for harness in HarnessID.sevenTools {
            do {
                let plan = try previewUninstall(for: harness)
                let pending = try takePendingPlan(planId: plan.planId)
                let (res, event, entry) = try executePendingPlan(pending, rollbackOnPostFailure: false)
                results.append(res)
                if let event { pendingEvents.append(event) }
                if let entry { journal.append(entry) }
            } catch let postFailure as PostCommitFailure {
                journal.append(postFailure.journalEntry)
                let report = rollback(journal: journal)
                let rolledBackSet = Set(report.rolledBackHarnesses)
                let survivingResults = results.filter { !rolledBackSet.contains($0.harness) }
                let errText = (postFailure.underlying as? HookInstallerError)?.description
                    ?? redactPath(postFailure.underlying.localizedDescription)
                let message = Self.formatBatchErrorMessage(
                    harness: harness,
                    underlying: errText,
                    report: report
                )
                return HookBatchResult(
                    results: survivingResults,
                    rolledBackHarnesses: report.rolledBackHarnesses,
                    rollbackSkippedConcurrentChanges: report.skippedConcurrentPaths,
                    rollbackFailedPaths: report.failedPaths,
                    retainedBackupPaths: report.retainedBackupPaths,
                    errorMessage: message
                )
            } catch {
                let report = rollback(journal: journal)
                let rolledBackSet = Set(report.rolledBackHarnesses)
                let survivingResults = results.filter { !rolledBackSet.contains($0.harness) }
                let errText = (error as? HookInstallerError)?.description ?? redactPath(error.localizedDescription)
                let message = Self.formatBatchErrorMessage(
                    harness: harness,
                    underlying: errText,
                    report: report
                )
                return HookBatchResult(
                    results: survivingResults,
                    rolledBackHarnesses: report.rolledBackHarnesses,
                    rollbackSkippedConcurrentChanges: report.skippedConcurrentPaths,
                    rollbackFailedPaths: report.failedPaths,
                    retainedBackupPaths: report.retainedBackupPaths,
                    errorMessage: message
                )
            }
        }

        notifyObservers(pendingEvents)
        return HookBatchResult(
            results: results,
            rolledBackHarnesses: [],
            rollbackSkippedConcurrentChanges: [],
            rollbackFailedPaths: [],
            retainedBackupPaths: [],
            errorMessage: nil
        )
    }

    private static func formatBatchErrorMessage(
        harness: HarnessID,
        underlying: String,
        report: RollbackReport
    ) -> String {
        var parts = ["Failed while uninstalling \(harness.rawValue): \(underlying)"]
        if !report.skippedConcurrentPaths.isEmpty {
            parts.append("rollback skipped concurrently modified file(s): \(report.skippedConcurrentPaths.joined(separator: ", "))")
        }
        if !report.failedPaths.isEmpty {
            parts.append("rollback failed for: \(report.failedPaths.joined(separator: ", "))")
        }
        if !report.retainedBackupPaths.isEmpty {
            parts.append("retained recoverable backup(s): \(report.retainedBackupPaths.joined(separator: ", "))")
        }
        return parts.joined(separator: "; ")
    }

    private func executePendingPlan(
        _ pending: PendingPlan,
        rollbackOnPostFailure: Bool
    ) throws -> (IntegrationApplyResult, HookConnectionChangeEvent?, CommitJournalEntry?) {
        let now = config.nowMs()
        if now - pending.createdAtMs > config.planTTLMs {
            throw HookInstallerError.planExpired(pending.plan.planId)
        }

        let display = displayPath(forRelative: pending.relativePath)

        // Idempotent no-op install: still lock and verify target hasn't drifted since preview.
        if pending.isIdempotentNoOp {
            let maxBytes = (pending.harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
            let current = try readValidatedSnapshot(
                relativePath: pending.relativePath,
                maxBytes: maxBytes,
                acquireLock: true
            )
            try verifySnapshotMatches(expected: pending.snapshot, actual: current, displayPath: display)

            let prevRecord = currentConnection(for: pending.harness)
            if pending.operation == .uninstall && prevRecord.connectionId != nil {
                // Disconnecting an already-clean config still rotates generation and retires old ID.
                let updated = rotateAndDisconnectRecordLocked(for: pending.harness, note: nil)
                let event = HookConnectionChangeEvent(
                    harness: pending.harness,
                    previous: prevRecord,
                    current: updated,
                    reason: .disconnected,
                    changedAtMs: now
                )
                return (
                    IntegrationApplyResult(
                        planId: pending.plan.planId,
                        harness: pending.harness,
                        operation: pending.operation,
                        applied: true,
                        backupPaths: [],
                        connectionState: .notConnected,
                        expectedConnectionId: nil,
                        errorMessage: nil
                    ),
                    event,
                    nil
                )
            }

            let effectiveState: ConnectionState
            if pending.operation == .install {
                // Keep .connected ONLY if previously verified for this exact connection_id!
                if prevRecord.connectionId == pending.plan.expectedConnectionId,
                   prevRecord.state == .connected,
                   prevRecord.snapshot.isHandshakeVerified {
                    effectiveState = .connected
                } else {
                    effectiveState = .pendingHandshake
                }
            } else {
                effectiveState = .notConnected
            }

            let unchangedEvent = HookConnectionChangeEvent(
                harness: pending.harness,
                previous: prevRecord,
                current: prevRecord,
                reason: .idempotentUnchanged,
                changedAtMs: now
            )
            return (
                IntegrationApplyResult(
                    planId: pending.plan.planId,
                    harness: pending.harness,
                    operation: pending.operation,
                    applied: false,
                    backupPaths: [],
                    connectionState: effectiveState,
                    expectedConnectionId: pending.operation == .install ? pending.plan.expectedConnectionId : nil,
                    errorMessage: nil
                ),
                unchangedEvent,
                nil
            )
        }

        // Re-validate helper right before applying an install plan.
        if pending.operation == .install && pending.restoreRecord == nil {
            try validateStableHelperLocation()
        }

        // Open and lock parent directory safely (creating missing parent dirs with 0700 only when writing).
        let shouldCreateParents = (pending.newData != nil)
        let components = pending.relativePath.split(separator: "/").map(String.init)
        guard components.count >= 2 else {
            throw HookInstallerError.configConflict(displayPath: display, detail: "Unexpected target path depth.")
        }
        let dirComponents = Array(components.dropLast())
        let fileName = components.last!

        let (parentFD, parentDisplay) = try openDirectoryChain(
            components: dirComponents,
            createIfMissing: shouldCreateParents
        )
        defer { close(parentFD) }

        var pendingRollbackEntry: CommitJournalEntry? = nil
        var deferredError: Error? = nil

        let outcome: (IntegrationApplyResult, HookConnectionChangeEvent?, CommitJournalEntry?)? = {
            do {
                return try withDirectoryLock(dirFD: parentFD, displayPath: parentDisplay) {
                    // Check parent dir identity didn't swap since preview.
                    if let expDev = pending.snapshot.parentDirDevice,
                       let expIno = pending.snapshot.parentDirInode {
                        var pst = stat()
                        guard fstat(parentFD, &pst) == 0 else {
                            throw HookInstallerError.ioFailure(operation: "fstat_parent", errnoCode: errno)
                        }
                        if UInt64(pst.st_dev) != expDev || UInt64(pst.st_ino) != expIno {
                            throw HookInstallerError.concurrentModification(
                                displayPath: parentDisplay,
                                detail: "Parent directory was replaced after preview."
                            )
                        }
                    }

                    // Re-read target strictly under flock and verify exact revision + sha256 + mode + owner + nlink.
                    let maxBytes = (pending.harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
                    let liveSnapshot = try readValidatedSnapshotInDir(
                        dirFD: parentFD,
                        fileName: fileName,
                        displayPath: display,
                        maxBytes: maxBytes,
                        parentDirFDForStats: parentFD
                    )
                    try verifySnapshotMatches(expected: pending.snapshot, actual: liveSnapshot, displayPath: display)

                    // Write private raw-byte backup BEFORE modifying the target file.
                    var backupRecord: HookBackupRecord? = nil
                    var backupPaths: [String] = []
                    if pending.restoreRecord == nil, liveSnapshot.existed, let rawData = liveSnapshot.rawData, let backupId = pending.backupId {
                        let saved = try writePrivateBackup(
                            backupId: backupId,
                            harness: pending.harness,
                            targetDisplayPath: display,
                            operation: pending.operation,
                            rawData: rawData,
                            originalMode: liveSnapshot.mode,
                            createdAtMs: now
                        )
                        backupRecord = saved
                        backupPaths.append(saved.backupDisplayPath)
                    } else if let restore = pending.restoreRecord {
                        backupPaths.append(restore.backupDisplayPath)
                    }

                    // Optional fault seam right before atomic replace/unlink.
                    try faultHooks?.beforeAtomicReplace?(pending.harness)

                    // Same-directory atomic replace (or unlink for OpenCode plugin uninstall / restore-to-absent).
                    let postRevision: FileRevision?
                    let postExisted: Bool
                    if let newData = pending.newData {
                        postRevision = try atomicReplaceFile(
                            dirFD: parentFD,
                            fileName: fileName,
                            displayPath: display,
                            data: newData,
                            mode: pending.targetMode,
                            expectedSnapshot: liveSnapshot
                        )
                        postExisted = true
                    } else {
                        try unlinkVerifiedTarget(
                            dirFD: parentFD,
                            fileName: fileName,
                            displayPath: display,
                            expectedSnapshot: liveSnapshot
                        )
                        postRevision = nil
                        postExisted = false
                    }

                    let prevRecord = currentConnection(for: pending.harness)
                    let journalEntry = CommitJournalEntry(
                        harness: pending.harness,
                        relativePath: pending.relativePath,
                        preSnapshot: liveSnapshot,
                        postExisted: postExisted,
                        postRevision: postRevision,
                        previousRecord: prevRecord,
                        backupDisplayPath: backupPaths.first
                    )

                    do {
                        try faultHooks?.afterAtomicReplaceBeforeFinalize?(pending.harness)

                        if var saved = backupRecord {
                            saved.postApplySHA256 = postRevision?.sha256
                            saved.postApplyDevice = postRevision?.device
                            saved.postApplyInode = postRevision?.inode
                            saved.postApplyExisted = postExisted
                            try writeBackupMetadata(saved)
                        }

                        // Persist connection state before committing in-memory records.
                        let (nextRecord, reason) = try updateRecordAfterCommit(
                            pending: pending,
                            postRevision: postRevision,
                            nowMs: now
                        )
                        let event = HookConnectionChangeEvent(
                            harness: pending.harness,
                            previous: prevRecord,
                            current: nextRecord,
                            reason: reason,
                            changedAtMs: now
                        )
                        let result = IntegrationApplyResult(
                            planId: pending.plan.planId,
                            harness: pending.harness,
                            operation: pending.operation,
                            applied: true,
                            backupPaths: backupPaths,
                            connectionState: nextRecord.state,
                            expectedConnectionId: nextRecord.connectionId,
                            errorMessage: nil
                        )
                        return (result, event, journalEntry)
                    } catch {
                        pendingRollbackEntry = journalEntry
                        deferredError = error
                        return nil
                    }
                }
            } catch {
                deferredError = error
                return nil
            }
        }()

        // Execute rollback strictly OUTSIDE parentFD's flock to avoid BSD per-open-fd flock deadlock.
        if let outcome {
            return outcome
        }
        if let entry = pendingRollbackEntry {
            let underlying = deferredError ?? HookInstallerError.ioFailure(operation: "apply", errnoCode: EIO)
            if rollbackOnPostFailure {
                let report = rollback(journal: [entry])
                if !report.skippedConcurrentPaths.isEmpty || !report.failedPaths.isEmpty {
                    var details: [String] = []
                    if !report.skippedConcurrentPaths.isEmpty {
                        details.append("skipped concurrently modified file(s): \(report.skippedConcurrentPaths.joined(separator: ", "))")
                    }
                    if !report.failedPaths.isEmpty {
                        details.append("failed path(s): \(report.failedPaths.joined(separator: ", "))")
                    }
                    if !report.retainedBackupPaths.isEmpty {
                        details.append("retained recoverable backup(s): \(report.retainedBackupPaths.joined(separator: ", "))")
                    }
                    throw HookInstallerError.rollbackFailed(
                        detail: "Post-write step failed and rollback incomplete (\(details.joined(separator: "; ")))"
                    )
                }
                throw underlying
            }
            throw PostCommitFailure(underlying: underlying, journalEntry: entry)
        }
        throw deferredError ?? HookInstallerError.ioFailure(operation: "apply", errnoCode: EIO)
    }

    private func rollback(journal: [CommitJournalEntry]) -> RollbackReport {
        var rolledBack: [HarnessID] = []
        var skipped: [String] = []
        var failed: [String] = []
        var retainedBackups: [String] = []

        func retainBackup(_ entry: CommitJournalEntry) {
            if let bak = entry.backupDisplayPath, !retainedBackups.contains(bak) {
                retainedBackups.append(bak)
            }
        }

        for entry in journal.reversed() {
            faultHooks?.onRollbackOrder?(entry.harness)
            let display = displayPath(forRelative: entry.relativePath)
            let parts = entry.relativePath.split(separator: "/").map(String.init)
            guard parts.count >= 2 else {
                failed.append(display)
                retainBackup(entry)
                continue
            }
            let dirParts = Array(parts.dropLast())
            let fileName = parts.last!

            do {
                try faultHooks?.beforeRollbackVerify?(entry.harness)
                let (dirFD, dirDisplay) = try openDirectoryChain(components: dirParts, createIfMissing: false)
                defer { close(dirFD) }

                let restored = try withDirectoryLock(dirFD: dirFD, displayPath: dirDisplay) { () -> Bool in
                    let maxBytes = (entry.harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
                    let live = try readValidatedSnapshotInDir(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: display,
                        maxBytes: maxBytes,
                        parentDirFDForStats: dirFD
                    )

                    // Only roll back if the on-disk file still matches OUR exact post-apply state!
                    if entry.postExisted {
                        guard live.existed,
                              let liveRev = live.revision,
                              let postRev = entry.postRevision,
                              liveRev.device == postRev.device,
                              liveRev.inode == postRev.inode,
                              liveRev.mode == postRev.mode,
                              liveRev.sha256 == postRev.sha256 else {
                            return false
                        }
                    } else {
                        guard !live.existed else {
                            return false
                        }
                    }

                    if entry.preSnapshot.existed, let oldData = entry.preSnapshot.rawData {
                        _ = try atomicReplaceFile(
                            dirFD: dirFD,
                            fileName: fileName,
                            displayPath: display,
                            data: oldData,
                            mode: entry.preSnapshot.mode,
                            expectedSnapshot: live
                        )
                    } else if live.existed {
                        try unlinkVerifiedTarget(
                            dirFD: dirFD,
                            fileName: fileName,
                            displayPath: display,
                            expectedSnapshot: live
                        )
                    }
                    return true
                }

                if restored {
                    try restoreConnectionRecord(entry.previousRecord, harness: entry.harness)
                    rolledBack.append(entry.harness)
                } else {
                    skipped.append(display)
                    retainBackup(entry)
                }
            } catch {
                failed.append(display)
                retainBackup(entry)
            }
        }
        return RollbackReport(
            rolledBackHarnesses: rolledBack,
            skippedConcurrentPaths: skipped,
            failedPaths: failed,
            retainedBackupPaths: retainedBackups
        )
    }

    private func restoreConnectionRecord(_ previousRecord: HookConnectionRecord, harness: HarnessID) throws {
        lock.lock()
        var nextRecords = records
        nextRecords[harness] = previousRecord
        if config.persistConnectionState {
            do {
                try writePersistedConnectionRecordsLocked(nextRecords)
            } catch {
                records = nextRecords
                lock.unlock()
                throw error
            }
        }
        records = nextRecords
        lock.unlock()
    }

    private func updateRecordAfterCommit(
        pending: PendingPlan,
        postRevision: FileRevision?,
        nowMs: Int64
    ) throws -> (HookConnectionRecord, HookConnectionChangeReason) {
        lock.lock()
        defer { lock.unlock() }

        let previous = records[pending.harness] ?? HookConnectionRecord(harness: pending.harness)
        var current = previous

        if let prevId = previous.connectionId, !prevId.isEmpty, prevId != pending.plan.expectedConnectionId {
            appendRetiredId(prevId, into: &current)
        }
        if let prevPlanId = pending.previousConnectionId, !prevPlanId.isEmpty, prevPlanId != pending.plan.expectedConnectionId {
            appendRetiredId(prevPlanId, into: &current)
        }

        current.generation &+= 1
        current.errorCode = nil

        let reason: HookConnectionChangeReason
        if pending.restoreRecord != nil {
            current.state = .notConnected
            current.connectionId = nil
            current.hookWrittenAtMs = nil
            current.lastHandshakeAtMs = nil
            current.configSHA256 = postRevision?.sha256
            current.note = "Restored from backup."
            reason = .restored
        } else if pending.operation == .uninstall {
            current.state = .notConnected
            current.connectionId = nil
            current.hookWrittenAtMs = nil
            current.lastHandshakeAtMs = nil
            current.configSHA256 = postRevision?.sha256
            current.note = nil
            reason = .disconnected
        } else {
            current.state = .pendingHandshake
            current.connectionId = pending.plan.expectedConnectionId
            current.hookWrittenAtMs = nowMs
            current.lastHandshakeAtMs = nil
            current.configSHA256 = postRevision?.sha256
            current.note = pending.harness.trustInstruction ?? pending.plan.bridgeNote
            reason = (previous.connectionId != nil)
                ? .reconnectedPendingHandshake
                : .installedPendingHandshake
        }

        var nextRecords = records
        nextRecords[pending.harness] = current
        if config.persistConnectionState {
            try faultHooks?.beforePersistConnectionState?(pending.harness)
            try writePersistedConnectionRecordsLocked(nextRecords)
        }
        records = nextRecords
        return (current, reason)
    }

    private func rotateAndDisconnectRecordLocked(for harness: HarnessID, note: String?) -> HookConnectionRecord {
        lock.lock()
        defer { lock.unlock() }
        var current = records[harness] ?? HookConnectionRecord(harness: harness)
        if let prevId = current.connectionId, !prevId.isEmpty {
            appendRetiredId(prevId, into: &current)
        }
        current.generation &+= 1
        current.state = .notConnected
        current.connectionId = nil
        current.hookWrittenAtMs = nil
        current.lastHandshakeAtMs = nil
        current.errorCode = nil
        current.note = note
        records[harness] = current
        persistConnectionRecordsLocked()
        return current
    }

    private func appendRetiredId(_ id: String, into record: inout HookConnectionRecord) {
        if !record.retiredConnectionIds.contains(id) {
            record.retiredConnectionIds.append(id)
            if record.retiredConnectionIds.count > Self.maxRetiredIds {
                record.retiredConnectionIds.removeFirst(record.retiredConnectionIds.count - Self.maxRetiredIds)
            }
        }
    }

    private func mintFreshConnectionId(
        excluding record: HookConnectionRecord,
        alsoExcluding extra: Set<String> = []
    ) -> String {
        for _ in 0..<16 {
            let candidate = config.connectionIdGenerator()
            if Self.isValidConnectionId(candidate),
               candidate != record.connectionId,
               !record.retiredConnectionIds.contains(candidate),
               !extra.contains(candidate) {
                return candidate
            }
        }
        return "conn_\(AuthTokenManager.generateHexToken(byteCount: 16))"
    }

    private func storePendingPlan(_ pending: PendingPlan) {
        lock.lock()
        defer { lock.unlock() }
        let now = config.nowMs()
        pendingPlans = pendingPlans.filter { now - $0.value.createdAtMs <= config.planTTLMs }
        if pendingPlans.count >= Self.maxPendingPlans,
           let oldest = pendingPlans.min(by: { $0.value.createdAtMs < $1.value.createdAtMs })?.key {
            pendingPlans.removeValue(forKey: oldest)
        }
        pendingPlans[pending.plan.planId] = pending
    }

    private func takePendingPlan(planId: String) throws -> PendingPlan {
        lock.lock()
        defer { lock.unlock() }
        if consumedPlanIds.contains(planId) {
            throw HookInstallerError.planAlreadyApplied(planId)
        }
        guard let pending = pendingPlans.removeValue(forKey: planId) else {
            throw HookInstallerError.planNotFound(planId)
        }
        consumedPlanIds.insert(planId)
        if consumedPlanIds.count > 256 {
            consumedPlanIds.removeFirst()
        }
        return pending
    }

    // MARK: - Helper Validation (Production Stable Path Only)

    private func validateStableHelperLocation() throws {
        guard config.requireInstalledHelper else { return }

        let binComponents = [".local", "share", "orca-pet-stage", "bin"]
        let (dirFD, _) = try openDirectoryChainOrHelperError(components: binComponents)
        defer { close(dirFD) }

        for name in ["notify-stage.sh", "StageHelper"] {
            let display = "~/\(binComponents.joined(separator: "/"))/\(name)"
            var st = stat()
            let rc = name.withCString { cName in fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) }
            guard rc == 0 else {
                if errno == ENOENT {
                    throw HookInstallerError.helperMissing(displayPath: display)
                }
                throw HookInstallerError.ioFailure(operation: "fstatat_helper", errnoCode: errno)
            }
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFLNK {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: "symlink rejected")
            }
            if ftype != S_IFREG {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: "not a regular file")
            }
            if st.st_uid != config.expectedUID {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: "owner uid mismatch")
            }
            if st.st_nlink > 1 {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: "hardlink rejected")
            }
            let perm = UInt16(st.st_mode & 0o777)
            if (perm & 0o022) != 0 {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: String(format: "writable mode 0%o", perm))
            }
            if (perm & 0o100) == 0 {
                throw HookInstallerError.helperInsecure(displayPath: display, reason: "not executable by owner")
            }
        }
    }

    private func openDirectoryChainOrHelperError(components: [String]) throws -> (Int32, String) {
        do {
            return try openDirectoryChain(components: components, createIfMissing: false)
        } catch let err as HookInstallerError {
            if case .notDirectory(let p) = err {
                throw HookInstallerError.helperMissing(displayPath: p)
            }
            if case .ioFailure(let op, let code) = err, op == "openat_dir", code == ENOENT {
                throw HookInstallerError.helperMissing(displayPath: stableDisplayNotifyPath)
            }
            throw err
        }
    }

    // MARK: - Secure Directory-FD Traversal & Atomic File IO

    private func openHomeFD() throws -> Int32 {
        let fd = open(canonicalHomeURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw HookInstallerError.symlinkRejected(displayPath: "~")
            }
            throw HookInstallerError.ioFailure(operation: "open_home", errnoCode: err)
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw HookInstallerError.ioFailure(operation: "fstat_home", errnoCode: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw HookInstallerError.notDirectory(displayPath: "~")
        }
        guard st.st_uid == config.expectedUID else {
            let owner = st.st_uid
            close(fd)
            throw HookInstallerError.ownershipMismatch(displayPath: "~", ownerUID: owner, expectedUID: config.expectedUID)
        }
        let perm = UInt16(st.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            close(fd)
            throw HookInstallerError.insecurePermissions(displayPath: "~", mode: perm)
        }
        return fd
    }

    private func openDirectoryChain(
        components: [String],
        createIfMissing: Bool,
        hardenCreatedTo0700: Bool = true
    ) throws -> (Int32, String) {
        var currentFD = try openHomeFD()
        var walked: [String] = []

        for component in components {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("/"), !component.contains("\0") else {
                close(currentFD)
                throw HookInstallerError.configConflict(displayPath: "~", detail: "Unsafe path component rejected.")
            }
            walked.append(component)
            let display = "~/\(walked.joined(separator: "/"))"

            var nextFD = component.withCString { cName in
                openat(currentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 {
                let err = errno
                if err == ENOENT && createIfMissing {
                    let mode: mode_t = hardenCreatedTo0700 ? 0o700 : 0o755
                    let mkRC = component.withCString { cName in mkdirat(currentFD, cName, mode) }
                    if mkRC != 0 && errno != EEXIST {
                        let mkErr = errno
                        close(currentFD)
                        throw HookInstallerError.ioFailure(operation: "mkdirat", errnoCode: mkErr)
                    }
                    nextFD = component.withCString { cName in
                        openat(currentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                }
            }
            if nextFD < 0 {
                let err = errno
                var lst = stat()
                let statRC = component.withCString { cName in
                    fstatat(currentFD, cName, &lst, AT_SYMLINK_NOFOLLOW)
                }
                close(currentFD)
                if err == ELOOP || (statRC == 0 && (lst.st_mode & S_IFMT) == S_IFLNK) {
                    throw HookInstallerError.symlinkRejected(displayPath: display)
                }
                if err == ENOTDIR {
                    throw HookInstallerError.notDirectory(displayPath: display)
                }
                throw HookInstallerError.ioFailure(operation: "openat_dir", errnoCode: err)
            }

            var st = stat()
            guard fstat(nextFD, &st) == 0 else {
                let err = errno
                close(nextFD)
                close(currentFD)
                throw HookInstallerError.ioFailure(operation: "fstat_dir", errnoCode: err)
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                close(nextFD)
                close(currentFD)
                throw HookInstallerError.notDirectory(displayPath: display)
            }
            guard st.st_uid == config.expectedUID else {
                let owner = st.st_uid
                close(nextFD)
                close(currentFD)
                throw HookInstallerError.ownershipMismatch(displayPath: display, ownerUID: owner, expectedUID: config.expectedUID)
            }
            let perm = UInt16(st.st_mode & 0o777)
            if (perm & 0o022) != 0 {
                close(nextFD)
                close(currentFD)
                throw HookInstallerError.insecurePermissions(displayPath: display, mode: perm)
            }

            close(currentFD)
            currentFD = nextFD
        }

        return (currentFD, "~/\(walked.joined(separator: "/"))")
    }

    private func invokeFlock(_ fd: Int32, _ op: Int32) -> (Int32, Int32) {
        if let override = faultHooks?.flockOverride {
            return override(fd, op)
        }
        let rc = flock(fd, op)
        return (rc, rc == 0 ? 0 : errno)
    }

    private func withDirectoryLock<T>(dirFD: Int32, displayPath: String, _ body: () throws -> T) throws -> T {
        var retries = 0
        while true {
            let (rc, err) = invokeFlock(dirFD, LOCK_EX)
            if rc == 0 {
                break
            }
            if err == EINTR {
                retries += 1
                if retries > Self.maxFlockEINTRRetries {
                    throw HookInstallerError.ioFailure(operation: "flock_ex_eintr", errnoCode: EINTR)
                }
                continue
            }
            throw HookInstallerError.ioFailure(operation: "flock_ex", errnoCode: err)
        }
        defer {
            _ = invokeFlock(dirFD, LOCK_UN)
        }
        return try body()
    }

    private func readValidatedSnapshot(
        relativePath: String,
        maxBytes: Int,
        acquireLock: Bool
    ) throws -> FileSnapshot {
        let display = displayPath(forRelative: relativePath)
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.count >= 2 else {
            throw HookInstallerError.configConflict(displayPath: display, detail: "Invalid relative target path.")
        }
        let dirComponents = Array(components.dropLast())
        let fileName = components.last!

        let dirFD: Int32
        do {
            (dirFD, _) = try openDirectoryChain(components: dirComponents, createIfMissing: false)
        } catch let err as HookInstallerError {
            if case .ioFailure(let op, let code) = err, op == "openat_dir", code == ENOENT {
                return FileSnapshot(
                    existed: false,
                    revision: nil,
                    rawData: nil,
                    mode: 0o600,
                    parentDirDevice: nil,
                    parentDirInode: nil
                )
            }
            throw err
        }
        defer { close(dirFD) }

        if acquireLock {
            return try withDirectoryLock(dirFD: dirFD, displayPath: display) {
                try readValidatedSnapshotInDir(
                    dirFD: dirFD,
                    fileName: fileName,
                    displayPath: display,
                    maxBytes: maxBytes,
                    parentDirFDForStats: dirFD
                )
            }
        }
        return try readValidatedSnapshotInDir(
            dirFD: dirFD,
            fileName: fileName,
            displayPath: display,
            maxBytes: maxBytes,
            parentDirFDForStats: dirFD
        )
    }

    private func readValidatedSnapshotInDir(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        maxBytes: Int,
        parentDirFDForStats: Int32
    ) throws -> FileSnapshot {
        var pst = stat()
        guard fstat(parentDirFDForStats, &pst) == 0 else {
            throw HookInstallerError.ioFailure(operation: "fstat_parent", errnoCode: errno)
        }
        let parentDev = UInt64(pst.st_dev)
        let parentIno = UInt64(pst.st_ino)

        var lst = stat()
        let statRC = fileName.withCString { cName in
            fstatat(dirFD, cName, &lst, AT_SYMLINK_NOFOLLOW)
        }
        if statRC != 0 {
            let err = errno
            if err == ENOENT {
                return FileSnapshot(
                    existed: false,
                    revision: nil,
                    rawData: nil,
                    mode: 0o600,
                    parentDirDevice: parentDev,
                    parentDirInode: parentIno
                )
            }
            throw HookInstallerError.ioFailure(operation: "fstatat_target", errnoCode: err)
        }

        let fileType = lst.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw HookInstallerError.symlinkRejected(displayPath: displayPath)
        }
        if fileType != S_IFREG {
            throw HookInstallerError.notRegularFile(displayPath: displayPath)
        }
        if lst.st_uid != config.expectedUID {
            throw HookInstallerError.ownershipMismatch(displayPath: displayPath, ownerUID: lst.st_uid, expectedUID: config.expectedUID)
        }
        if lst.st_nlink > 1 {
            throw HookInstallerError.hardlinkRejected(displayPath: displayPath, linkCount: Int(lst.st_nlink))
        }
        let perm = UInt16(lst.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            throw HookInstallerError.insecurePermissions(displayPath: displayPath, mode: perm)
        }
        if lst.st_size > off_t(maxBytes) {
            throw HookInstallerError.fileTooLarge(displayPath: displayPath, size: Int64(lst.st_size), maxBytes: maxBytes)
        }

        let fd = fileName.withCString { cName in
            openat(dirFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw HookInstallerError.symlinkRejected(displayPath: displayPath)
            }
            if err == ENOENT {
                throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "File disappeared during read.")
            }
            throw HookInstallerError.ioFailure(operation: "openat_read", errnoCode: err)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw HookInstallerError.ioFailure(operation: "fstat_read", errnoCode: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw HookInstallerError.notRegularFile(displayPath: displayPath)
        }
        guard st.st_uid == config.expectedUID else {
            throw HookInstallerError.ownershipMismatch(displayPath: displayPath, ownerUID: st.st_uid, expectedUID: config.expectedUID)
        }
        guard st.st_nlink == 1 else {
            throw HookInstallerError.hardlinkRejected(displayPath: displayPath, linkCount: Int(st.st_nlink))
        }
        let fdPerm = UInt16(st.st_mode & 0o777)
        guard (fdPerm & 0o022) == 0 else {
            throw HookInstallerError.insecurePermissions(displayPath: displayPath, mode: fdPerm)
        }
        guard st.st_dev == lst.st_dev && st.st_ino == lst.st_ino else {
            throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "File was swapped during read.")
        }

        let data = try Self.readAllBytes(fd: fd, maxBytes: maxBytes)
        _ = fstat(fd, &st)
        let rev = SecureConfigFileIO.makeRevision(stat: st, data: data)
        return FileSnapshot(
            existed: true,
            revision: rev,
            rawData: data,
            mode: fdPerm,
            parentDirDevice: parentDev,
            parentDirInode: parentIno
        )
    }

    private func verifySnapshotMatches(
        expected: FileSnapshot,
        actual: FileSnapshot,
        displayPath: String
    ) throws {
        if expected.existed != actual.existed {
            throw HookInstallerError.concurrentModification(
                displayPath: displayPath,
                detail: expected.existed ? "File was removed after preview." : "File was created after preview."
            )
        }
        if expected.existed {
            guard let expRev = expected.revision, let actRev = actual.revision else {
                throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "Revision missing.")
            }
            guard expRev.device == actRev.device,
                  expRev.inode == actRev.inode,
                  expRev.mode == actRev.mode,
                  expRev.sha256 == actRev.sha256 else {
                throw HookInstallerError.concurrentModification(
                    displayPath: displayPath,
                    detail: "File content, inode, or permissions changed after preview."
                )
            }
        }
    }

    private func atomicReplaceFile(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        data: Data,
        mode: UInt16,
        expectedSnapshot: FileSnapshot
    ) throws -> FileRevision {
        var tempName = ""
        var tempFD: Int32 = -1
        for _ in 0..<8 {
            let candidate = ".\(fileName).tmp.\(AuthTokenManager.generateHexToken(byteCount: 8))"
            let fd = candidate.withCString { cName in
                openat(dirFD, cName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(mode))
            }
            if fd >= 0 {
                tempName = candidate
                tempFD = fd
                break
            }
            if errno != EEXIST {
                throw HookInstallerError.ioFailure(operation: "openat_temp", errnoCode: errno)
            }
        }
        guard tempFD >= 0 else {
            throw HookInstallerError.ioFailure(operation: "openat_temp_exhausted", errnoCode: EEXIST)
        }

        var tempLinked = true
        defer {
            if tempFD >= 0 { close(tempFD) }
            if tempLinked {
                _ = tempName.withCString { cName in unlinkat(dirFD, cName, 0) }
            }
        }

        guard fchmod(tempFD, mode_t(mode)) == 0 else {
            throw HookInstallerError.ioFailure(operation: "fchmod_temp", errnoCode: errno)
        }
        try Self.writeAllBytes(fd: tempFD, data: data)
        guard fsync(tempFD) == 0 else {
            throw HookInstallerError.ioFailure(operation: "fsync_temp", errnoCode: errno)
        }
        close(tempFD)
        tempFD = -1

        // Re-check target right before renameat.
        try reverifyTargetBeforeMutation(dirFD: dirFD, fileName: fileName, displayPath: displayPath, expected: expectedSnapshot)

        let rc = tempName.withCString { cTemp in
            fileName.withCString { cDest in renameat(dirFD, cTemp, dirFD, cDest) }
        }
        guard rc == 0 else {
            throw HookInstallerError.ioFailure(operation: "renameat", errnoCode: errno)
        }
        tempLinked = false
        _ = fsync(dirFD)

        var finalSt = stat()
        guard fileName.withCString({ cName in fstatat(dirFD, cName, &finalSt, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw HookInstallerError.ioFailure(operation: "fstatat_final", errnoCode: errno)
        }
        return SecureConfigFileIO.makeRevision(stat: finalSt, data: data)
    }

    private func unlinkVerifiedTarget(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        expectedSnapshot: FileSnapshot
    ) throws {
        try reverifyTargetBeforeMutation(dirFD: dirFD, fileName: fileName, displayPath: displayPath, expected: expectedSnapshot)
        let rc = fileName.withCString { cName in unlinkat(dirFD, cName, 0) }
        guard rc == 0 else {
            throw HookInstallerError.ioFailure(operation: "unlinkat", errnoCode: errno)
        }
        _ = fsync(dirFD)
    }

    private func reverifyTargetBeforeMutation(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        expected: FileSnapshot
    ) throws {
        var st = stat()
        let rc = fileName.withCString { cName in fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) }
        if rc != 0 {
            if errno == ENOENT && !expected.existed {
                return
            }
            throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "Target state changed before commit.")
        }
        let ftype = st.st_mode & S_IFMT
        if ftype == S_IFLNK { throw HookInstallerError.symlinkRejected(displayPath: displayPath) }
        if ftype != S_IFREG { throw HookInstallerError.notRegularFile(displayPath: displayPath) }
        if st.st_uid != config.expectedUID {
            throw HookInstallerError.ownershipMismatch(displayPath: displayPath, ownerUID: st.st_uid, expectedUID: config.expectedUID)
        }
        if st.st_nlink > 1 {
            throw HookInstallerError.hardlinkRejected(displayPath: displayPath, linkCount: Int(st.st_nlink))
        }
        let perm = UInt16(st.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            throw HookInstallerError.insecurePermissions(displayPath: displayPath, mode: perm)
        }
        guard expected.existed, let expRev = expected.revision else {
            throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "File appeared before commit.")
        }
        guard UInt64(st.st_dev) == expRev.device && UInt64(st.st_ino) == expRev.inode && perm == expRev.mode else {
            throw HookInstallerError.concurrentModification(displayPath: displayPath, detail: "Target inode or mode changed before commit.")
        }
    }

    private static func readAllBytes(fd: Int32, maxBytes: Int) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw HookInstallerError.ioFailure(operation: "read", errnoCode: errno)
            }
            if n == 0 { break }
            if buffer.count + n > maxBytes {
                throw HookInstallerError.fileTooLarge(displayPath: "(target)", size: Int64(buffer.count + n), maxBytes: maxBytes)
            }
            buffer.append(chunk, count: n)
        }
        return buffer
    }

    private static func writeAllBytes(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw HookInstallerError.ioFailure(operation: "write", errnoCode: errno)
                }
                offset += n
            }
        }
    }

    // MARK: - Private Backup Vault (0700 dirs, 0600 files)

    private func makeBackupId(harness: HarnessID, nowMs: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
        let stamp = formatter.string(from: Date(timeIntervalSince1970: Double(nowMs) / 1000.0))
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        let nonce = AuthTokenManager.generateHexToken(byteCount: 4)
        return "\(harness.rawValue)-\(stamp)-\(nonce)"
    }

    private func writePrivateBackup(
        backupId: String,
        harness: HarnessID,
        targetDisplayPath: String,
        operation: IntegrationOperation,
        rawData: Data,
        originalMode: UInt16,
        createdAtMs: Int64
    ) throws -> HookBackupRecord {
        let components = Self.relativeBackupsDirPath.split(separator: "/").map(String.init) + [harness.rawValue]
        let (dirFD, dirDisplay) = try openDirectoryChain(components: components, createIfMissing: true, hardenCreatedTo0700: true)
        defer { close(dirFD) }

        let bakName = "\(backupId).bak"
        let bakDisplay = "\(dirDisplay)/\(bakName)"
        do {
            try withDirectoryLock(dirFD: dirFD, displayPath: dirDisplay) {
                let snap = FileSnapshot(existed: false, revision: nil, rawData: nil, mode: 0o600, parentDirDevice: nil, parentDirInode: nil)
                _ = try atomicReplaceFile(dirFD: dirFD, fileName: bakName, displayPath: bakDisplay, data: rawData, mode: 0o600, expectedSnapshot: snap)
            }
        } catch {
            throw HookInstallerError.backupFailed(detail: "\(error)")
        }

        let record = HookBackupRecord(
            backupId: backupId,
            harness: harness,
            targetDisplayPath: targetDisplayPath,
            backupDisplayPath: bakDisplay,
            operation: operation,
            originalExisted: true,
            originalSHA256: SecureConfigFileIO.sha256Hex(rawData),
            originalMode: originalMode,
            originalSize: Int64(rawData.count),
            postApplySHA256: nil,
            postApplyDevice: nil,
            postApplyInode: nil,
            postApplyExisted: nil,
            createdAtMs: createdAtMs
        )
        try writeBackupMetadata(record)
        return record
    }

    private func writeBackupMetadata(_ record: HookBackupRecord) throws {
        let components = Self.relativeBackupsDirPath.split(separator: "/").map(String.init) + [record.harness.rawValue]
        let (dirFD, dirDisplay) = try openDirectoryChain(components: components, createIfMissing: true, hardenCreatedTo0700: true)
        defer { close(dirFD) }

        let metaName = "\(record.backupId).meta.json"
        let metaDisplay = "\(dirDisplay)/\(metaName)"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record) + Data("\n".utf8)

        try withDirectoryLock(dirFD: dirFD, displayPath: dirDisplay) {
            let live = try readValidatedSnapshotInDir(
                dirFD: dirFD,
                fileName: metaName,
                displayPath: metaDisplay,
                maxBytes: 64 * 1024,
                parentDirFDForStats: dirFD
            )
            _ = try atomicReplaceFile(
                dirFD: dirFD,
                fileName: metaName,
                displayPath: metaDisplay,
                data: data,
                mode: 0o600,
                expectedSnapshot: live
            )
        }
    }

    public func listBackups(for harness: HarnessID? = nil) -> [HookBackupRecord] {
        let harnesses = harness.map { [$0] } ?? HarnessID.sevenTools
        var all: [HookBackupRecord] = []
        for h in harnesses {
            guard HarnessID.sevenTools.contains(h) else { continue }
            let components = Self.relativeBackupsDirPath.split(separator: "/").map(String.init) + [h.rawValue]
            guard let (dirFD, dirDisplay) = try? openDirectoryChain(components: components, createIfMissing: false) else {
                continue
            }
            defer { close(dirFD) }
            let dupFD = dup(dirFD)
            guard dupFD >= 0, let handle = fdopendir(dupFD) else {
                if dupFD >= 0 { close(dupFD) }
                continue
            }
            defer { closedir(handle) }
            while let entryPtr = readdir(handle) {
                var entry = entryPtr.pointee
                let name = withUnsafePointer(to: &entry.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                        String(cString: $0)
                    }
                }
                guard name.hasSuffix(".meta.json"), !name.hasPrefix(".") else { continue }
                guard let snap = try? readValidatedSnapshotInDir(
                    dirFD: dirFD,
                    fileName: name,
                    displayPath: "\(dirDisplay)/\(name)",
                    maxBytes: 64 * 1024,
                    parentDirFDForStats: dirFD
                ), let data = snap.rawData,
                      let rec = try? JSONDecoder().decode(HookBackupRecord.self, from: data) else {
                    continue
                }
                all.append(rec)
            }
        }
        return all.sorted { lhs, rhs in
            if lhs.createdAtMs != rhs.createdAtMs {
                return lhs.createdAtMs > rhs.createdAtMs
            }
            return lhs.backupId > rhs.backupId
        }
    }

    private func findBackupRecord(backupId: String) -> HookBackupRecord? {
        listBackups().first { $0.backupId == backupId }
    }

    private func readValidatedBackupBytes(record: HookBackupRecord) throws -> Data? {
        guard record.originalExisted else { return nil }
        let components = Self.relativeBackupsDirPath.split(separator: "/").map(String.init) + [record.harness.rawValue]
        let (dirFD, dirDisplay) = try openDirectoryChain(components: components, createIfMissing: false)
        defer { close(dirFD) }
        let bakName = "\(record.backupId).bak"
        let maxBytes = (record.harness == .openCode) ? Self.maxPluginBytes : Self.maxConfigBytes
        let snap = try readValidatedSnapshotInDir(
            dirFD: dirFD,
            fileName: bakName,
            displayPath: "\(dirDisplay)/\(bakName)",
            maxBytes: maxBytes,
            parentDirFDForStats: dirFD
        )
        guard snap.existed, let data = snap.rawData else {
            throw HookInstallerError.backupNotFound(record.backupId)
        }
        if let expectedHash = record.originalSHA256 {
            let actualHash = SecureConfigFileIO.sha256Hex(data)
            guard actualHash == expectedHash else {
                throw HookInstallerError.backupIntegrityFailure("SHA-256 mismatch for \(record.backupId)")
            }
        }
        return data
    }

    // MARK: - Connection State Persistence

    private func loadPersistedConnectionRecords() -> [String: HookConnectionRecord]? {
        let components = Self.relativeStateFilePath.split(separator: "/").map(String.init)
        let dirComponents = Array(components.dropLast())
        let fileName = components.last!
        guard let (dirFD, dirDisplay) = try? openDirectoryChain(components: dirComponents, createIfMissing: false) else {
            return nil
        }
        defer { close(dirFD) }
        guard let snap = try? readValidatedSnapshotInDir(
            dirFD: dirFD,
            fileName: fileName,
            displayPath: "\(dirDisplay)/\(fileName)",
            maxBytes: 256 * 1024,
            parentDirFDForStats: dirFD
        ), let data = snap.rawData,
              let parsed = try? JSONDecoder().decode(PersistedConnectionState.self, from: data),
              parsed.schemaVersion == 1 else {
            return nil
        }
        return parsed.records
    }

    private func persistConnectionRecordsLocked() {
        guard config.persistConnectionState else { return }
        try? writePersistedConnectionRecordsLocked(records)
    }

    private func writePersistedConnectionRecordsLocked(_ targetRecords: [HarnessID: HookConnectionRecord]) throws {
        guard config.persistConnectionState else { return }
        let components = Self.relativeStateFilePath.split(separator: "/").map(String.init)
        let dirComponents = Array(components.dropLast())
        let fileName = components.last!
        let (dirFD, dirDisplay) = try openDirectoryChain(components: dirComponents, createIfMissing: true, hardenCreatedTo0700: true)
        defer { close(dirFD) }
        var byKey: [String: HookConnectionRecord] = [:]
        for (k, v) in targetRecords {
            byKey[k.rawValue] = v
        }
        let payload = PersistedConnectionState(schemaVersion: 1, records: byKey)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        let finalData = data + Data("\n".utf8)
        try withDirectoryLock(dirFD: dirFD, displayPath: dirDisplay) {
            let live = try readValidatedSnapshotInDir(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: "\(dirDisplay)/\(fileName)",
                maxBytes: 256 * 1024,
                parentDirFDForStats: dirFD
            )
            _ = try atomicReplaceFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: "\(dirDisplay)/\(fileName)",
                data: finalData,
                mode: 0o600,
                expectedSnapshot: live
            )
        }
    }

    // MARK: - Config Inspection & Merge Rules (Shared Semantics With scripts/integrate-tools.py)

    private struct ConfigInspection {
        let installed: Bool
        let hookEntries: Int
        let connectionId: String?
        let needsMigration: Bool
        let legacyPaths: [String]
        let hasConflict: Bool
        let conflictDetail: String?
    }

    private struct BuildContentResult {
        let newData: Data
        let changed: Bool
    }

    private struct UninstallContentResult {
        let newData: Data?
        let changed: Bool
    }

    private enum ManagedCommandMatch: Equatable {
        case notOurs
        case managed(exePath: String, flag: String, eventArg: String?, connectionId: String?)
        case ambiguous(reason: String)
    }

    private func toolFlag(for harness: HarnessID) -> String {
        switch harness {
        case .claudeCode: return "--claude-hook"
        case .codex: return "--codex-notify"
        case .antigravity: return "--antigravity-hook"
        case .cursor: return "--cursor-hook"
        case .geminiCLI: return "--gemini-hook"
        case .deepseekHarness: return "--dsh-hook"
        case .openCode: return "--opencode-hook"
        case .orca, .paseo, .external: return ""
        }
    }

    private func expectedEvents(for harness: HarnessID) -> [String] {
        switch harness {
        case .claudeCode: return Self.claudeEvents
        case .codex: return Self.codexEvents
        case .antigravity: return Self.antigravityEvents
        case .cursor: return Self.cursorEvents
        case .geminiCLI: return Self.geminiEvents
        case .deepseekHarness: return Self.dshEvents
        case .openCode: return Self.knownOpenCodeEvents
        case .orca, .paseo, .external: return []
        }
    }

    private func classifyCommand(_ command: String, for harness: HarnessID) -> ManagedCommandMatch {
        guard !command.isEmpty else { return .notOurs }
        let expectedFlag = toolFlag(for: harness)

        // Check if string has shell control operators or command substitution.
        guard let argv = Self.splitPOSIXCommand(command) else {
            if command.contains("notify-stage.sh") || command.contains("StageHelper") || command.contains(expectedFlag) {
                return .ambiguous(reason: "Complex or malformed shell command references our helper; refusing to modify automatically.")
            }
            return .notOurs
        }
        guard let exe = argv.first, !exe.isEmpty else { return .notOurs }

        let base = URL(fileURLWithPath: exe).lastPathComponent
        let isOurBinaryName = (base == "notify-stage.sh")
            || (base == "StageHelper" && (exe == canonicalHomeURL.appendingPathComponent(Self.relativeStableStageHelperPath).path
                || exe.contains("/\(Self.marker)/bin/StageHelper")))
        guard isOurBinaryName else {
            return .notOurs
        }

        let rest = Array(argv.dropFirst())
        guard let firstArg = rest.first else {
            return .ambiguous(reason: "Helper invocation is missing its tool hook flag.")
        }
        guard firstArg == expectedFlag else {
            if firstArg.hasPrefix("--") {
                return .ambiguous(reason: "Helper invocation uses unexpected flag '\(firstArg)' for \(harness.rawValue).")
            }
            return .ambiguous(reason: "Helper invocation has unrecognized arguments for \(harness.rawValue).")
        }

        var idx = 1
        var eventArg: String? = nil
        var connId: String? = nil
        if idx < rest.count && !rest[idx].hasPrefix("--") {
            let allowed = Set(expectedEvents(for: harness))
            if allowed.contains(rest[idx]) {
                eventArg = rest[idx]
                idx += 1
            } else {
                return .ambiguous(reason: "Helper invocation references unknown event '\(rest[idx])' for \(harness.rawValue).")
            }
        }
        while idx < rest.count {
            let tok = rest[idx]
            if tok == "--connection-id" {
                guard idx + 1 < rest.count, connId == nil else {
                    return .ambiguous(reason: "Malformed or duplicate --connection-id option.")
                }
                let val = rest[idx + 1]
                guard Self.isValidConnectionId(val) else {
                    return .ambiguous(reason: "Invalid --connection-id value in existing hook.")
                }
                connId = val
                idx += 2
            } else {
                return .ambiguous(reason: "Helper invocation contains unrecognized argument '\(tok)'.")
            }
        }

        return .managed(exePath: exe, flag: firstArg, eventArg: eventArg, connectionId: connId)
    }

    private func classifyHookItem(_ item: JSONValue, for harness: HarnessID) -> ManagedCommandMatch {
        guard case .object(let dict) = item else { return .notOurs }
        let hasMarkerName: Bool = {
            if case .string(let name) = dict["name"], name == Self.marker { return true }
            return false
        }()
        if let cmdVal = dict["command"] {
            guard case .string(let cmd) = cmdVal else {
                return hasMarkerName
                    ? .ambiguous(reason: "Marked hook entry has non-string command.")
                    : .notOurs
            }
            let match = classifyCommand(cmd, for: harness)
            if hasMarkerName && match == .notOurs {
                return .ambiguous(reason: "Entry carries name='\(Self.marker)' with an unrecognized command.")
            }
            return match
        }
        if hasMarkerName {
            return .ambiguous(reason: "Entry carries name='\(Self.marker)' without a command.")
        }
        return .notOurs
    }

    private func inspectConfig(harness: HarnessID, rawData: Data, displayPath: String) throws -> ConfigInspection {
        guard let text = String(data: rawData, encoding: .utf8) else {
            throw HookInstallerError.invalidUTF8(displayPath: displayPath)
        }

        if harness == .openCode {
            return inspectOpenCodePlugin(text: text, displayPath: displayPath)
        }

        let root = try parseStrictJSONObject(data: rawData, displayPath: displayPath)
        let stablePath = stableNotifyScriptURL.path

        var legacyPaths: [String] = []
        var connectionIds: Set<String> = []
        var foundCount = 0
        var missingConnId = false
        var needsMigration = false

        func recordMatch(_ match: ManagedCommandMatch, itemMatchesExpected: Bool) throws {
            switch match {
            case .notOurs:
                return
            case .ambiguous(let reason):
                throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
            case .managed(let exePath, _, _, let connId):
                foundCount += 1
                if exePath != stablePath {
                    legacyPaths.append(exePath)
                    needsMigration = true
                }
                if let connId {
                    connectionIds.insert(connId)
                } else {
                    missingConnId = true
                    needsMigration = true
                }
                if !itemMatchesExpected {
                    needsMigration = true
                }
            }
        }

        if harness == .antigravity {
            guard let blockVal = root[Self.marker] else {
                return ConfigInspection(installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [], hasConflict: false, conflictDetail: nil)
            }
            guard case .object(let block) = blockVal else {
                return ConfigInspection(
                    installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                    hasConflict: true, conflictDetail: "Top-level '\(Self.marker)' key is not a JSON object."
                )
            }
            var evSeen = Set<String>()
            for (ev, val) in block {
                guard case .array(let items) = val else {
                    return ConfigInspection(
                        installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                        hasConflict: true, conflictDetail: "Antigravity '\(Self.marker).\(ev)' is not an array."
                    )
                }
                evSeen.insert(ev)
                for item in items {
                    if ev == "PostToolUse", case .object(let g) = item, case .array(let inner) = g["hooks"] {
                        for h in inner {
                            let match = classifyHookItem(h, for: harness)
                            if match == .notOurs {
                                return ConfigInspection(
                                    installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                                    hasConflict: true, conflictDetail: "Foreign entry found inside '\(Self.marker).PostToolUse'."
                                )
                            }
                            let okItem = isExpectedAntigravityItem(h, event: ev, scriptPath: stablePath, connId: connectionIdFrom(match))
                            try recordMatch(match, itemMatchesExpected: okItem)
                        }
                    } else {
                        let match = classifyHookItem(item, for: harness)
                        if match == .notOurs {
                            return ConfigInspection(
                                installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                                hasConflict: true, conflictDetail: "Foreign entry found inside '\(Self.marker).\(ev)'."
                            )
                        }
                        let okItem = isExpectedAntigravityItem(item, event: ev, scriptPath: stablePath, connId: connectionIdFrom(match))
                        try recordMatch(match, itemMatchesExpected: okItem)
                    }
                }
            }
            if !Set(Self.antigravityEvents).isSubset(of: evSeen) || evSeen.count != Self.antigravityEvents.count || foundCount != 3 {
                needsMigration = true
            }
        } else if harness == .cursor {
            if let ver = root["version"] {
                switch ver {
                case .int: break
                default:
                    return ConfigInspection(
                        installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                        hasConflict: true, conflictDetail: "Cursor 'version' field is not an integer."
                    )
                }
            }
            if let hooksVal = root["hooks"] {
                guard case .object(let hooks) = hooksVal else {
                    return ConfigInspection(
                        installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                        hasConflict: true, conflictDetail: "Cursor 'hooks' field is not a JSON object."
                    )
                }
                var covered = Set<String>()
                for (ev, listVal) in hooks {
                    guard case .array(let items) = listVal else {
                        return ConfigInspection(
                            installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                            hasConflict: true, conflictDetail: "Cursor 'hooks.\(ev)' is not an array."
                        )
                    }
                    var evCount = 0
                    for item in items {
                        let match = classifyHookItem(item, for: harness)
                        if match != .notOurs {
                            evCount += 1
                            let okItem = isExpectedCursorItem(item, event: ev, scriptPath: stablePath, connId: connectionIdFrom(match))
                            try recordMatch(match, itemMatchesExpected: okItem)
                        }
                    }
                    if evCount == 1 && Self.cursorEvents.contains(ev) {
                        covered.insert(ev)
                    } else if evCount > 1 {
                        needsMigration = true
                    }
                }
                if foundCount > 0 && covered != Set(Self.cursorEvents) {
                    needsMigration = true
                }
            }
        } else {
            let container: [String: JSONValue]
            if harness == .codex {
                if let hooksVal = root["hooks"] {
                    guard case .object(let h) = hooksVal else {
                        return ConfigInspection(
                            installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                            hasConflict: true, conflictDetail: "Codex 'hooks' field is not a JSON object."
                        )
                    }
                    container = h
                } else if Self.codexEvents.contains(where: { root[$0] != nil }) {
                    container = root
                } else {
                    container = [:]
                }
            } else if let hooksVal = root["hooks"] {
                guard case .object(let h) = hooksVal else {
                    return ConfigInspection(
                        installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                        hasConflict: true, conflictDetail: "'hooks' field is not a JSON object."
                    )
                }
                container = h
            } else {
                container = [:]
            }

            let targetEvents = Set(expectedEvents(for: harness))
            var covered = Set<String>()
            for (ev, val) in container {
                guard case .array(let groups) = val else {
                    if targetEvents.contains(ev) {
                        return ConfigInspection(
                            installed: false, hookEntries: 0, connectionId: nil, needsMigration: false, legacyPaths: [],
                            hasConflict: true, conflictDetail: "Expected array for hook event '\(ev)'."
                        )
                    }
                    continue
                }
                var evCount = 0
                for group in groups {
                    guard case .object(let gDict) = group else { continue }
                    if let hooksVal = gDict["hooks"], case .array(let inner) = hooksVal {
                        for h in inner {
                            let match = classifyHookItem(h, for: harness)
                            if match != .notOurs {
                                evCount += 1
                                let okItem = isExpectedMatcherItem(h, harness: harness, event: ev, scriptPath: stablePath, connId: connectionIdFrom(match))
                                try recordMatch(match, itemMatchesExpected: okItem)
                            }
                        }
                    } else {
                        let match = classifyHookItem(group, for: harness)
                        if match != .notOurs {
                            evCount += 1
                            // Flat stray duplicate always needs migration.
                            try recordMatch(match, itemMatchesExpected: false)
                        }
                    }
                }
                if evCount == 1 && targetEvents.contains(ev) {
                    covered.insert(ev)
                } else if evCount > 1 {
                    needsMigration = true
                }
            }
            if foundCount > 0 && covered != targetEvents {
                needsMigration = true
            }
        }

        if connectionIds.count > 1 || (foundCount > 0 && missingConnId) {
            needsMigration = true
        }
        let resolvedConnId = (connectionIds.count == 1 && !missingConnId) ? connectionIds.first : nil

        return ConfigInspection(
            installed: foundCount > 0,
            hookEntries: foundCount,
            connectionId: resolvedConnId,
            needsMigration: needsMigration,
            legacyPaths: Array(Set(legacyPaths)).sorted(),
            hasConflict: false,
            conflictDetail: nil
        )
    }

    private func inspectOpenCodePlugin(text: String, displayPath: String) -> ConfigInspection {
        guard Self.isManagedOpenCodePlugin(text) else {
            return ConfigInspection(
                installed: false,
                hookEntries: 0,
                connectionId: nil,
                needsMigration: false,
                legacyPaths: [],
                hasConflict: true,
                conflictDetail: "Existing file lacks \(Self.marker) managed plugin marker; refusing to overwrite or remove."
            )
        }
        let stablePath = stableNotifyScriptURL.path
        let connId = Self.extractJSConstString(name: "CONNECTION_ID", from: text)
        let helperPath = Self.extractJSConstString(name: "NOTIFY_SCRIPT", from: text)
        var legacy: [String] = []
        var needsMigration = false
        if let helperPath, helperPath != stablePath {
            legacy.append(helperPath)
            needsMigration = true
        }
        if connId == nil || !Self.isValidConnectionId(connId ?? "") {
            needsMigration = true
        }
        let expected = Self.openCodePluginSource(scriptPath: stablePath, connectionId: connId ?? "")
        if connId != nil, !needsMigration, text != expected {
            needsMigration = true
        }
        return ConfigInspection(
            installed: true,
            hookEntries: 1,
            connectionId: (connId != nil && Self.isValidConnectionId(connId!)) ? connId : nil,
            needsMigration: needsMigration,
            legacyPaths: legacy,
            hasConflict: false,
            conflictDetail: nil
        )
    }

    private func connectionIdFrom(_ match: ManagedCommandMatch) -> String? {
        if case .managed(_, _, _, let id) = match { return id }
        return nil
    }

    private func isExpectedAntigravityItem(_ item: JSONValue, event: String, scriptPath: String, connId: String?) -> Bool {
        guard let connId else { return false }
        guard let expectedCmd = try? buildHookCommand(scriptPath: scriptPath, flag: "--antigravity-hook", event: event, connectionId: connId) else {
            return false
        }
        let expected: JSONValue = .object([
            "type": .string("command"),
            "command": .string(expectedCmd),
            "timeout": .int(5)
        ])
        return item == expected
    }

    private func isExpectedCursorItem(_ item: JSONValue, event: String, scriptPath: String, connId: String?) -> Bool {
        guard let connId else { return false }
        guard let expectedCmd = try? buildHookCommand(scriptPath: scriptPath, flag: "--cursor-hook", event: event, connectionId: connId) else {
            return false
        }
        let expected: JSONValue = .object([
            "command": .string(expectedCmd),
            "timeout": .int(2),
            "failClosed": .bool(false)
        ])
        return item == expected
    }

    private func isExpectedMatcherItem(
        _ item: JSONValue,
        harness: HarnessID,
        event: String,
        scriptPath: String,
        connId: String?
    ) -> Bool {
        guard let connId else { return false }
        guard let expected = try? buildMatcherHookItem(harness: harness, event: event, scriptPath: scriptPath, connectionId: connId) else {
            return false
        }
        return item == expected
    }

    private func buildHookCommand(scriptPath: String, flag: String, event: String?, connectionId: String) throws -> String {
        guard Self.isValidConnectionId(connectionId) else {
            throw HookInstallerError.invalidConnectionId
        }
        var parts = [try Self.shellQuotePOSIX(scriptPath), flag]
        if let event {
            parts.append(try Self.shellQuotePOSIX(event))
        }
        parts.append("--connection-id")
        parts.append(try Self.shellQuotePOSIX(connectionId))
        return parts.joined(separator: " ")
    }

    private func buildMatcherHookItem(
        harness: HarnessID,
        event: String,
        scriptPath: String,
        connectionId: String
    ) throws -> JSONValue {
        switch harness {
        case .claudeCode:
            let cmd = try buildHookCommand(scriptPath: scriptPath, flag: "--claude-hook", event: nil, connectionId: connectionId)
            return .object(["type": .string("command"), "command": .string(cmd), "timeout": .int(5)])
        case .codex:
            let cmd = try buildHookCommand(scriptPath: scriptPath, flag: "--codex-notify", event: nil, connectionId: connectionId)
            return .object(["type": .string("command"), "command": .string(cmd), "timeout": .int(5)])
        case .deepseekHarness:
            let cmd = try buildHookCommand(scriptPath: scriptPath, flag: "--dsh-hook", event: nil, connectionId: connectionId)
            return .object(["type": .string("command"), "command": .string(cmd), "timeout": .int(5)])
        case .geminiCLI:
            let cmd = try buildHookCommand(scriptPath: scriptPath, flag: "--gemini-hook", event: event, connectionId: connectionId)
            return .object([
                "name": .string(Self.marker),
                "type": .string("command"),
                "command": .string(cmd),
                "timeout": .int(5000),
                "description": .string("Report agent status to Orca Pet Stage")
            ])
        default:
            throw HookInstallerError.unsupportedHarness(harness)
        }
    }

    private func buildInstalledContent(
        harness: HarnessID,
        rawData: Data?,
        displayPath: String,
        scriptPath: String,
        connectionId: String
    ) throws -> BuildContentResult {
        if harness == .openCode {
            let desired = Self.openCodePluginSource(scriptPath: scriptPath, connectionId: connectionId)
            let existing = rawData.flatMap { String(data: $0, encoding: .utf8) }
            if let existing {
                if !Self.isManagedOpenCodePlugin(existing) {
                    throw HookInstallerError.configConflict(
                        displayPath: displayPath,
                        detail: "Existing file lacks \(Self.marker) marker; refusing to overwrite."
                    )
                }
                if existing == desired {
                    return BuildContentResult(newData: rawData!, changed: false)
                }
            }
            return BuildContentResult(newData: Data(desired.utf8), changed: true)
        }

        var root: [String: JSONValue]
        if let rawData {
            root = try parseStrictJSONObject(data: rawData, displayPath: displayPath)
        } else {
            root = [:]
        }
        var changed = false

        switch harness {
        case .claudeCode:
            var hooks = try extractObject(root, key: "hooks", displayPath: displayPath)
            changed = try mergeMatcherHooks(
                container: &hooks,
                harness: harness,
                events: Self.claudeEvents,
                matcherEvents: ["PreToolUse", "PostToolUse"],
                matcherValue: "*",
                scriptPath: scriptPath,
                connectionId: connectionId,
                displayPath: displayPath
            )
            root["hooks"] = .object(hooks)

        case .codex:
            let useTopLevel: Bool
            if root["hooks"] != nil {
                useTopLevel = false
            } else if Self.codexEvents.contains(where: { root[$0] != nil }) {
                useTopLevel = true
            } else {
                useTopLevel = false
            }
            if useTopLevel {
                changed = try mergeMatcherHooks(
                    container: &root,
                    harness: harness,
                    events: Self.codexEvents,
                    matcherEvents: ["PreToolUse", "PostToolUse"],
                    matcherValue: ".*",
                    scriptPath: scriptPath,
                    connectionId: connectionId,
                    displayPath: displayPath
                )
            } else {
                var hooks = try extractObject(root, key: "hooks", displayPath: displayPath)
                changed = try mergeMatcherHooks(
                    container: &hooks,
                    harness: harness,
                    events: Self.codexEvents,
                    matcherEvents: ["PreToolUse", "PostToolUse"],
                    matcherValue: ".*",
                    scriptPath: scriptPath,
                    connectionId: connectionId,
                    displayPath: displayPath
                )
                root["hooks"] = .object(hooks)
            }

        case .deepseekHarness:
            var hooks = try extractObject(root, key: "hooks", displayPath: displayPath)
            changed = try mergeMatcherHooks(
                container: &hooks,
                harness: harness,
                events: Self.dshEvents,
                matcherEvents: ["PreToolUse", "PostToolUse"],
                matcherValue: ".*",
                scriptPath: scriptPath,
                connectionId: connectionId,
                displayPath: displayPath
            )
            root["hooks"] = .object(hooks)

        case .geminiCLI:
            var hooks = try extractObject(root, key: "hooks", displayPath: displayPath)
            changed = try mergeMatcherHooks(
                container: &hooks,
                harness: harness,
                events: Self.geminiEvents,
                matcherEvents: ["BeforeTool", "AfterTool"],
                matcherValue: ".*",
                scriptPath: scriptPath,
                connectionId: connectionId,
                displayPath: displayPath
            )
            root["hooks"] = .object(hooks)

        case .antigravity:
            let preCmd = try buildHookCommand(scriptPath: scriptPath, flag: "--antigravity-hook", event: "PreInvocation", connectionId: connectionId)
            let postCmd = try buildHookCommand(scriptPath: scriptPath, flag: "--antigravity-hook", event: "PostToolUse", connectionId: connectionId)
            let stopCmd = try buildHookCommand(scriptPath: scriptPath, flag: "--antigravity-hook", event: "Stop", connectionId: connectionId)
            let desiredBlock: JSONValue = .object([
                "PreInvocation": .array([
                    .object(["type": .string("command"), "command": .string(preCmd), "timeout": .int(5)])
                ]),
                "PostToolUse": .array([
                    .object([
                        "matcher": .string("*"),
                        "hooks": .array([
                            .object(["type": .string("command"), "command": .string(postCmd), "timeout": .int(5)])
                        ])
                    ])
                ]),
                "Stop": .array([
                    .object(["type": .string("command"), "command": .string(stopCmd), "timeout": .int(5)])
                ])
            ])
            if root[Self.marker] != desiredBlock {
                root[Self.marker] = desiredBlock
                changed = true
            }

        case .cursor:
            if root["version"] == nil {
                root["version"] = .int(1)
                changed = true
            }
            var hooks = try extractObject(root, key: "hooks", displayPath: displayPath)
            for ev in Self.cursorEvents {
                var items: [JSONValue]
                if let existingVal = hooks[ev] {
                    guard case .array(let arr) = existingVal else {
                        throw HookInstallerError.configConflict(displayPath: displayPath, detail: "Cursor 'hooks.\(ev)' is not an array.")
                    }
                    items = arr
                } else {
                    items = []
                }
                let cmd = try buildHookCommand(scriptPath: scriptPath, flag: "--cursor-hook", event: ev, connectionId: connectionId)
                let desired: JSONValue = .object([
                    "command": .string(cmd),
                    "timeout": .int(2),
                    "failClosed": .bool(false)
                ])
                var newItems: [JSONValue] = []
                var replaced = false
                for item in items {
                    let match = classifyHookItem(item, for: harness)
                    switch match {
                    case .ambiguous(let reason):
                        throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                    case .managed:
                        if !replaced {
                            newItems.append(desired)
                            replaced = true
                            if item != desired { changed = true }
                        } else {
                            changed = true
                        }
                    case .notOurs:
                        newItems.append(item)
                    }
                }
                if !replaced {
                    newItems.append(desired)
                    changed = true
                }
                if hooks[ev] != .array(newItems) {
                    hooks[ev] = .array(newItems)
                    changed = true
                }
            }
            root["hooks"] = .object(hooks)

        case .openCode, .orca, .paseo, .external:
            throw HookInstallerError.unsupportedHarness(harness)
        }

        let serialized = Self.serializePrettyJSON(.object(root))
        let newData = Data(serialized.utf8)
        if !changed, let rawData {
            return BuildContentResult(newData: rawData, changed: false)
        }
        return BuildContentResult(newData: newData, changed: changed || rawData == nil)
    }

    private func buildUninstalledContent(
        harness: HarnessID,
        rawData: Data,
        displayPath: String
    ) throws -> UninstallContentResult {
        if harness == .openCode {
            guard let text = String(data: rawData, encoding: .utf8) else {
                throw HookInstallerError.invalidUTF8(displayPath: displayPath)
            }
            guard Self.isManagedOpenCodePlugin(text) else {
                throw HookInstallerError.configConflict(
                    displayPath: displayPath,
                    detail: "Existing OpenCode plugin lacks \(Self.marker) marker; refusing to delete."
                )
            }
            return UninstallContentResult(newData: nil, changed: true)
        }

        var root = try parseStrictJSONObject(data: rawData, displayPath: displayPath)
        var changed = false

        switch harness {
        case .antigravity:
            let inspection = try inspectConfig(harness: harness, rawData: rawData, displayPath: displayPath)
            if inspection.hasConflict {
                throw HookInstallerError.configConflict(
                    displayPath: displayPath,
                    detail: inspection.conflictDetail ?? "Refusing to remove conflicting Antigravity block."
                )
            }
            if root[Self.marker] != nil {
                root.removeValue(forKey: Self.marker)
                changed = true
            }

        case .cursor:
            if let hooksVal = root["hooks"] {
                guard case .object(var hooks) = hooksVal else {
                    throw HookInstallerError.configConflict(displayPath: displayPath, detail: "Cursor 'hooks' field is not an object.")
                }
                for ev in Array(hooks.keys) {
                    guard case .array(let items) = hooks[ev] else { continue }
                    var kept: [JSONValue] = []
                    var evChanged = false
                    for item in items {
                        let match = classifyHookItem(item, for: harness)
                        switch match {
                        case .ambiguous(let reason):
                            throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                        case .managed:
                            evChanged = true
                        case .notOurs:
                            kept.append(item)
                        }
                    }
                    if evChanged {
                        changed = true
                        if kept.isEmpty {
                            hooks.removeValue(forKey: ev)
                        } else {
                            hooks[ev] = .array(kept)
                        }
                    }
                }
                if changed {
                    if hooks.isEmpty {
                        root.removeValue(forKey: "hooks")
                    } else {
                        root["hooks"] = .object(hooks)
                    }
                }
            }

        case .codex:
            if let hooksVal = root["hooks"] {
                guard case .object(var hooks) = hooksVal else {
                    throw HookInstallerError.configConflict(displayPath: displayPath, detail: "Codex 'hooks' field is not an object.")
                }
                changed = try removeMatcherHooks(container: &hooks, harness: harness, displayPath: displayPath)
                if changed {
                    if hooks.isEmpty {
                        root.removeValue(forKey: "hooks")
                    } else {
                        root["hooks"] = .object(hooks)
                    }
                }
            } else {
                changed = try removeMatcherHooks(container: &root, harness: harness, displayPath: displayPath)
            }

        case .claudeCode, .deepseekHarness, .geminiCLI:
            if let hooksVal = root["hooks"] {
                guard case .object(var hooks) = hooksVal else {
                    throw HookInstallerError.configConflict(displayPath: displayPath, detail: "'hooks' field is not an object.")
                }
                changed = try removeMatcherHooks(container: &hooks, harness: harness, displayPath: displayPath)
                if changed {
                    if hooks.isEmpty {
                        root.removeValue(forKey: "hooks")
                    } else {
                        root["hooks"] = .object(hooks)
                    }
                }
            }

        case .openCode, .orca, .paseo, .external:
            throw HookInstallerError.unsupportedHarness(harness)
        }

        if !changed {
            return UninstallContentResult(newData: rawData, changed: false)
        }
        let serialized = Self.serializePrettyJSON(.object(root))
        return UninstallContentResult(newData: Data(serialized.utf8), changed: true)
    }

    private func extractObject(
        _ root: [String: JSONValue],
        key: String,
        displayPath: String
    ) throws -> [String: JSONValue] {
        guard let val = root[key] else { return [:] }
        guard case .object(let obj) = val else {
            throw HookInstallerError.configConflict(displayPath: displayPath, detail: "Expected '\(key)' to be a JSON object.")
        }
        return obj
    }

    private func mergeMatcherHooks(
        container: inout [String: JSONValue],
        harness: HarnessID,
        events: [String],
        matcherEvents: Set<String>,
        matcherValue: String,
        scriptPath: String,
        connectionId: String,
        displayPath: String
    ) throws -> Bool {
        var changed = false
        for event in events {
            var groups: [JSONValue]
            if let existing = container[event] {
                guard case .array(let arr) = existing else {
                    throw HookInstallerError.configConflict(displayPath: displayPath, detail: "Expected array for hook event '\(event)'.")
                }
                groups = arr
            } else {
                groups = []
            }

            let desired = try buildMatcherHookItem(
                harness: harness,
                event: event,
                scriptPath: scriptPath,
                connectionId: connectionId
            )
            var found = false
            var newGroups: [JSONValue] = []

            for group in groups {
                guard case .object(var gDict) = group else {
                    newGroups.append(group)
                    continue
                }
                if let innerVal = gDict["hooks"], case .array(let inner) = innerVal {
                    var cleaned: [JSONValue] = []
                    for hook in inner {
                        let match = classifyHookItem(hook, for: harness)
                        switch match {
                        case .ambiguous(let reason):
                            throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                        case .managed:
                            if !found {
                                cleaned.append(desired)
                                found = true
                                if hook != desired { changed = true }
                            } else {
                                changed = true
                            }
                        case .notOurs:
                            cleaned.append(hook)
                        }
                    }
                    if !cleaned.isEmpty {
                        gDict["hooks"] = .array(cleaned)
                        newGroups.append(.object(gDict))
                    } else {
                        changed = true
                    }
                } else {
                    let match = classifyHookItem(group, for: harness)
                    switch match {
                    case .ambiguous(let reason):
                        throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                    case .managed:
                        // Collapse stray flat duplicate entry.
                        changed = true
                    case .notOurs:
                        newGroups.append(group)
                    }
                }
            }

            if !found {
                var newEntry: [String: JSONValue] = ["hooks": .array([desired])]
                if matcherEvents.contains(event) {
                    newEntry["matcher"] = .string(matcherValue)
                }
                newGroups.append(.object(newEntry))
                changed = true
            }

            if container[event] != .array(newGroups) {
                container[event] = .array(newGroups)
                changed = true
            }
        }
        return changed
    }

    private func removeMatcherHooks(
        container: inout [String: JSONValue],
        harness: HarnessID,
        displayPath: String
    ) throws -> Bool {
        var changed = false
        for event in Array(container.keys) {
            guard case .array(let groups) = container[event] else { continue }
            var newGroups: [JSONValue] = []
            var eventChanged = false

            for group in groups {
                guard case .object(var gDict) = group else {
                    newGroups.append(group)
                    continue
                }
                if let innerVal = gDict["hooks"], case .array(let inner) = innerVal {
                    var filtered: [JSONValue] = []
                    for h in inner {
                        let match = classifyHookItem(h, for: harness)
                        switch match {
                        case .ambiguous(let reason):
                            throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                        case .managed:
                            eventChanged = true
                        case .notOurs:
                            filtered.append(h)
                        }
                    }
                    if filtered.count != inner.count {
                        eventChanged = true
                        if !filtered.isEmpty {
                            gDict["hooks"] = .array(filtered)
                            newGroups.append(.object(gDict))
                        }
                    } else {
                        newGroups.append(group)
                    }
                } else {
                    let match = classifyHookItem(group, for: harness)
                    switch match {
                    case .ambiguous(let reason):
                        throw HookInstallerError.configConflict(displayPath: displayPath, detail: reason)
                    case .managed:
                        eventChanged = true
                    case .notOurs:
                        newGroups.append(group)
                    }
                }
            }

            if eventChanged {
                changed = true
                if newGroups.isEmpty {
                    container.removeValue(forKey: event)
                } else {
                    container[event] = .array(newGroups)
                }
            }
        }
        return changed
    }

    // MARK: - OpenCode Non-Blocking Bridge Source

    static func isManagedOpenCodePlugin(_ text: String) -> Bool {
        guard let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return false
        }
        let header = String(firstLine).trimmingCharacters(in: .whitespaces)
        guard header.hasPrefix("// \(marker) ") || header == "// \(marker)" else {
            return false
        }
        return text.contains("OrcaPetStagePlugin")
            || text.contains("notify-stage.sh")
            || text.contains("StageHelper")
    }

    static func extractJSConstString(name: String, from text: String) -> String? {
        let needle = "const \(name) = "
        guard let range = text.range(of: needle) else { return nil }
        let rest = text[range.upperBound...]
        guard let lineEnd = rest.firstIndex(of: "\n") else { return nil }
        var literal = rest[..<lineEnd].trimmingCharacters(in: .whitespaces)
        if literal.hasSuffix(";") { literal.removeLast() }
        guard literal.hasPrefix("\""), literal.hasSuffix("\""),
              let data = literal.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(String.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func openCodePluginSource(scriptPath: String, connectionId: String) -> String {
        let jsScript = jsonStringLiteral(scriptPath)
        let jsConnId = jsonStringLiteral(connectionId)
        return """
// \(marker) OpenCode lifecycle hook plugin (MIT-style, zero external dependencies).
import { spawn } from "node:child_process";

const NOTIFY_SCRIPT = \(jsScript);
const CONNECTION_ID = \(jsConnId);

function emitHook(eventName, payload) {
  try {
    if (typeof eventName !== "string" || !eventName || eventName.startsWith("-")) return;
    const body = JSON.stringify({ ...payload, hook_event_name: eventName });
    const args = ["--opencode-hook", eventName];
    if (CONNECTION_ID) {
      args.push("--connection-id", CONNECTION_ID);
    }
    const child = spawn(NOTIFY_SCRIPT, args, {
      stdio: ["pipe", "ignore", "ignore"],
      detached: true,
    });
    child.on("error", () => {});
    if (child.stdin) {
      child.stdin.on("error", () => {});
      child.stdin.end(body);
    }
    child.unref();
  } catch {
    // Never disrupt OpenCode.
  }
}

export const OrcaPetStagePlugin = async () => {
  return {
    event: async ({ event }) => {
      const evType = event?.type || "";
      if (!evType) return;
      if (
        evType === "session.created" ||
        evType === "session.status" ||
        evType === "session.idle" ||
        evType === "session.error" ||
        evType === "session.compacted" ||
        evType === "permission.asked" ||
        evType === "permission.updated" ||
        evType === "question.asked" ||
        evType === "file.edited"
      ) {
        emitHook(evType, { event });
      }
    },
    "tool.execute.before": async (input) => {
      emitHook("tool.execute.before", {
        tool_name: input?.tool || input?.tool_name || "",
        session_id: input?.sessionID || input?.session_id || "",
        call_id: input?.callID || input?.call_id || "",
      });
    },
    "tool.execute.after": async (input) => {
      emitHook("tool.execute.after", {
        tool_name: input?.tool || input?.tool_name || "",
        session_id: input?.sessionID || input?.session_id || "",
        call_id: input?.callID || input?.call_id || "",
      });
    },
  };
};
"""
    }

    static func jsonStringLiteral(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x2028: out += "\\u2028"
            case 0x2029: out += "\\u2029"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    // MARK: - Strict JSON Parsing (Duplicate Keys Rejected) & Deterministic Formatting

    private func parseStrictJSONObject(data: Data, displayPath: String) throws -> [String: JSONValue] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw HookInstallerError.invalidUTF8(displayPath: displayPath)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return [:]
        }
        if let dupKey = Self.findDuplicateJSONKey(in: text) {
            throw HookInstallerError.duplicateJSONKey(displayPath: displayPath, key: dupKey)
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw HookInstallerError.invalidJSON(displayPath: displayPath, detail: redactPath(error.localizedDescription))
        }
        guard let dict = parsed as? [String: Any] else {
            throw HookInstallerError.invalidJSON(displayPath: displayPath, detail: "Expected top-level JSON object.")
        }
        var out: [String: JSONValue] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            guard let converted = JSONValue(any: v) else {
                throw HookInstallerError.invalidJSON(displayPath: displayPath, detail: "Unsupported JSON value for key '\(k)'.")
            }
            out[k] = converted
        }
        return out
    }

    static func findDuplicateJSONKey(in text: String) -> String? {
        let bytes = Array(text.utf8)
        let count = bytes.count
        var i = 0

        func skipWS() {
            while i < count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }

        func parseString() -> String? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            let start = i
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x5C {
                    i += 2
                    continue
                }
                if b == 0x22 {
                    i += 1
                    let slice = Data(bytes[start..<i])
                    return try? JSONDecoder().decode(String.self, from: slice)
                }
                i += 1
            }
            return nil
        }

        func scanValue(depth: Int) -> String? {
            guard depth < 64 else { return nil }
            skipWS()
            guard i < count else { return nil }
            let b = bytes[i]
            if b == 0x7B { // '{'
                i += 1
                var keys = Set<String>()
                skipWS()
                if i < count && bytes[i] == 0x7D {
                    i += 1
                    return nil
                }
                while i < count {
                    skipWS()
                    guard let key = parseString() else { return nil }
                    if !keys.insert(key).inserted {
                        return key
                    }
                    skipWS()
                    guard i < count, bytes[i] == 0x3A else { return nil }
                    i += 1
                    if let dup = scanValue(depth: depth + 1) {
                        return dup
                    }
                    skipWS()
                    guard i < count else { return nil }
                    if bytes[i] == 0x2C {
                        i += 1
                    } else if bytes[i] == 0x7D {
                        i += 1
                        return nil
                    } else {
                        return nil
                    }
                }
                return nil
            } else if b == 0x5B { // '['
                i += 1
                skipWS()
                if i < count && bytes[i] == 0x5D {
                    i += 1
                    return nil
                }
                while i < count {
                    if let dup = scanValue(depth: depth + 1) {
                        return dup
                    }
                    skipWS()
                    guard i < count else { return nil }
                    if bytes[i] == 0x2C {
                        i += 1
                    } else if bytes[i] == 0x5D {
                        i += 1
                        return nil
                    } else {
                        return nil
                    }
                }
                return nil
            } else if b == 0x22 {
                _ = parseString()
                return nil
            } else {
                while i < count {
                    let c = bytes[i]
                    if c == 0x2C || c == 0x7D || c == 0x5D || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
                        break
                    }
                    i += 1
                }
                return nil
            }
        }

        return scanValue(depth: 0)
    }

    static func serializePrettyJSON(_ value: JSONValue, indent: Int = 0) -> String {
        let out = formatJSONValue(value, indent: indent)
        return indent == 0 ? out + "\n" : out
    }

    private static func formatJSONValue(_ value: JSONValue, indent: Int) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            if d.rounded(.towardZero) == d && abs(d) < 1e15 {
                return String(format: "%.1f", d)
            }
            return String(d)
        case .string(let s):
            return jsonStringLiteral(s)
        case .array(let arr):
            guard !arr.isEmpty else { return "[]" }
            let pad = String(repeating: "  ", count: indent + 1)
            let closePad = String(repeating: "  ", count: indent)
            let lines = arr.map { "\(pad)\(formatJSONValue($0, indent: indent + 1))" }
            return "[\n" + lines.joined(separator: ",\n") + "\n\(closePad)]"
        case .object(let dict):
            guard !dict.isEmpty else { return "{}" }
            let pad = String(repeating: "  ", count: indent + 1)
            let closePad = String(repeating: "  ", count: indent)
            let sortedKeys = dict.keys.sorted()
            let lines = sortedKeys.map { k in
                "\(pad)\(jsonStringLiteral(k)): \(formatJSONValue(dict[k]!, indent: indent + 1))"
            }
            return "{\n" + lines.joined(separator: ",\n") + "\n\(closePad)}"
        }
    }

    // MARK: - POSIX Shell Quoting, Splitting & Connection ID Validation

    public static func isValidConnectionId(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= StageProtocol.maxIdentifierLength else { return false }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
                || v == 0x5F
                || v == 0x2E
            if !ok { return false }
        }
        return true
    }

    public static func shellQuotePOSIX(_ value: String) throws -> String {
        guard !value.isEmpty else { return "''" }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw HookInstallerError.invalidHelperPath(reason: "control character in path or argument")
            }
        }
        let isSafe = value.unicodeScalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F || v == 0x40 || v == 0x25 || v == 0x2B
                || v == 0x3D || v == 0x3A || v == 0x2C || v == 0x2E
                || v == 0x2F || v == 0x2D
        }
        if isSafe { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Strict POSIX simple-command splitter. Returns `nil` on unquoted chaining/redirection/substitution operators.
    public static func splitPOSIXCommand(_ command: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var inSingle = false
        var inDouble = false
        var escaping = false

        for ch in command {
            if escaping {
                current.append(ch)
                escaping = false
                inToken = true
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    current.append(ch)
                }
                inToken = true
                continue
            }
            if inDouble {
                if ch == "\"" {
                    inDouble = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "$" || ch == "`" {
                    return nil
                } else {
                    current.append(ch)
                }
                inToken = true
                continue
            }
            switch ch {
            case "'":
                inSingle = true
                inToken = true
            case "\"":
                inDouble = true
                inToken = true
            case "\\":
                escaping = true
                inToken = true
            case " ", "\t":
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
            case ";", "&", "|", "<", ">", "(", ")", "`", "$", "\n", "\r":
                return nil
            default:
                current.append(ch)
                inToken = true
            }
        }
        if inSingle || inDouble || escaping { return nil }
        if inToken { tokens.append(current) }
        return tokens.isEmpty ? nil : tokens
    }

    // MARK: - Redacted Unified Diff (Zero External Dependencies)

    public static func makeUnifiedDiff(
        oldText: String,
        newText: String,
        displayPath: String,
        contextLines: Int = 3,
        homePath: String
    ) -> String {
        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)
        if oldLines == newLines { return "" }

        let ops = computeLineDiff(oldLines: oldLines, newLines: newLines)
        var changedIndices: [Int] = []
        for (idx, op) in ops.enumerated() {
            if case .equal = op { continue }
            changedIndices.append(idx)
        }
        guard !changedIndices.isEmpty else { return "" }

        let ctx = max(0, contextLines)
        var hunks: [(Int, Int)] = []
        var hunkStart = max(0, changedIndices[0] - ctx)
        var hunkEnd = min(ops.count - 1, changedIndices[0] + ctx)
        for idx in changedIndices.dropFirst() {
            let start = max(0, idx - ctx)
            let end = min(ops.count - 1, idx + ctx)
            if start <= hunkEnd + 1 {
                hunkEnd = max(hunkEnd, end)
            } else {
                hunks.append((hunkStart, hunkEnd))
                hunkStart = start
                hunkEnd = end
            }
        }
        hunks.append((hunkStart, hunkEnd))

        var out: [String] = [
            "--- \(displayPath)",
            "+++ \(displayPath)"
        ]
        for (start, end) in hunks {
            var oldStart = 0
            var newStart = 0
            for i in 0..<start {
                switch ops[i] {
                case .equal: oldStart += 1; newStart += 1
                case .delete: oldStart += 1
                case .insert: newStart += 1
                }
            }
            var oldCount = 0
            var newCount = 0
            var body: [String] = []
            for i in start...end {
                switch ops[i] {
                case .equal(let line):
                    oldCount += 1; newCount += 1
                    body.append(" \(line)")
                case .delete(let line):
                    oldCount += 1
                    body.append("-\(line)")
                case .insert(let line):
                    newCount += 1
                    body.append("+\(line)")
                }
            }
            let headerOldStart = oldCount == 0 ? oldStart : oldStart + 1
            let headerNewStart = newCount == 0 ? newStart : newStart + 1
            out.append("@@ -\(headerOldStart),\(oldCount) +\(headerNewStart),\(newCount) @@")
            out.append(contentsOf: body)
        }

        return redactUnifiedDiff(out.joined(separator: "\n") + "\n", homePath: homePath)
    }

    public static func redactUnifiedDiff(_ diff: String, homePath: String) -> String {
        let sensitiveKeyTokens = [
            "token", "secret", "password", "passwd", "api_key", "apikey",
            "authorization", "credential", "private_key", "cookie", "access_key"
        ]
        let secretPrefixes = ["sk-", "ghp_", "gho_", "github_pat_", "xoxb-", "xoxp-", "AKIA"]

        return diff.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine -> String in
            var line = String(rawLine)
            if !homePath.isEmpty && homePath != "/" {
                line = line.replacingOccurrences(of: homePath + "/", with: "~/")
                line = line.replacingOccurrences(of: homePath, with: "~")
            }
            line = redactOtherHomePrefixes(in: line)

            // Redact Bearer values anywhere.
            if let bearerRange = line.range(of: "Bearer ", options: [.caseInsensitive]) {
                let tail = line[bearerRange.upperBound...]
                let tokenEnd = tail.firstIndex(where: { $0 == "\"" || $0 == "'" || $0 == " " || $0 == "\t" }) ?? tail.endIndex
                line.replaceSubrange(bearerRange.upperBound..<tokenEnd, with: "[REDACTED]")
            }

            // Redact sensitive JSON string values in context/deleted lines (and any accidental secret prefixes).
            if line.hasPrefix(" ") || line.hasPrefix("-") {
                if let colonRange = line.range(of: ":") {
                    let keyPart = line[line.startIndex..<colonRange.lowerBound].lowercased()
                    if sensitiveKeyTokens.contains(where: { keyPart.contains($0) }) {
                        let afterColon = line[colonRange.upperBound...].trimmingCharacters(in: .whitespaces)
                        if afterColon.hasPrefix("\"") {
                            let trailingComma = afterColon.hasSuffix(",") ? "," : ""
                            line = String(line[line.startIndex..<colonRange.upperBound]) + " \"[REDACTED]\"" + trailingComma
                        }
                    }
                }
            }
            for prefix in secretPrefixes {
                var searchFrom = line.startIndex
                while searchFrom < line.endIndex,
                      let r = line.range(of: prefix, range: searchFrom..<line.endIndex) {
                    let tail = line[r.lowerBound...]
                    let end = tail.firstIndex(where: {
                        $0 == "\"" || $0 == "'" || $0 == " " || $0 == "\t" || $0 == "," || $0 == ";"
                    }) ?? tail.endIndex
                    line.replaceSubrange(r.lowerBound..<end, with: "[REDACTED]")
                    searchFrom = line.index(r.lowerBound, offsetBy: min("[REDACTED]".count, line.distance(from: r.lowerBound, to: line.endIndex)))
                }
            }
            return line
        }.joined(separator: "\n")
    }

    private static func redactOtherHomePrefixes(in line: String) -> String {
        var result = line
        for rootPrefix in ["/Users/", "/home/"] {
            var searchStart = result.startIndex
            while let range = result.range(of: rootPrefix, range: searchStart..<result.endIndex) {
                let nameStart = range.upperBound
                guard nameStart < result.endIndex else { break }
                let slashIdx = result[nameStart...].firstIndex(of: "/")
                let endIdx = slashIdx ?? result.endIndex
                let replacement = (slashIdx != nil) ? "~" : "~"
                result.replaceSubrange(range.lowerBound..<endIdx, with: replacement)
                searchStart = result.index(after: range.lowerBound)
            }
        }
        return result
    }

    private enum DiffOp: Equatable {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    private static func computeLineDiff(oldLines: [String], newLines: [String]) -> [DiffOp] {
        let diff = newLines.difference(from: oldLines)
        var removed = Set<Int>()
        var inserted: [Int: String] = [:]
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removed.insert(offset)
            case .insert(let offset, let element, _):
                inserted[offset] = element
            }
        }

        var ops: [DiffOp] = []
        var oi = 0
        var ni = 0
        while oi < oldLines.count || ni < newLines.count {
            if oi < oldLines.count && removed.contains(oi) {
                ops.append(.delete(oldLines[oi]))
                oi += 1
            } else if ni < newLines.count, let elem = inserted[ni] {
                ops.append(.insert(elem))
                ni += 1
            } else if oi < oldLines.count && ni < newLines.count {
                ops.append(.equal(oldLines[oi]))
                oi += 1
                ni += 1
            } else if oi < oldLines.count {
                ops.append(.delete(oldLines[oi]))
                oi += 1
            } else if ni < newLines.count {
                ops.append(.insert(newLines[ni]))
                ni += 1
            }
        }
        return ops
    }
}
