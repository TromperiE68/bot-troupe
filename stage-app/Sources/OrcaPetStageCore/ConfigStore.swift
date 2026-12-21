import CoreFoundation
import CryptoKit
import Darwin
import Foundation

// MARK: - Lossless JSON Value (Preserves Unknown Keys & Types)

public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init?(any value: Any) {
        if value is NSNull {
            self = .null
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                self = .bool(num.boolValue)
            } else if CFNumberIsFloatType(num) {
                let d = num.doubleValue
                guard d.isFinite else { return nil }
                self = .double(d)
            } else {
                let d = num.doubleValue
                guard d.isFinite else { return nil }
                if d >= Double(Int64.min) && d < Double(Int64.max) {
                    self = .int(num.int64Value)
                } else {
                    self = .double(d)
                }
            }
        } else if let b = value as? Bool {
            self = .bool(b)
        } else if let i = value as? Int {
            self = .int(Int64(i))
        } else if let i64 = value as? Int64 {
            self = .int(i64)
        } else if let d = value as? Double {
            guard d.isFinite else { return nil }
            self = .double(d)
        } else if let s = value as? String {
            self = .string(s)
        } else if let arr = value as? [Any] {
            var out: [JSONValue] = []
            out.reserveCapacity(arr.count)
            for item in arr {
                guard let converted = JSONValue(any: item) else { return nil }
                out.append(converted)
            }
            self = .array(out)
        } else if let dict = value as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = JSONValue(any: v) else { return nil }
                out[k] = converted
            }
            self = .object(out)
        } else {
            return nil
        }
    }

    public var foundationObject: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let b):
            return b
        case .int(let i):
            return NSNumber(value: i)
        case .double(let d):
            return NSNumber(value: d)
        case .string(let s):
            return s
        case .array(let arr):
            return arr.map { $0.foundationObject }
        case .object(let dict):
            return dict.mapValues { $0.foundationObject }
        }
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self), d.isFinite {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: JSONValue].self) {
            self = .object(dict)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let dict):
            try container.encode(dict)
        }
    }
}

struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

// MARK: - Type-Safe Reversible Entity Key (Preserves `orca:<slug>` Namespace)

/// Reversible persistence key for `StageConfig` and `PersistedStageState` maps/lists.
/// Preserves namespaced Orca bot IDs (`"orca:<slug>"`) verbatim so they never collapse `:` to `-`
/// or collide with flat IDs (`"orca-foo"`) or first-class harness IDs (`"codex"`).
/// Rejects path separators, traversal sequences, control characters, nested colons, and unknown namespaces.
public enum PersistedEntityKey: Hashable, Equatable, Sendable {
    case orcaBot(slug: String)
    case flat(id: String)

    public init?(raw: String?) {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }

        if trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            let rest = String(trimmed.dropFirst(HarnessIdNormalizer.orcaEntityPrefix.count))
            guard !rest.isEmpty,
                  !rest.contains(":"),
                  let slug = BotIdNormalizer.normalize(rest),
                  slug == rest else {
                return nil
            }
            self = .orcaBot(slug: slug)
            return
        }

        guard !trimmed.contains(":") else {
            return nil
        }
        guard let flatId = BotIdNormalizer.normalize(trimmed) else {
            return nil
        }
        self = .flat(id: flatId)
    }

    public var storageKey: String {
        switch self {
        case .orcaBot(let slug):
            return "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        case .flat(let id):
            return id
        }
    }

    public static func normalize(_ raw: String?) -> String? {
        PersistedEntityKey(raw: raw)?.storageKey
    }
}

// MARK: - Config Enums (Schema v2 + Legacy v1 Compatibility)

/// Simplified v0.5.0 display mode: follow active AI application windows or stay always visible on desktop.
public enum DisplayMode: String, Codable, Equatable, Sendable, CaseIterable {
    case follow = "follow"
    case desktop = "desktop"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "follow", "hosts", "multi-host", "multi_host", "auto", "desktop-agents", "desktop_agents", "orca", "orca-only", "orca_only":
            self = .follow
        case "desktop", "standalone", "always", "always-on-desktop", "always_on_desktop":
            self = .desktop
        default:
            return nil
        }
    }

    public var defaultHostMode: HostMode {
        switch self {
        case .follow:
            return .hosts
        case .desktop:
            return .standalone
        }
    }
}

/// Global animation & VFX activity tier.
/// - `off`: Completely static in place (no roaming, no hopping, frozen frame 0, all stage VFX particles off).
/// - `low`: Minimal, extra-calm rhythm and sparse VFX motion.
/// - `medium`: Default restrained & comfortable cadence.
/// - `high`: Lively full-tempo companion cadence.
public enum AnimationActivityLevel: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case off = "off"
    case low = "low"
    case medium = "medium"
    case high = "high"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "static", "none", "disabled", "0":
            self = .off
        case "low", "calm", "quiet", "minimal", "1":
            self = .low
        case "medium", "normal", "default", "standard", "balanced", "2":
            self = .medium
        case "high", "lively", "active", "full", "3":
            self = .high
        default:
            return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode(String.self)
        self = AnimationActivityLevel(fuzzy: raw) ?? .medium
    }

    /// True when all animations, strolling, hopping, and stage VFX are disabled (static in place).
    public var isStaticOff: Bool {
        self == .off
    }

    /// Multiplier applied to stroll/wave pause intervals (higher = calmer / less frequent strolling).
    public var strollPauseMultiplier: Double {
        switch self {
        case .off: return .infinity
        case .low: return 1.85
        case .medium: return 1.25
        case .high: return 0.85
        }
    }

    /// Multiplier applied to secondary micro-motion amplitude (bob, breath, tilt).
    public var motionAmplitudeScale: Double {
        switch self {
        case .off: return 0.0
        case .low: return 0.50
        case .medium: return 0.72
        case .high: return 1.0
        }
    }

    /// Multiplier applied to animation/VFX cadence frequency (lower = calmer rhythm).
    public var cadenceScale: Double {
        switch self {
        case .off: return 0.0
        case .low: return 0.55
        case .medium: return 0.75
        case .high: return 1.0
        }
    }

    /// Multiplier applied to sprite frame durations (higher = calmer frame playback; `.off` freezes frame 0).
    public var frameDurationScale: Double {
        switch self {
        case .off: return .infinity
        case .low: return 1.35
        case .medium: return 1.15
        case .high: return 1.0
        }
    }
}

/// Global speech bubble visual style.
/// Unified to `.orange`; `.default` is retained solely for source/config compatibility and always resolves to `.orange`.
public enum BubbleStyle: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case `default` = "default"
    case orange = "orange"

    public init(fuzzy raw: String?) {
        _ = raw
        self = .orange
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        _ = try? container.decode(String.self)
        self = .orange
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(BubbleStyle.orange.rawValue)
    }
}

public enum AppearanceScope: String, Codable, Equatable, Sendable, CaseIterable {
    case engaged
    case focused
    case all

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "engaged", "recent", "recent_and_focused", "recent-and-focused":
            self = .engaged
        case "focused", "focused_only", "focused-only", "current":
            self = .focused
        case "all", "all_activity", "all-activity", "background":
            self = .all
        default:
            return nil
        }
    }
}

public enum DockEdge: String, Codable, Equatable, Sendable, CaseIterable {
    case auto = "auto"
    case bottomLeft = "bottom-left"
    case bottomRight = "bottom-right"
    case aboveComposer = "above-composer"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "smart":
            self = .auto
        case "bottom-left", "bottom_left", "left":
            self = .bottomLeft
        case "bottom-right", "bottom_right", "right":
            self = .bottomRight
        case "above-composer", "above_composer", "composer", "center":
            self = .aboveComposer
        default:
            return nil
        }
    }
}

public enum HostMode: String, Codable, Equatable, Sendable, CaseIterable {
    case hosts = "hosts"
    case orca = "orca"
    case standalone = "standalone"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hosts", "multi-host", "multi_host", "auto", "desktop-agents", "desktop_agents":
            self = .hosts
        case "orca", "orca-only", "orca_only":
            self = .orca
        case "standalone", "desktop", "always":
            self = .standalone
        default:
            return nil
        }
    }

    public var displayMode: DisplayMode {
        switch self {
        case .hosts, .orca:
            return .follow
        case .standalone:
            return .desktop
        }
    }
}

public enum ConfigPatchSource: Equatable, Sendable {
    case localFile
    case httpAPI
}

public struct HTTPConfigPatchResult: Sendable {
    public let patch: StageConfigPatch
    public let rejectedFields: [String]

    public var hasRejections: Bool { !rejectedFields.isEmpty }
}

// MARK: - Secure File Revisions, Errors & Migration Results

public struct FileRevision: Equatable, Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let size: Int64
    public let mtimeSeconds: Int64
    public let mtimeNanoseconds: Int32
    public let mode: UInt16
    public let sha256: String

    public init(
        device: UInt64,
        inode: UInt64,
        size: Int64,
        mtimeSeconds: Int64,
        mtimeNanoseconds: Int32,
        mode: UInt16,
        sha256: String
    ) {
        self.device = device
        self.inode = inode
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.mode = mode
        self.sha256 = sha256
    }
}

public enum RevisionExpectation: Equatable, Sendable {
    case any
    case missing
    case matches(FileRevision)
}

public enum ConfigStoreError: Error, Equatable, Sendable {
    case symlinkRejected(path: String)
    case hardlinkRejected(path: String, linkCount: Int)
    case notRegularFile(path: String)
    case notDirectory(path: String)
    case ownershipMismatch(path: String, ownerUID: UInt32, expectedUID: UInt32)
    case insecurePermissions(path: String, mode: UInt16)
    case fileTooLarge(path: String, size: Int64, maxBytes: Int)
    case invalidUTF8
    case invalidJSON(detail: String)
    case invalidSchemaVersion(detail: String)
    case futureSchemaVersion(found: Int, supported: Int)
    case versionConflict(expected: RevisionExpectation, actual: FileRevision?)
    case refusedOverwriteCorrupt(detail: String)
    case refusedOverwriteFutureVersion(found: Int, supported: Int)
    case backupFailed(detail: String)
    case backupNotFound
    case ioFailure(operation: String, errnoCode: Int32)
    case serializationFailed
    case watchFailed(detail: String)
}

public enum ConfigStoreStatus: Equatable, Sendable {
    case missing
    case valid(version: Int, revision: FileRevision)
    case migrated(fromVersion: Int, toVersion: Int, backupURL: URL, actions: [String], revision: FileRevision)
    case corrupt(error: ConfigStoreError, revision: FileRevision?)
    case futureVersion(foundVersion: Int, supportedVersion: Int, revision: FileRevision)
    case insecure(error: ConfigStoreError)
}

public struct ConfigLoadResult: Equatable, Sendable {
    public let config: StageConfig
    public let status: ConfigStoreStatus
    public let revision: FileRevision?
    public let error: ConfigStoreError?
    public let migrationActions: [String]
    public let permissionsHardened: Bool
    public let usedLastValidFallback: Bool

    public var isWritable: Bool {
        switch status {
        case .missing, .valid, .migrated:
            return true
        case .corrupt, .futureVersion, .insecure:
            return false
        }
    }
}

public struct ConfigMigrationResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case missing
        case upToDate
        case migrated(fromVersion: Int, toVersion: Int, backupURL: URL, actions: [String])
        case refusedCorrupt(error: ConfigStoreError)
        case refusedFutureVersion(foundVersion: Int, supportedVersion: Int)
        case refusedInsecure(error: ConfigStoreError)
        case failed(error: ConfigStoreError)
    }

    public let outcome: Outcome
    public let config: StageConfig
    public let revision: FileRevision?
    public let status: ConfigStoreStatus
    public let permissionsHardened: Bool

    public var didMigrate: Bool {
        if case .migrated = outcome { return true }
        return false
    }
}

public struct ConfigWriteResult: Equatable, Sendable {
    public let config: StageConfig
    public let revision: FileRevision
    public let backupURL: URL?
    public let status: ConfigStoreStatus
}

public struct ConfigRestoreResult: Equatable, Sendable {
    public let config: StageConfig
    public let restoredFrom: URL
    public let revision: FileRevision
    public let status: ConfigStoreStatus
}

public enum ConfigChangeReason: String, Equatable, Sendable {
    case externalModify
    case externalDelete
    case externalPermissionChange
    case externalError
}

public struct ConfigChangeEvent: Equatable, Sendable {
    public let loadResult: ConfigLoadResult
    public let previousConfig: StageConfig
    public let reason: ConfigChangeReason
    public let occurredAt: Double
}

public struct StateLoadResult: Equatable, Sendable {
    public let state: PersistedStageState
    public let status: ConfigStoreStatus
    public let revision: FileRevision?
    public let error: ConfigStoreError?
    public let migrationActions: [String]
    public let permissionsHardened: Bool
    public let usedLastValidFallback: Bool
}

public struct StateMigrationResult: Equatable, Sendable {
    public let outcome: ConfigMigrationResult.Outcome
    public let state: PersistedStageState
    public let revision: FileRevision?
    public let status: ConfigStoreStatus
    public let permissionsHardened: Bool
}

public struct StateWriteResult: Equatable, Sendable {
    public let state: PersistedStageState
    public let revision: FileRevision
    public let backupURL: URL?
    public let status: ConfigStoreStatus
}

public struct StateRestoreResult: Equatable, Sendable {
    public let state: PersistedStageState
    public let restoredFrom: URL
    public let revision: FileRevision
    public let status: ConfigStoreStatus
}

public struct StateChangeEvent: Equatable, Sendable {
    public let loadResult: StateLoadResult
    public let previousState: PersistedStageState
    public let reason: ConfigChangeReason
    public let occurredAt: Double
}

// MARK: - Secure POSIX File I/O Helper (Shared by ConfigStore & PetStateStore)

enum SecureConfigFileIO {
    static let maxConfigBytes: Int = 1024 * 1024
    static let maxStateBytes: Int = 4 * 1024 * 1024

    struct ReadOutcome {
        let data: Data
        let revision: FileRevision
        let permissionsHardened: Bool
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func makeRevision(stat st: stat, data: Data) -> FileRevision {
        FileRevision(
            device: UInt64(st.st_dev),
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSeconds: Int64(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int32(st.st_mtimespec.tv_nsec),
            mode: UInt16(st.st_mode & 0o777),
            sha256: sha256Hex(data)
        )
    }

    static func openSecureParentDirectory(
        _ dirURL: URL,
        createIfMissing: Bool,
        hardenTo0700: Bool,
        expectedUID: uid_t = getuid()
    ) throws -> Int32? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dirURL.path) {
            if !createIfMissing {
                // Distinguish a dangling symlink at parent dir from truly missing dir.
                var lst = stat()
                if lstat(dirURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw ConfigStoreError.symlinkRejected(path: dirURL.path)
                }
                return nil
            }
            do {
                try fm.createDirectory(
                    at: dirURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                var lst = stat()
                if lstat(dirURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw ConfigStoreError.symlinkRejected(path: dirURL.path)
                }
                throw ConfigStoreError.ioFailure(operation: "mkdir", errnoCode: errno)
            }
        }

        let dirFD = open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD < 0 {
            let err = errno
            if err == ELOOP {
                throw ConfigStoreError.symlinkRejected(path: dirURL.path)
            }
            if err == ENOTDIR {
                var lst = stat()
                if lstat(dirURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw ConfigStoreError.symlinkRejected(path: dirURL.path)
                }
                throw ConfigStoreError.notDirectory(path: dirURL.path)
            }
            if err == ENOENT && !createIfMissing {
                return nil
            }
            throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: err)
        }

        var st = stat()
        guard fstat(dirFD, &st) == 0 else {
            let err = errno
            close(dirFD)
            throw ConfigStoreError.ioFailure(operation: "fstat_dir", errnoCode: err)
        }

        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            close(dirFD)
            throw ConfigStoreError.notDirectory(path: dirURL.path)
        }

        guard st.st_uid == expectedUID else {
            let owner = st.st_uid
            close(dirFD)
            throw ConfigStoreError.ownershipMismatch(path: dirURL.path, ownerUID: owner, expectedUID: expectedUID)
        }

        let perm = UInt16(st.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            close(dirFD)
            throw ConfigStoreError.insecurePermissions(path: dirURL.path, mode: perm)
        }

        if hardenTo0700 && (perm & 0o077) != 0 {
            _ = fchmod(dirFD, 0o700)
        }

        return dirFD
    }

    static func withDirectoryLock<T>(dirFD: Int32, _ body: () throws -> T) throws -> T {
        while true {
            if flock(dirFD, LOCK_EX) == 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            throw ConfigStoreError.ioFailure(operation: "flock", errnoCode: errno)
        }
        defer {
            _ = flock(dirFD, LOCK_UN)
        }
        return try body()
    }

    /// Reads a file safely relative to an already-validated parent `dirFD`.
    /// Returns `nil` if the file does not exist (`ENOENT`).
    static func readSecureFile(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        maxBytes: Int,
        hardenModeTo0600: Bool,
        expectedUID: uid_t = getuid()
    ) throws -> ReadOutcome? {
        let fd = fileName.withCString { cName in
            openat(dirFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                throw ConfigStoreError.symlinkRejected(path: displayPath)
            }
            throw ConfigStoreError.ioFailure(operation: "openat_read", errnoCode: err)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ConfigStoreError.ioFailure(operation: "fstat_read", errnoCode: errno)
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ConfigStoreError.notRegularFile(path: displayPath)
        }

        guard st.st_uid == expectedUID else {
            throw ConfigStoreError.ownershipMismatch(path: displayPath, ownerUID: st.st_uid, expectedUID: expectedUID)
        }

        guard st.st_nlink == 1 else {
            throw ConfigStoreError.hardlinkRejected(path: displayPath, linkCount: Int(st.st_nlink))
        }

        let perm = UInt16(st.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            throw ConfigStoreError.insecurePermissions(path: displayPath, mode: perm)
        }

        if st.st_size > off_t(maxBytes) {
            throw ConfigStoreError.fileTooLarge(path: displayPath, size: Int64(st.st_size), maxBytes: maxBytes)
        }

        var hardened = false
        if hardenModeTo0600 && (perm & 0o077) != 0 {
            if fchmod(fd, 0o600) == 0 {
                hardened = true
                _ = fstat(fd, &st)
            }
        }

        let data = try readAllBytes(fd: fd, maxBytes: maxBytes, displayPath: displayPath)
        // Refresh stat after reading to keep mode/mtime accurate.
        _ = fstat(fd, &st)
        let revision = makeRevision(stat: st, data: data)
        return ReadOutcome(data: data, revision: revision, permissionsHardened: hardened)
    }

    static func validateExistingTargetForReplace(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        expectedUID: uid_t = getuid()
    ) throws {
        var st = stat()
        let rc = fileName.withCString { cName in
            fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW)
        }
        if rc != 0 {
            let err = errno
            if err == ENOENT {
                return
            }
            throw ConfigStoreError.ioFailure(operation: "fstatat_target", errnoCode: err)
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw ConfigStoreError.symlinkRejected(path: displayPath)
        }
        if fileType != S_IFREG {
            throw ConfigStoreError.notRegularFile(path: displayPath)
        }
        if st.st_uid != expectedUID {
            throw ConfigStoreError.ownershipMismatch(path: displayPath, ownerUID: st.st_uid, expectedUID: expectedUID)
        }
        if st.st_nlink > 1 {
            throw ConfigStoreError.hardlinkRejected(path: displayPath, linkCount: Int(st.st_nlink))
        }
        let perm = UInt16(st.st_mode & 0o777)
        if (perm & 0o022) != 0 {
            throw ConfigStoreError.insecurePermissions(path: displayPath, mode: perm)
        }
    }

    /// Atomically writes `data` to `fileName` inside `dirFD` with `0600` mode from creation time (`O_EXCL | O_NOFOLLOW`).
    static func atomicWritePrivateFile(
        dirFD: Int32,
        fileName: String,
        displayPath: String,
        data: Data,
        expectedUID: uid_t = getuid()
    ) throws -> FileRevision {
        try validateExistingTargetForReplace(
            dirFD: dirFD,
            fileName: fileName,
            displayPath: displayPath,
            expectedUID: expectedUID
        )

        var tempName = ""
        var tempFD: Int32 = -1
        for _ in 0..<8 {
            let candidate = ".\(fileName).tmp.\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            let fd = candidate.withCString { cName in
                openat(dirFD, cName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
            }
            if fd >= 0 {
                tempName = candidate
                tempFD = fd
                break
            }
            if errno != EEXIST {
                throw ConfigStoreError.ioFailure(operation: "openat_temp", errnoCode: errno)
            }
        }
        guard tempFD >= 0 else {
            throw ConfigStoreError.ioFailure(operation: "openat_temp_exhausted", errnoCode: EEXIST)
        }

        var tempLinked = true
        defer {
            if tempFD >= 0 {
                close(tempFD)
            }
            if tempLinked {
                _ = tempName.withCString { cName in unlinkat(dirFD, cName, 0) }
            }
        }

        // Enforce 0600 explicitly regardless of process umask.
        guard fchmod(tempFD, 0o600) == 0 else {
            throw ConfigStoreError.ioFailure(operation: "fchmod_temp", errnoCode: errno)
        }

        try writeAllBytes(fd: tempFD, data: data)

        guard fsync(tempFD) == 0 else {
            throw ConfigStoreError.ioFailure(operation: "fsync_temp", errnoCode: errno)
        }

        var st = stat()
        guard fstat(tempFD, &st) == 0 else {
            throw ConfigStoreError.ioFailure(operation: "fstat_temp", errnoCode: errno)
        }

        close(tempFD)
        tempFD = -1

        // Re-check target right before atomic rename.
        try validateExistingTargetForReplace(
            dirFD: dirFD,
            fileName: fileName,
            displayPath: displayPath,
            expectedUID: expectedUID
        )

        let renameRC = tempName.withCString { cTemp in
            fileName.withCString { cDest in
                renameat(dirFD, cTemp, dirFD, cDest)
            }
        }
        guard renameRC == 0 else {
            throw ConfigStoreError.ioFailure(operation: "renameat", errnoCode: errno)
        }
        tempLinked = false

        _ = fsync(dirFD)

        // Stat final entry for exact revision metadata.
        var finalSt = stat()
        if fileName.withCString({ cName in fstatat(dirFD, cName, &finalSt, AT_SYMLINK_NOFOLLOW) }) == 0 {
            st = finalSt
        }
        return makeRevision(stat: st, data: data)
    }

    static func writeRawBackup(
        dirFD: Int32,
        baseFileName: String,
        sourceVersion: Int,
        rawData: Data,
        dirURL: URL,
        expectedUID: uid_t = getuid()
    ) throws -> URL {
        let primaryName = "\(baseFileName).v\(sourceVersion).bak"
        let primaryURL = dirURL.appendingPathComponent(primaryName)
        let primaryHash = sha256Hex(rawData)

        // Idempotent reuse if canonical backup already exists with identical raw bytes.
        if let existing = try? readSecureFile(
            dirFD: dirFD,
            fileName: primaryName,
            displayPath: primaryURL.path,
            maxBytes: max(maxConfigBytes, maxStateBytes),
            hardenModeTo0600: true,
            expectedUID: expectedUID
        ), existing.revision.sha256 == primaryHash {
            return primaryURL
        }

        var st = stat()
        let exists = primaryName.withCString { cName in
            fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) == 0
        }

        let targetName: String
        if !exists {
            targetName = primaryName
        } else {
            // Preserve the original canonical backup untouched and write a timestamped sibling backup.
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
            let stamp = formatter.string(from: Date())
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            targetName = "\(baseFileName).v\(sourceVersion).\(stamp)-\(suffix).bak"
        }

        let targetURL = dirURL.appendingPathComponent(targetName)
        do {
            _ = try atomicWritePrivateFile(
                dirFD: dirFD,
                fileName: targetName,
                displayPath: targetURL.path,
                data: rawData,
                expectedUID: expectedUID
            )
            return targetURL
        } catch let err as ConfigStoreError {
            throw ConfigStoreError.backupFailed(detail: "\(err)")
        }
    }

    static func listBackupURLs(
        dirURL: URL,
        baseFileName: String,
        expectedUID: uid_t = getuid()
    ) -> [URL] {
        guard let dirFD = try? openSecureParentDirectory(
            dirURL,
            createIfMissing: false,
            hardenTo0700: false,
            expectedUID: expectedUID
        ) else {
            return []
        }
        defer { close(dirFD) }

        let dupFD = dup(dirFD)
        guard dupFD >= 0, let handle = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return []
        }
        defer { closedir(handle) }

        let prefix = "\(baseFileName).v"
        var candidates: [(url: URL, mtime: Double)] = []
        while let entryPtr = readdir(handle) {
            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard name.hasPrefix(prefix), name.hasSuffix(".bak"), !name.hasPrefix(".") else {
                continue
            }
            var st = stat()
            guard name.withCString({ cName in fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) }) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == expectedUID,
                  st.st_nlink == 1,
                  (st.st_mode & 0o022) == 0 else {
                continue
            }
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            candidates.append((dirURL.appendingPathComponent(name), mtime))
        }

        return candidates.sorted { lhs, rhs in
            if lhs.mtime != rhs.mtime {
                return lhs.mtime > rhs.mtime
            }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }.map { $0.url }
    }

    static func parseStrictJSONObject(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, String(data: data, encoding: .utf8) != nil else {
            throw ConfigStoreError.invalidUTF8
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ConfigStoreError.invalidJSON(detail: error.localizedDescription)
        }
        guard let obj = parsed as? [String: Any] else {
            throw ConfigStoreError.invalidJSON(detail: "Top-level JSON value must be an object")
        }
        return obj
    }

    static func extractSchemaVersion(from obj: [String: Any]) throws -> Int {
        let hasCamel = obj.keys.contains("schemaVersion")
        let hasSnake = obj.keys.contains("schema_version")
        if !hasCamel && !hasSnake {
            return 1
        }
        func strictInt(_ raw: Any) throws -> Int {
            guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                throw ConfigStoreError.invalidSchemaVersion(detail: "schemaVersion must be an integer")
            }
            if CFNumberIsFloatType(num) {
                throw ConfigStoreError.invalidSchemaVersion(detail: "schemaVersion must not be floating-point")
            }
            let value = num.intValue
            guard value >= 1 else {
                throw ConfigStoreError.invalidSchemaVersion(detail: "schemaVersion must be >= 1")
            }
            return value
        }

        if hasCamel && hasSnake {
            let v1 = try strictInt(obj["schemaVersion"]!)
            let v2 = try strictInt(obj["schema_version"]!)
            guard v1 == v2 else {
                throw ConfigStoreError.invalidSchemaVersion(detail: "Conflicting schemaVersion and schema_version")
            }
            return v1
        }
        return try strictInt((hasCamel ? obj["schemaVersion"] : obj["schema_version"])!)
    }

    static func discoverKnownOrcaBotIds(in botsDirectory: URL, expectedUID: uid_t = getuid()) -> Set<String> {
        guard let dirFD = try? openSecureParentDirectory(
            botsDirectory,
            createIfMissing: false,
            hardenTo0700: false,
            expectedUID: expectedUID
        ) else {
            return []
        }
        defer { close(dirFD) }

        let dupFD = dup(dirFD)
        guard dupFD >= 0, let handle = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return []
        }
        defer { closedir(handle) }

        var ids: Set<String> = []
        while let entryPtr = readdir(handle) {
            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard !name.isEmpty,
                  !name.hasPrefix("."),
                  !name.contains(":"),
                  !name.contains("/"),
                  !name.contains("\\"),
                  !name.contains(".."),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { continue }
            guard let botId = BotIdNormalizer.normalize(name),
                  botId == name.lowercased(),
                  !BotIdNormalizer.isGroupBotSlug(botId) else { continue }

            let botDirFD = name.withCString { cName in
                openat(dirFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard botDirFD >= 0 else { continue }
            defer { close(botDirFD) }

            var dirSt = stat()
            guard fstat(botDirFD, &dirSt) == 0,
                  (dirSt.st_mode & S_IFMT) == S_IFDIR,
                  dirSt.st_uid == expectedUID else {
                continue
            }

            let jsonFD = openat(botDirFD, "bot.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard jsonFD >= 0 else { continue }
            defer { close(jsonFD) }

            var jsonSt = stat()
            if fstat(jsonFD, &jsonSt) == 0,
               (jsonSt.st_mode & S_IFMT) == S_IFREG,
               jsonSt.st_uid == expectedUID {
                ids.insert(botId)
            }
        }
        return ids
    }

    private static func readAllBytes(fd: Int32, maxBytes: Int, displayPath: String) throws -> Data {
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var result = Data()
        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return read(fd, base, chunkSize)
            }
            if n > 0 {
                if result.count + n > maxBytes {
                    throw ConfigStoreError.fileTooLarge(
                        path: displayPath,
                        size: Int64(result.count + n),
                        maxBytes: maxBytes
                    )
                }
                result.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                throw ConfigStoreError.ioFailure(operation: "read", errnoCode: err)
            }
        }
        return result
    }

    private static func writeAllBytes(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    throw ConfigStoreError.ioFailure(operation: "write", errnoCode: errno)
                }
            }
        }
    }
}

// MARK: - Parent Directory Watcher (Debounced, Handles Atomic Renames & Self-Write Exclusion)

final class DirectoryFileWatcher: @unchecked Sendable {
    private let fileURL: URL
    private let parentURL: URL
    private let fileName: String
    private let debounceInterval: TimeInterval
    private let watcherQueue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let onDebouncedEvent: () -> Void
    private let expectedUID: uid_t

    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var currentFileInode: UInt64?
    private var pendingWorkItem: DispatchWorkItem?
    private let activeLock = NSLock()
    private var _active = false

    private var active: Bool {
        get {
            activeLock.lock()
            defer { activeLock.unlock() }
            return _active
        }
        set {
            activeLock.lock()
            _active = newValue
            activeLock.unlock()
        }
    }

    init(
        fileURL: URL,
        debounceInterval: TimeInterval,
        callbackQueue: DispatchQueue,
        expectedUID: uid_t = getuid(),
        onDebouncedEvent: @escaping () -> Void
    ) {
        self.fileURL = fileURL
        self.parentURL = fileURL.deletingLastPathComponent()
        self.fileName = fileURL.lastPathComponent
        self.debounceInterval = max(0.01, debounceInterval)
        self.watcherQueue = DispatchQueue(label: "com.orca-pet-stage.watcher.\(UUID().uuidString.prefix(8))")
        self.callbackQueue = callbackQueue
        self.expectedUID = expectedUID
        self.onDebouncedEvent = onDebouncedEvent
    }

    var isActive: Bool {
        active
    }

    func start() -> Result<Void, ConfigStoreError> {
        watcherQueue.sync {
            stopLocked()
            let dirFD = open(parentURL.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirFD < 0 {
                let err = errno
                if err == ELOOP {
                    return .failure(.symlinkRejected(path: parentURL.path))
                }
                return .failure(.watchFailed(detail: "open parent dir failed (errno=\(err))"))
            }
            var dirSt = stat()
            guard fstat(dirFD, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else {
                let err = errno
                close(dirFD)
                return .failure(.watchFailed(detail: "fstat parent dir failed (errno=\(err))"))
            }
            guard dirSt.st_uid == expectedUID else {
                let owner = dirSt.st_uid
                close(dirFD)
                return .failure(.ownershipMismatch(path: parentURL.path, ownerUID: owner, expectedUID: expectedUID))
            }
            let perm = UInt16(dirSt.st_mode & 0o777)
            if (perm & 0o022) != 0 {
                close(dirFD)
                return .failure(.insecurePermissions(path: parentURL.path, mode: perm))
            }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename, .delete, .attrib, .extend, .revoke],
                queue: watcherQueue
            )
            source.setEventHandler { [weak self] in
                self?.handleFilesystemEvent()
            }
            source.setCancelHandler {
                close(dirFD)
            }
            self.dirSource = source
            self.active = true
            source.resume()
            rearmFileSourceLocked()
            return .success(())
        }
    }

    func stop() {
        watcherQueue.sync {
            stopLocked()
        }
    }

    func dispatchCallback(_ block: @escaping @Sendable () -> Void) {
        callbackQueue.async(execute: block)
    }

    deinit {
        // Cancel directly without watcherQueue.sync (deinit may execute on watcherQueue).
        active = false
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        fileSource?.cancel()
        fileSource = nil
        dirSource?.cancel()
        dirSource = nil
    }

    private func handleFilesystemEvent() {
        guard active else { return }
        rearmFileSourceLocked()
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            self.onDebouncedEvent()
        }
        pendingWorkItem = item
        watcherQueue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    private func rearmFileSourceLocked() {
        let dirFD = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            cancelFileSourceLocked()
            return
        }
        defer { close(dirFD) }

        var st = stat()
        let exists = fileName.withCString { cName in
            fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) == 0
        }
        guard exists, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == expectedUID else {
            cancelFileSourceLocked()
            return
        }
        let inode = UInt64(st.st_ino)
        if inode == currentFileInode && fileSource != nil {
            return
        }
        cancelFileSourceLocked()

        let fileFD = fileName.withCString { cName in
            openat(dirFD, cName, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fileFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .rename, .delete, .attrib, .extend, .revoke],
            queue: watcherQueue
        )
        source.setEventHandler { [weak self] in
            self?.handleFilesystemEvent()
        }
        source.setCancelHandler {
            close(fileFD)
        }
        self.fileSource = source
        self.currentFileInode = inode
        source.resume()
    }

    private func cancelFileSourceLocked() {
        if let src = fileSource {
            fileSource = nil
            currentFileInode = nil
            src.cancel()
        } else {
            currentFileInode = nil
        }
    }

    private func stopLocked() {
        active = false
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        cancelFileSourceLocked()
        if let src = dirSource {
            dirSource = nil
            src.cancel()
        }
    }
}

// MARK: - StageConfig (Schema v2 + Legacy v1 Compatibility)

public struct StageConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 2
    public static let maxConcurrentPetsRange: ClosedRange<Int> = 1...20
    public static let defaultMaxConcurrentPets: Int = 3
    public static let lingerSecondsRange: ClosedRange<Double> = 0.0...300.0
    public static let defaultLingerSeconds: Double = SessionAggregationPolicy.doneTTLSec

    public var schemaVersion: Int
    /// Simplified v0.5.0 display mode (`follow` or `desktop`).
    public var displayMode: DisplayMode
    /// Recoverable pause flag (replaces single-way-door legacy `enabled=false`).
    public var paused: Bool
    /// Optional Unix epoch seconds when a timed pause automatically expires (`nil` = paused until resumed).
    public var pauseUntil: Double?
    /// Per-bot / per-harness "always show" pins (replaces global `showDiscoveredBots`).
    public var pinnedBots: [String]
    /// SHA-256 hex digest of the user-confirmed `ttsSpeakCommand` (local-only privileged field).
    public var ttsCommandConfirmedHash: String?
    /// `true` when `ttsSpeakCommand` was migrated from v1 or changed without explicit confirmation.
    public var ttsCommandPendingConfirmation: Bool
    /// Preserved unknown top-level JSON keys from disk so future/user keys survive round-trips.
    public var unknownFields: [String: JSONValue]

    public var enabled: Bool
    public var dutyBot: String?
    public var spriteScale: Double
    public var bubbleDurationSec: Double
    /// Unified global speech bubble style (always `.orange`; legacy `"default"`/missing/unknown values resolve to `.orange`).
    public var bubbleStyle: BubbleStyle {
        didSet {
            if bubbleStyle != .orange {
                bubbleStyle = .orange
            }
        }
    }
    /// Explicit language override (`"en"` or `"zh"`). When `nil`, resolves automatically from system locale.
    public var languageOverride: StageLanguage?
    public var petsDirs: [String]
    public var botPets: [String: String]
    public var botColors: [String: String]
    public var statusMessages: StatusMessageBank
    public var ttsStatusUrl: String?
    public var ttsSpeakUrl: String?
    public var ttsSpeakCommand: String?
    public var allowNonLoopbackTts: Bool
    public var ttsSpeakEnabled: Bool
    public var ttsSpeakEmotion: String
    public var clickCooldownSec: Double
    public var clickPhrases: [String]?
    public var botClickPhrases: [String: [String]]
    public var trackAllWorkspaces: Bool
    /// When `true`, all discovered bots in `~/.orca/bots/*/bot.json` roam on screen as interactive desktop pets.
    public var showDiscoveredBots: Bool
    /// Controls which bots may appear automatically on stage (`all` by default).
    public var appearanceScope: AppearanceScope
    /// Rolling engagement window (seconds) for `engaged` scope (default 600s = 10 min).
    public var engagedWindowSec: Double
    /// Maximum number of concurrent visible non-resident pets on stage (default 3, range 1...20).
    public var maxConcurrentPets: Int
    /// Global stage appearance mode while working (`false` = existing on-demand/follow behavior, `true` = keep visible while working).
    public var keepVisibleWhileWorking: Bool
    /// Global linger duration in seconds after a task finishes (`0.0` = immediate exit, default `6.0` matching `SessionAggregationPolicy.doneTTLSec`, range `0.0...300.0`).
    public var lingerSeconds: Double
    /// Optional per-bot overrides for `keepVisibleWhileWorking`, keyed by canonical ID (`orca:<slug>` or canonical harness ID). Missing key inherits global.
    public var botKeepVisibleWhileWorking: [String: Bool]
    /// Optional per-bot overrides for `lingerSeconds`, keyed by canonical ID (`orca:<slug>` or canonical harness ID). Missing key inherits global.
    public var botLingerSeconds: [String: Double]
    /// Smart edge docking mode (`auto`, `bottom-left`, `bottom-right`, `above-composer`).
    public var dockEdge: DockEdge
    /// Default bottom safety margin (pt) above Orca's bottom edge when using `above-composer` / narrow windows.
    public var bottomSafeInset: Double
    /// Horizontal roam radius (pt) around a user-dropped home anchor.
    public var roamRadiusPt: Double
    /// Desktop host tracking mode (`hosts`, `orca`, `standalone`) retained for v1 caller compatibility.
    public var hostMode: HostMode
    /// Additional user-configured desktop host bundle IDs or app names (local `config.json` only).
    public var customHostApps: [String]
    /// Snap pets dragged to the left/right screen edge into half-body peek mode.
    public var edgePeekEnabled: Bool
    /// Hide pets when a non-host foreground window enters fullscreen on the same display.
    public var hideInFullscreen: Bool
    /// Temporarily pass clicks through hovered pets while holding Option alone.
    public var optionPassthroughEnabled: Bool
    /// Play a light native tap chime when a bot enters `asking` state.
    public var askingSoundEnabled: Bool
    /// Play a soft native double chime when a bot finishes a task (off by default to avoid competing with TTS).
    public var doneSoundEnabled: Bool
    /// Show cross-bot handoff/collab animations, links, and facing choreography.
    public var interactionEffectsEnabled: Bool
    /// Show 16-bit stage pixel particle effects (always gated by system Reduce Motion).
    public var pixelParticlesEnabled: Bool
    /// Global animation activity tier (`off` = static in place, `low`, `medium` default calm, `high`).
    public var animationActivity: AnimationActivityLevel
    /// Optional read-only listener for CrossPet state files (local `config.json` only).
    public var crosspetBridgeEnabled: Bool
    /// CrossPet state directory path (local `config.json` only; validated non-symlink directory).
    public var crosspetStateDir: String

    public static let defaultPetsDirs: [String] = [
        "~/.config/orca-pet-stage/pets"
    ]
    public static let defaultCrosspetStateDir: String = "/tmp/crosspet"

    static let knownJSONKeys: Set<String> = [
        "schemaVersion", "schema_version",
        "displayMode", "display_mode",
        "paused",
        "pauseUntil", "pause_until",
        "pinnedBots", "pinned_bots",
        "ttsCommandConfirmedHash", "tts_command_confirmed_hash",
        "ttsCommandPendingConfirmation", "tts_command_pending_confirmation",
        "tts_command_confirmed", "ttsCommandConfirmed",
        "tts_speak_command_configured",
        "enabled",
        "dutyBot", "duty_bot",
        "spriteScale", "sprite_scale",
        "bubbleDurationSec", "bubble_duration_sec",
        "bubbleStyle", "bubble_style",
        "language",
        "languageOverride", "language_override",
        "petsDirs", "pets_dirs",
        "botPets", "bot_pets",
        "botColors", "bot_colors",
        "statusMessages", "status_messages",
        "ttsStatusUrl", "tts_status_url",
        "ttsSpeakUrl", "tts_speak_url",
        "ttsSpeakCommand", "tts_speak_command",
        "allowNonLoopbackTts", "allow_non_loopback_tts",
        "ttsSpeakEnabled", "tts_speak_enabled",
        "ttsSpeakEmotion", "tts_speak_emotion",
        "clickCooldownSec", "click_cooldown_sec",
        "clickPhrases", "click_phrases",
        "botClickPhrases", "bot_click_phrases",
        "trackAllWorkspaces", "track_all_workspaces",
        "showDiscoveredBots", "show_discovered_bots",
        "appearanceScope", "appearance_scope",
        "engagedWindowSec", "engaged_window_sec",
        "maxConcurrentPets", "max_concurrent_pets",
        "maxVisiblePets", "max_visible_pets",
        "keepVisibleWhileWorking", "keep_visible_while_working",
        "lingerSeconds", "linger_seconds",
        "botKeepVisibleWhileWorking", "bot_keep_visible_while_working",
        "botLingerSeconds", "bot_linger_seconds",
        "dockEdge", "dock_edge",
        "bottomSafeInset", "bottom_safe_inset",
        "roamRadiusPt", "roam_radius_pt",
        "hostMode", "host_mode",
        "customHostApps", "custom_host_apps",
        "edgePeekEnabled", "edge_peek_enabled",
        "hideInFullscreen", "hide_in_fullscreen",
        "optionPassthroughEnabled", "option_passthrough_enabled",
        "askingSoundEnabled", "asking_sound_enabled",
        "doneSoundEnabled", "done_sound_enabled",
        "interactionEffectsEnabled", "interaction_effects_enabled",
        "pixelParticlesEnabled", "pixel_particles_enabled",
        "animationActivity", "animation_activity",
        "crosspetBridgeEnabled", "crosspet_bridge_enabled",
        "crosspetStateDir", "crosspet_state_dir"
    ]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case displayMode
        case paused
        case pauseUntil
        case pinnedBots
        case ttsCommandConfirmedHash
        case ttsCommandPendingConfirmation
        case enabled
        case dutyBot
        case spriteScale
        case bubbleDurationSec
        case bubbleStyle
        case language
        case languageOverride
        case petsDirs
        case botPets
        case botColors
        case statusMessages
        case ttsStatusUrl
        case ttsSpeakUrl
        case ttsSpeakCommand
        case allowNonLoopbackTts
        case ttsSpeakEnabled
        case ttsSpeakEmotion
        case clickCooldownSec
        case clickPhrases
        case botClickPhrases
        case trackAllWorkspaces
        case showDiscoveredBots
        case appearanceScope
        case engagedWindowSec
        case maxConcurrentPets
        case keepVisibleWhileWorking
        case lingerSeconds
        case botKeepVisibleWhileWorking
        case botLingerSeconds
        case dockEdge
        case bottomSafeInset
        case roamRadiusPt
        case hostMode
        case customHostApps
        case edgePeekEnabled
        case hideInFullscreen
        case optionPassthroughEnabled
        case askingSoundEnabled
        case doneSoundEnabled
        case interactionEffectsEnabled
        case pixelParticlesEnabled
        case animationActivity
        case crosspetBridgeEnabled
        case crosspetStateDir
    }

    public var language: StageLanguage {
        languageOverride ?? StageLanguage.systemPreferred()
    }

    /// Convenience alias reusing `maxConcurrentPets` as single source of truth.
    public var maxVisiblePets: Int {
        get { maxConcurrentPets }
        set { maxConcurrentPets = Self.clampMaxConcurrentPets(newValue) }
    }

    public static let `default` = StageConfig(
        schemaVersion: StageConfig.currentSchemaVersion,
        displayMode: .follow,
        paused: false,
        pauseUntil: nil,
        pinnedBots: [],
        ttsCommandConfirmedHash: nil,
        ttsCommandPendingConfirmation: false,
        unknownFields: [:],
        enabled: true,
        dutyBot: nil,
        spriteScale: 1.0,
        bubbleDurationSec: 7.0,
        bubbleStyle: .orange,
        languageOverride: nil,
        petsDirs: defaultPetsDirs,
        botPets: [:],
        botColors: [:],
        statusMessages: .empty,
        ttsStatusUrl: nil,
        ttsSpeakUrl: nil,
        ttsSpeakCommand: nil,
        allowNonLoopbackTts: false,
        ttsSpeakEnabled: true,
        ttsSpeakEmotion: "neutral",
        clickCooldownSec: 3.5,
        clickPhrases: nil,
        botClickPhrases: [:],
        trackAllWorkspaces: false,
        showDiscoveredBots: false,
        appearanceScope: .all,
        engagedWindowSec: 600.0,
        maxConcurrentPets: defaultMaxConcurrentPets,
        keepVisibleWhileWorking: false,
        lingerSeconds: defaultLingerSeconds,
        botKeepVisibleWhileWorking: [:],
        botLingerSeconds: [:],
        dockEdge: .auto,
        bottomSafeInset: 156.0,
        roamRadiusPt: 75.0,
        hostMode: .hosts,
        customHostApps: [],
        edgePeekEnabled: true,
        hideInFullscreen: true,
        optionPassthroughEnabled: true,
        askingSoundEnabled: true,
        doneSoundEnabled: false,
        interactionEffectsEnabled: true,
        pixelParticlesEnabled: true,
        animationActivity: .medium,
        crosspetBridgeEnabled: false,
        crosspetStateDir: defaultCrosspetStateDir
    )

    public init(
        schemaVersion: Int = StageConfig.currentSchemaVersion,
        displayMode: DisplayMode? = nil,
        paused: Bool = false,
        pauseUntil: Double? = nil,
        pinnedBots: [String] = [],
        ttsCommandConfirmedHash: String? = nil,
        ttsCommandPendingConfirmation: Bool = false,
        unknownFields: [String: JSONValue] = [:],
        enabled: Bool = true,
        dutyBot: String? = nil,
        spriteScale: Double = 1.0,
        bubbleDurationSec: Double = 7.0,
        bubbleStyle: BubbleStyle = .orange,
        languageOverride: StageLanguage? = nil,
        language: StageLanguage? = nil,
        petsDirs: [String] = StageConfig.defaultPetsDirs,
        botPets: [String: String] = [:],
        botColors: [String: String] = [:],
        statusMessages: StatusMessageBank = .empty,
        ttsStatusUrl: String? = nil,
        ttsSpeakUrl: String? = nil,
        ttsSpeakCommand: String? = nil,
        allowNonLoopbackTts: Bool = false,
        ttsSpeakEnabled: Bool = true,
        ttsSpeakEmotion: String = "neutral",
        clickCooldownSec: Double = 3.5,
        clickPhrases: [String]? = nil,
        botClickPhrases: [String: [String]] = [:],
        trackAllWorkspaces: Bool = false,
        showDiscoveredBots: Bool = false,
        appearanceScope: AppearanceScope = .all,
        engagedWindowSec: Double = 600.0,
        maxConcurrentPets: Int = StageConfig.defaultMaxConcurrentPets,
        keepVisibleWhileWorking: Bool = false,
        lingerSeconds: Double = StageConfig.defaultLingerSeconds,
        botKeepVisibleWhileWorking: [String: Bool] = [:],
        botLingerSeconds: [String: Double] = [:],
        dockEdge: DockEdge = .auto,
        bottomSafeInset: Double = 156.0,
        roamRadiusPt: Double = 75.0,
        hostMode: HostMode = .hosts,
        customHostApps: [String] = [],
        edgePeekEnabled: Bool = true,
        hideInFullscreen: Bool = true,
        optionPassthroughEnabled: Bool = true,
        askingSoundEnabled: Bool = true,
        doneSoundEnabled: Bool = false,
        interactionEffectsEnabled: Bool = true,
        pixelParticlesEnabled: Bool = true,
        animationActivity: AnimationActivityLevel = .medium,
        crosspetBridgeEnabled: Bool = false,
        crosspetStateDir: String = StageConfig.defaultCrosspetStateDir
    ) {
        self.schemaVersion = max(1, schemaVersion)
        self.hostMode = hostMode
        self.displayMode = displayMode ?? hostMode.displayMode

        // Keep legacy `enabled` and recoverable `paused` synchronized (no dead-end `enabled=false, paused=false`).
        let effectivePaused = paused || !enabled
        self.paused = effectivePaused
        if effectivePaused, let until = pauseUntil, until.isFinite, until > 0 {
            self.pauseUntil = until
        } else {
            self.pauseUntil = nil
        }
        self.enabled = !effectivePaused

        self.pinnedBots = Self.cleanBotIdList(pinnedBots)
        self.unknownFields = unknownFields.filter { !Self.knownJSONKeys.contains($0.key) }

        self.dutyBot = PersistedEntityKey.normalize(dutyBot)
        self.spriteScale = Self.clampScale(spriteScale)
        self.bubbleDurationSec = Self.clampBubbleDuration(bubbleDurationSec)
        _ = bubbleStyle
        self.bubbleStyle = .orange
        self.languageOverride = languageOverride ?? language
        self.petsDirs = petsDirs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var normalizedPets: [String: String] = [:]
        for (rawBot, rawPet) in botPets {
            guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
            let trimmedPet = rawPet.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPet.isEmpty {
                normalizedPets[botId] = trimmedPet
            }
        }
        self.botPets = normalizedPets

        var normalizedColors: [String: String] = [:]
        for (rawBot, rawHex) in botColors {
            guard let botId = PersistedEntityKey.normalize(rawBot),
                  let rgb = BotRGB(hexString: rawHex) else { continue }
            normalizedColors[botId] = rgb.hexString
        }
        self.botColors = normalizedColors

        self.statusMessages = statusMessages
        let trimmedStatus = ttsStatusUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsStatusUrl = (trimmedStatus?.isEmpty == false) ? trimmedStatus : nil
        let trimmedSpeak = ttsSpeakUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsSpeakUrl = (trimmedSpeak?.isEmpty == false) ? trimmedSpeak : nil

        let trimmedCmd = ttsSpeakCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCmd = (trimmedCmd?.isEmpty == false) ? trimmedCmd : nil
        self.ttsSpeakCommand = normalizedCmd

        if let cmd = normalizedCmd {
            let expectedHash = Self.commandFingerprint(cmd)
            let cleanedHash = ttsCommandConfirmedHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !ttsCommandPendingConfirmation,
               let hash = cleanedHash,
               AuthTokenManager.constantTimeEqual(hash, expectedHash) {
                self.ttsCommandConfirmedHash = hash
                self.ttsCommandPendingConfirmation = false
            } else {
                self.ttsCommandConfirmedHash = nil
                self.ttsCommandPendingConfirmation = true
            }
        } else {
            self.ttsCommandConfirmedHash = nil
            self.ttsCommandPendingConfirmation = false
        }

        self.allowNonLoopbackTts = allowNonLoopbackTts
        self.ttsSpeakEnabled = ttsSpeakEnabled
        let trimmedEmotion = ttsSpeakEmotion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsSpeakEmotion = trimmedEmotion.isEmpty ? "neutral" : trimmedEmotion
        self.clickCooldownSec = Self.clampClickCooldown(clickCooldownSec)
        self.clickPhrases = Self.cleanPhraseList(clickPhrases)

        var normalizedBotPhrases: [String: [String]] = [:]
        for (rawBot, phrases) in botClickPhrases {
            guard let botId = PersistedEntityKey.normalize(rawBot),
                  let cleaned = Self.cleanPhraseList(phrases) else { continue }
            normalizedBotPhrases[botId] = cleaned
        }
        self.botClickPhrases = normalizedBotPhrases

        self.trackAllWorkspaces = trackAllWorkspaces
        self.showDiscoveredBots = showDiscoveredBots
        self.appearanceScope = appearanceScope
        self.engagedWindowSec = Self.clampEngagedWindowSec(engagedWindowSec)
        self.maxConcurrentPets = Self.clampMaxConcurrentPets(maxConcurrentPets)
        self.keepVisibleWhileWorking = keepVisibleWhileWorking
        self.lingerSeconds = Self.clampLingerSeconds(lingerSeconds)
        self.botKeepVisibleWhileWorking = Self.normalizeBotKeepVisibleMap(botKeepVisibleWhileWorking)
        self.botLingerSeconds = Self.normalizeBotLingerMap(botLingerSeconds)
        self.dockEdge = dockEdge
        self.bottomSafeInset = Self.clampBottomSafeInset(bottomSafeInset)
        self.roamRadiusPt = Self.clampRoamRadius(roamRadiusPt)
        self.customHostApps = Self.cleanHostAppList(customHostApps)
        self.edgePeekEnabled = edgePeekEnabled
        self.hideInFullscreen = hideInFullscreen
        self.optionPassthroughEnabled = optionPassthroughEnabled
        self.askingSoundEnabled = askingSoundEnabled
        self.doneSoundEnabled = doneSoundEnabled
        self.interactionEffectsEnabled = interactionEffectsEnabled
        self.pixelParticlesEnabled = pixelParticlesEnabled
        self.animationActivity = animationActivity
        self.crosspetBridgeEnabled = crosspetBridgeEnabled
        let trimmedCrosspetDir = crosspetStateDir.trimmingCharacters(in: .whitespacesAndNewlines)
        self.crosspetStateDir = trimmedCrosspetDir.isEmpty ? Self.defaultCrosspetStateDir : trimmedCrosspetDir
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StageConfig.default
        let decodedSchema = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let decodedEnabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        let decodedPaused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? (decodedSchema < 2 ? !decodedEnabled : false)
        let decodedPauseUntil = try c.decodeIfPresent(Double.self, forKey: .pauseUntil)
        let decodedHostMode = try c.decodeIfPresent(HostMode.self, forKey: .hostMode) ?? d.hostMode
        let decodedDisplayMode = try c.decodeIfPresent(DisplayMode.self, forKey: .displayMode) ?? decodedHostMode.displayMode

        let explicitLangOverride = try c.decodeIfPresent(StageLanguage.self, forKey: .languageOverride)
        let fallbackLangRaw = try c.decodeIfPresent(String.self, forKey: .language)
        let resolvedLangOverride: StageLanguage?
        if let explicitLangOverride {
            resolvedLangOverride = explicitLangOverride
        } else if let fallbackLangRaw {
            let lower = fallbackLangRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            resolvedLangOverride = (lower.isEmpty || lower == "auto" || lower == "system") ? nil : StageLanguage(fuzzy: lower)
        } else {
            resolvedLangOverride = nil
        }

        var extras: [String: JSONValue] = [:]
        let dynamicContainer = try decoder.container(keyedBy: DynamicCodingKey.self)
        for key in dynamicContainer.allKeys where !Self.knownJSONKeys.contains(key.stringValue) {
            if let value = try? dynamicContainer.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }

        let decodedCommand = try c.decodeIfPresent(String.self, forKey: .ttsSpeakCommand)
        let decodedConfirmedHash = try c.decodeIfPresent(String.self, forKey: .ttsCommandConfirmedHash)
        let decodedPending = try c.decodeIfPresent(Bool.self, forKey: .ttsCommandPendingConfirmation) ?? (decodedSchema < 2 && decodedCommand != nil)

        let decodedBubbleStyle: BubbleStyle = .orange

        func decodeJSONValue(keys: [String]) -> JSONValue? {
            for key in keys {
                if let codingKey = DynamicCodingKey(stringValue: key),
                   dynamicContainer.contains(codingKey),
                   let val = try? dynamicContainer.decode(JSONValue.self, forKey: codingKey) {
                    return val
                }
            }
            return nil
        }

        let decodedMaxConcurrentPets: Int = {
            if let val = decodeJSONValue(keys: ["maxConcurrentPets", "max_concurrent_pets", "maxVisiblePets", "max_visible_pets"]) {
                switch val {
                case .int(let i) where i >= Int64(Int.min) && i <= Int64(Int.max):
                    return Int(i)
                case .double(let d) where d.isFinite && d >= Double(Int.min) && d <= Double(Int.max):
                    return Int(d)
                default:
                    return d.maxConcurrentPets
                }
            }
            return d.maxConcurrentPets
        }()

        let decodedKeepVisible: Bool = {
            if case .bool(let b)? = decodeJSONValue(keys: ["keepVisibleWhileWorking", "keep_visible_while_working"]) {
                return b
            }
            return d.keepVisibleWhileWorking
        }()

        let decodedLingerSeconds: Double = {
            if let val = decodeJSONValue(keys: ["lingerSeconds", "linger_seconds"]) {
                switch val {
                case .double(let x) where x.isFinite:
                    return x
                case .int(let i):
                    return Double(i)
                default:
                    return d.lingerSeconds
                }
            }
            return d.lingerSeconds
        }()

        let decodedBotKeepVisible: [String: Bool] = {
            if case .object(let map)? = decodeJSONValue(keys: ["botKeepVisibleWhileWorking", "bot_keep_visible_while_working"]) {
                var raw: [String: Bool] = [:]
                for (k, v) in map {
                    if case .bool(let b) = v {
                        raw[k] = b
                    }
                }
                return Self.normalizeBotKeepVisibleMap(raw)
            }
            return d.botKeepVisibleWhileWorking
        }()

        let decodedBotLingerSeconds: [String: Double] = {
            if case .object(let map)? = decodeJSONValue(keys: ["botLingerSeconds", "bot_linger_seconds"]) {
                var raw: [String: Double] = [:]
                for (k, v) in map {
                    switch v {
                    case .double(let x) where x.isFinite:
                        raw[k] = x
                    case .int(let i):
                        raw[k] = Double(i)
                    default:
                        break
                    }
                }
                return Self.normalizeBotLingerMap(raw)
            }
            return d.botLingerSeconds
        }()

        let decodedPixelParticlesEnabled: Bool = {
            if case .bool(let b)? = decodeJSONValue(keys: ["pixelParticlesEnabled", "pixel_particles_enabled"]) {
                return b
            }
            return d.pixelParticlesEnabled
        }()

        let decodedAnimationActivity: AnimationActivityLevel = {
            if case .string(let s)? = decodeJSONValue(keys: ["animationActivity", "animation_activity"]),
               let parsed = AnimationActivityLevel(fuzzy: s) {
                return parsed
            }
            return d.animationActivity
        }()

        self.init(
            schemaVersion: decodedSchema < 2 ? Self.currentSchemaVersion : decodedSchema,
            displayMode: decodedDisplayMode,
            paused: decodedPaused || !decodedEnabled,
            pauseUntil: decodedPauseUntil,
            pinnedBots: try c.decodeIfPresent([String].self, forKey: .pinnedBots) ?? d.pinnedBots,
            ttsCommandConfirmedHash: decodedSchema < 2 ? nil : decodedConfirmedHash,
            ttsCommandPendingConfirmation: decodedPending,
            unknownFields: extras,
            enabled: !(decodedPaused || !decodedEnabled),
            dutyBot: try c.decodeIfPresent(String.self, forKey: .dutyBot),
            spriteScale: try c.decodeIfPresent(Double.self, forKey: .spriteScale) ?? d.spriteScale,
            bubbleDurationSec: try c.decodeIfPresent(Double.self, forKey: .bubbleDurationSec) ?? d.bubbleDurationSec,
            bubbleStyle: decodedBubbleStyle,
            languageOverride: resolvedLangOverride,
            petsDirs: try c.decodeIfPresent([String].self, forKey: .petsDirs) ?? d.petsDirs,
            botPets: try c.decodeIfPresent([String: String].self, forKey: .botPets) ?? d.botPets,
            botColors: try c.decodeIfPresent([String: String].self, forKey: .botColors) ?? d.botColors,
            statusMessages: try c.decodeIfPresent(StatusMessageBank.self, forKey: .statusMessages) ?? d.statusMessages,
            ttsStatusUrl: try c.decodeIfPresent(String.self, forKey: .ttsStatusUrl),
            ttsSpeakUrl: try c.decodeIfPresent(String.self, forKey: .ttsSpeakUrl),
            ttsSpeakCommand: decodedCommand,
            allowNonLoopbackTts: try c.decodeIfPresent(Bool.self, forKey: .allowNonLoopbackTts) ?? d.allowNonLoopbackTts,
            ttsSpeakEnabled: try c.decodeIfPresent(Bool.self, forKey: .ttsSpeakEnabled) ?? d.ttsSpeakEnabled,
            ttsSpeakEmotion: try c.decodeIfPresent(String.self, forKey: .ttsSpeakEmotion) ?? d.ttsSpeakEmotion,
            clickCooldownSec: try c.decodeIfPresent(Double.self, forKey: .clickCooldownSec) ?? d.clickCooldownSec,
            clickPhrases: try c.decodeIfPresent([String].self, forKey: .clickPhrases),
            botClickPhrases: try c.decodeIfPresent([String: [String]].self, forKey: .botClickPhrases) ?? d.botClickPhrases,
            trackAllWorkspaces: try c.decodeIfPresent(Bool.self, forKey: .trackAllWorkspaces) ?? d.trackAllWorkspaces,
            showDiscoveredBots: try c.decodeIfPresent(Bool.self, forKey: .showDiscoveredBots) ?? d.showDiscoveredBots,
            appearanceScope: try c.decodeIfPresent(AppearanceScope.self, forKey: .appearanceScope) ?? d.appearanceScope,
            engagedWindowSec: try c.decodeIfPresent(Double.self, forKey: .engagedWindowSec) ?? d.engagedWindowSec,
            maxConcurrentPets: decodedMaxConcurrentPets,
            keepVisibleWhileWorking: decodedKeepVisible,
            lingerSeconds: decodedLingerSeconds,
            botKeepVisibleWhileWorking: decodedBotKeepVisible,
            botLingerSeconds: decodedBotLingerSeconds,
            dockEdge: try c.decodeIfPresent(DockEdge.self, forKey: .dockEdge) ?? d.dockEdge,
            bottomSafeInset: try c.decodeIfPresent(Double.self, forKey: .bottomSafeInset) ?? d.bottomSafeInset,
            roamRadiusPt: try c.decodeIfPresent(Double.self, forKey: .roamRadiusPt) ?? d.roamRadiusPt,
            hostMode: decodedHostMode,
            customHostApps: try c.decodeIfPresent([String].self, forKey: .customHostApps) ?? d.customHostApps,
            edgePeekEnabled: try c.decodeIfPresent(Bool.self, forKey: .edgePeekEnabled) ?? d.edgePeekEnabled,
            hideInFullscreen: try c.decodeIfPresent(Bool.self, forKey: .hideInFullscreen) ?? d.hideInFullscreen,
            optionPassthroughEnabled: try c.decodeIfPresent(Bool.self, forKey: .optionPassthroughEnabled) ?? d.optionPassthroughEnabled,
            askingSoundEnabled: try c.decodeIfPresent(Bool.self, forKey: .askingSoundEnabled) ?? d.askingSoundEnabled,
            doneSoundEnabled: try c.decodeIfPresent(Bool.self, forKey: .doneSoundEnabled) ?? d.doneSoundEnabled,
            interactionEffectsEnabled: try c.decodeIfPresent(Bool.self, forKey: .interactionEffectsEnabled) ?? d.interactionEffectsEnabled,
            pixelParticlesEnabled: decodedPixelParticlesEnabled,
            animationActivity: decodedAnimationActivity,
            crosspetBridgeEnabled: try c.decodeIfPresent(Bool.self, forKey: .crosspetBridgeEnabled) ?? d.crosspetBridgeEnabled,
            crosspetStateDir: try c.decodeIfPresent(String.self, forKey: .crosspetStateDir) ?? d.crosspetStateDir
        )
    }

    public func encode(to encoder: Encoder) throws {
        // Encode unknown keys first so canonical v2 fields always take precedence.
        var dynamic = encoder.container(keyedBy: DynamicCodingKey.self)
        for (key, value) in unknownFields where !Self.knownJSONKeys.contains(key) {
            if let codingKey = DynamicCodingKey(stringValue: key) {
                try dynamic.encode(value, forKey: codingKey)
            }
        }

        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(displayMode, forKey: .displayMode)
        try c.encode(paused, forKey: .paused)
        try c.encode(pauseUntil, forKey: .pauseUntil)
        try c.encode(pinnedBots, forKey: .pinnedBots)
        try c.encode(ttsCommandConfirmedHash, forKey: .ttsCommandConfirmedHash)
        try c.encode(ttsCommandPendingConfirmation, forKey: .ttsCommandPendingConfirmation)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(dutyBot, forKey: .dutyBot)
        try c.encode(spriteScale, forKey: .spriteScale)
        try c.encode(bubbleDurationSec, forKey: .bubbleDurationSec)
        try c.encode(bubbleStyle.rawValue, forKey: .bubbleStyle)
        try c.encode(languageOverride?.rawValue ?? "auto", forKey: .language)
        try c.encode(petsDirs, forKey: .petsDirs)
        try c.encode(botPets, forKey: .botPets)
        try c.encode(botColors, forKey: .botColors)
        try c.encode(statusMessages, forKey: .statusMessages)
        try c.encode(ttsStatusUrl, forKey: .ttsStatusUrl)
        try c.encode(ttsSpeakUrl, forKey: .ttsSpeakUrl)
        try c.encode(ttsSpeakCommand, forKey: .ttsSpeakCommand)
        try c.encode(allowNonLoopbackTts, forKey: .allowNonLoopbackTts)
        try c.encode(ttsSpeakEnabled, forKey: .ttsSpeakEnabled)
        try c.encode(ttsSpeakEmotion, forKey: .ttsSpeakEmotion)
        try c.encode(clickCooldownSec, forKey: .clickCooldownSec)
        if let clickPhrases {
            try c.encode(clickPhrases, forKey: .clickPhrases)
        }
        try c.encode(botClickPhrases, forKey: .botClickPhrases)
        try c.encode(trackAllWorkspaces, forKey: .trackAllWorkspaces)
        try c.encode(showDiscoveredBots, forKey: .showDiscoveredBots)
        try c.encode(appearanceScope, forKey: .appearanceScope)
        try c.encode(engagedWindowSec, forKey: .engagedWindowSec)
        try c.encode(maxConcurrentPets, forKey: .maxConcurrentPets)
        try c.encode(keepVisibleWhileWorking, forKey: .keepVisibleWhileWorking)
        try c.encode(lingerSeconds, forKey: .lingerSeconds)
        try c.encode(botKeepVisibleWhileWorking, forKey: .botKeepVisibleWhileWorking)
        try c.encode(botLingerSeconds, forKey: .botLingerSeconds)
        try c.encode(dockEdge, forKey: .dockEdge)
        try c.encode(bottomSafeInset, forKey: .bottomSafeInset)
        try c.encode(roamRadiusPt, forKey: .roamRadiusPt)
        try c.encode(hostMode, forKey: .hostMode)
        try c.encode(customHostApps, forKey: .customHostApps)
        try c.encode(edgePeekEnabled, forKey: .edgePeekEnabled)
        try c.encode(hideInFullscreen, forKey: .hideInFullscreen)
        try c.encode(optionPassthroughEnabled, forKey: .optionPassthroughEnabled)
        try c.encode(askingSoundEnabled, forKey: .askingSoundEnabled)
        try c.encode(doneSoundEnabled, forKey: .doneSoundEnabled)
        try c.encode(interactionEffectsEnabled, forKey: .interactionEffectsEnabled)
        try c.encode(pixelParticlesEnabled, forKey: .pixelParticlesEnabled)
        try c.encode(animationActivity, forKey: .animationActivity)
        try c.encode(crosspetBridgeEnabled, forKey: .crosspetBridgeEnabled)
        try c.encode(crosspetStateDir, forKey: .crosspetStateDir)
    }

    // MARK: - v2 Pause, Pin & Command-Confirmation Helpers

    public static func commandFingerprint(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return SecureConfigFileIO.sha256Hex(Data(trimmed.utf8))
    }

    public var isTTSCommandConfirmed: Bool {
        guard let cmd = ttsSpeakCommand,
              !ttsCommandPendingConfirmation,
              let confirmedHash = ttsCommandConfirmedHash else {
            return false
        }
        return AuthTokenManager.constantTimeEqual(confirmedHash.lowercased(), Self.commandFingerprint(cmd))
    }

    public func confirmingTTSCommand() -> StageConfig {
        var next = self
        if let cmd = next.ttsSpeakCommand {
            next.ttsCommandConfirmedHash = Self.commandFingerprint(cmd)
            next.ttsCommandPendingConfirmation = false
        } else {
            next.ttsCommandConfirmedHash = nil
            next.ttsCommandPendingConfirmation = false
        }
        return next
    }

    public func isPaused(at now: Double = Date().timeIntervalSince1970) -> Bool {
        if !paused && enabled {
            return false
        }
        if let until = pauseUntil, until.isFinite, now >= until {
            return false
        }
        return true
    }

    public func paused(until: Double? = nil) -> StageConfig {
        var next = self
        next.paused = true
        next.pauseUntil = (until?.isFinite == true && (until ?? 0) > 0) ? until : nil
        next.enabled = false
        return next
    }

    public func resumed() -> StageConfig {
        var next = self
        next.paused = false
        next.pauseUntil = nil
        next.enabled = true
        return next
    }

    public func resumingIfPauseExpired(at now: Double = Date().timeIntervalSince1970) -> StageConfig? {
        guard paused, let until = pauseUntil, until.isFinite, now >= until else {
            return nil
        }
        return resumed()
    }

    public func pinning(botId rawBotId: String, pinned: Bool) -> StageConfig {
        guard let botId = PersistedEntityKey.normalize(rawBotId) else { return self }
        var set = Set(pinnedBots)
        if pinned {
            set.insert(botId)
        } else {
            set.remove(botId)
        }
        var next = self
        next.pinnedBots = set.sorted()
        return next
    }

    // MARK: - Normalization & Clamping

    public static func cleanBotIdList(_ list: [String]) -> [String] {
        Set(list.compactMap { PersistedEntityKey.normalize($0) }).sorted()
    }

    public static func cleanHostAppList(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public static func cleanPhraseList(_ list: [String]?) -> [String]? {
        guard let list else { return nil }
        let cleaned = list
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func clampScale(_ value: Double) -> Double {
        min(max(value, 0.5), 2.0)
    }

    public static func clampBubbleDuration(_ value: Double) -> Double {
        min(max(value, 3.0), 15.0)
    }

    public static func clampClickCooldown(_ value: Double) -> Double {
        min(max(value, 0.5), 15.0)
    }

    public static func clampBottomSafeInset(_ value: Double) -> Double {
        min(max(value, 0.0), 320.0)
    }

    public static func clampRoamRadius(_ value: Double) -> Double {
        min(max(value, 24.0), 240.0)
    }

    public static func clampEngagedWindowSec(_ value: Double) -> Double {
        min(max(value, 30.0), 7200.0)
    }

    public static func clampMaxConcurrentPets(_ value: Int) -> Int {
        min(max(value, maxConcurrentPetsRange.lowerBound), maxConcurrentPetsRange.upperBound)
    }

    public static func clampLingerSeconds(_ value: Double) -> Double {
        guard value.isFinite else { return defaultLingerSeconds }
        let clamped = min(max(value, lingerSecondsRange.lowerBound), lingerSecondsRange.upperBound)
        return clamped == 0.0 ? 0.0 : clamped
    }

    /// Canonicalizes an entity identifier for per-bot behavior overrides.
    /// - `"orca:<slug>"` (and bare non-harness `"<slug>"`) canonicalize to `"orca:<slug>"`.
    /// - Harness IDs and legacy aliases (`"codex"`, `"claude"`, `"dsh"`, `"gemini"`, etc.) canonicalize to `harness.rawValue`, strictly isolated from `"orca:<slug>"`.
    /// - Rejects group workspaces, guide pets, path separators, control characters, and malformed colons.
    public static func canonicalBehaviorBotKey(for rawId: String?) -> String? {
        guard let rawId else { return nil }
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        if trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: trimmed),
                  BotRegistry.isPersistable(botId: slug),
                  !BotIdNormalizer.isGroupBotSlug(slug) else {
                return nil
            }
            return "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        }
        guard !trimmed.contains(":") else { return nil }
        if let harness = HarnessIdNormalizer.normalize(trimmed) {
            return harness.rawValue
        }
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: trimmed),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return nil
        }
        return "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
    }

    public static func normalizeBotKeepVisibleMap(_ raw: [String: Bool]) -> [String: Bool] {
        var result: [String: Bool] = [:]
        // Pass 1: legacy / alias keys (lower precedence).
        for (rawKey, val) in raw.sorted(by: { $0.key < $1.key }) {
            guard let canonical = canonicalBehaviorBotKey(for: rawKey) else { continue }
            if rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != canonical {
                result[canonical] = val
            }
        }
        // Pass 2: canonical keys always win deterministically.
        for (rawKey, val) in raw.sorted(by: { $0.key < $1.key }) {
            guard let canonical = canonicalBehaviorBotKey(for: rawKey) else { continue }
            if rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == canonical {
                result[canonical] = val
            }
        }
        return result
    }

    public static func normalizeBotLingerMap(_ raw: [String: Double]) -> [String: Double] {
        var result: [String: Double] = [:]
        // Pass 1: legacy / alias keys (lower precedence).
        for (rawKey, val) in raw.sorted(by: { $0.key < $1.key }) {
            guard val.isFinite, let canonical = canonicalBehaviorBotKey(for: rawKey) else { continue }
            if rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != canonical {
                result[canonical] = clampLingerSeconds(val)
            }
        }
        // Pass 2: canonical keys always win deterministically.
        for (rawKey, val) in raw.sorted(by: { $0.key < $1.key }) {
            guard val.isFinite, let canonical = canonicalBehaviorBotKey(for: rawKey) else { continue }
            if rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == canonical {
                result[canonical] = clampLingerSeconds(val)
            }
        }
        return result
    }

    private static func behaviorLookupKeys(for canonicalKey: String) -> [String] {
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: canonicalKey) {
            if !HarnessIdNormalizer.isHarnessOrAlias(slug) {
                return [canonicalKey, slug]
            }
            return [canonicalKey]
        }
        if let harness = HarnessIdNormalizer.normalize(canonicalKey) {
            return HarnessIdNormalizer.aliases(for: harness)
        }
        return [canonicalKey]
    }

    /// Reads the optional per-bot `keepVisibleWhileWorking` override (`nil` = inherit global).
    public func botKeepVisibleWhileWorkingOverride(for rawBotId: String) -> Bool? {
        guard let canonical = Self.canonicalBehaviorBotKey(for: rawBotId) else { return nil }
        for key in Self.behaviorLookupKeys(for: canonical) {
            if let value = botKeepVisibleWhileWorking[key] {
                return value
            }
        }
        return nil
    }

    /// Resolves effective `keepVisibleWhileWorking` for a bot (override if set, otherwise global default).
    public func effectiveKeepVisibleWhileWorking(for rawBotId: String) -> Bool {
        botKeepVisibleWhileWorkingOverride(for: rawBotId) ?? keepVisibleWhileWorking
    }

    /// Returns a copy with one bot's `keepVisibleWhileWorking` override updated (`nil` restores inheritance).
    /// Invalid, group, or guide IDs return `self` unchanged.
    public func settingBotKeepVisibleWhileWorking(_ value: Bool?, for rawBotId: String) -> StageConfig {
        guard let canonical = Self.canonicalBehaviorBotKey(for: rawBotId) else { return self }
        var next = self
        for key in Self.behaviorLookupKeys(for: canonical) {
            next.botKeepVisibleWhileWorking.removeValue(forKey: key)
        }
        if let value {
            next.botKeepVisibleWhileWorking[canonical] = value
        }
        return next
    }

    /// Reads the optional per-bot `lingerSeconds` override (`nil` = inherit global).
    public func botLingerSecondsOverride(for rawBotId: String) -> Double? {
        guard let canonical = Self.canonicalBehaviorBotKey(for: rawBotId) else { return nil }
        for key in Self.behaviorLookupKeys(for: canonical) {
            if let value = botLingerSeconds[key], value.isFinite {
                return Self.clampLingerSeconds(value)
            }
        }
        return nil
    }

    /// Resolves effective `lingerSeconds` for a bot (override if set, otherwise global default).
    public func effectiveLingerSeconds(for rawBotId: String) -> Double {
        botLingerSecondsOverride(for: rawBotId) ?? Self.clampLingerSeconds(lingerSeconds)
    }

    /// Returns a copy with one bot's `lingerSeconds` override updated (`nil` restores inheritance; finite values clamp to `0.0...300.0`).
    /// Invalid, group, guide IDs, or non-finite values return `self` unchanged.
    public func settingBotLingerSeconds(_ value: Double?, for rawBotId: String) -> StageConfig {
        guard let canonical = Self.canonicalBehaviorBotKey(for: rawBotId) else { return self }
        if let value, !value.isFinite {
            return self
        }
        var next = self
        for key in Self.behaviorLookupKeys(for: canonical) {
            next.botLingerSeconds.removeValue(forKey: key)
        }
        if let value {
            next.botLingerSeconds[canonical] = Self.clampLingerSeconds(value)
        }
        return next
    }

    /// Clears only the exact `botPets` entries that were resolved and confirmed against one pack.
    /// A raw key is removed only when its current value still equals the confirmed snapshot value;
    /// unrelated tools/bots and lookalike pack names are never touched.
    public func clearingPetPackBindings(
        _ bindings: [ManagedPetPackBinding]
    ) -> (config: StageConfig, clearedEntityIds: [String]) {
        guard !bindings.isEmpty else {
            return (config: self, clearedEntityIds: [])
        }
        var next = self
        var cleared: [String] = []
        var seenCleared = Set<String>()
        for binding in bindings {
            let rawKey = binding.rawKey
            let expected = binding.rawValue
            guard !rawKey.isEmpty,
                  let current = botPets[rawKey],
                  current == expected else {
                continue
            }
            next.botPets.removeValue(forKey: rawKey)
            if seenCleared.insert(binding.canonicalEntityId).inserted {
                cleared.append(binding.canonicalEntityId)
            }
        }
        cleared.sort()
        return (config: next, clearedEntityIds: cleared)
    }

    public func effectiveTTSStatusURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsStatusUrl
    }

    public func effectiveTTSSpeakURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_SPEAK_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsSpeakUrl
    }

    /// Returns the effective TTS speak command.
    /// File-configured commands are gated behind explicit SHA-256 user confirmation (`isTTSCommandConfirmed`).
    public func effectiveTTSSpeakCommand(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_SPEAK_COMMAND"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        guard isTTSCommandConfirmed else {
            return nil
        }
        return ttsSpeakCommand
    }

    public func toPersistenceJSONObject() -> [String: Any] {
        var payload: [String: Any] = [:]
        // Place preserved unknown fields first so canonical v2 keys can never be shadowed.
        for (key, value) in unknownFields where !Self.knownJSONKeys.contains(key) {
            payload[key] = value.foundationObject
        }

        payload["schemaVersion"] = Self.currentSchemaVersion
        payload["displayMode"] = displayMode.rawValue
        payload["paused"] = paused
        payload["pauseUntil"] = (paused ? pauseUntil : nil) as Any? ?? NSNull()
        payload["pinnedBots"] = pinnedBots
        payload["ttsCommandConfirmedHash"] = isTTSCommandConfirmed ? (ttsCommandConfirmedHash as Any? ?? NSNull()) : NSNull()
        payload["ttsCommandPendingConfirmation"] = (ttsSpeakCommand != nil && !isTTSCommandConfirmed)
        payload["enabled"] = enabled
        payload["dutyBot"] = dutyBot as Any? ?? NSNull()
        payload["spriteScale"] = spriteScale
        payload["bubbleDurationSec"] = bubbleDurationSec
        payload["bubbleStyle"] = bubbleStyle.rawValue
        payload["language"] = languageOverride?.rawValue ?? "auto"
        payload["petsDirs"] = petsDirs
        payload["botPets"] = botPets
        payload["botColors"] = botColors
        payload["statusMessages"] = statusMessages.jsonObject()
        payload["ttsStatusUrl"] = ttsStatusUrl as Any? ?? NSNull()
        payload["ttsSpeakUrl"] = ttsSpeakUrl as Any? ?? NSNull()
        payload["ttsSpeakCommand"] = ttsSpeakCommand as Any? ?? NSNull()
        payload["allowNonLoopbackTts"] = allowNonLoopbackTts
        payload["ttsSpeakEnabled"] = ttsSpeakEnabled
        payload["ttsSpeakEmotion"] = ttsSpeakEmotion
        payload["clickCooldownSec"] = clickCooldownSec
        payload["botClickPhrases"] = botClickPhrases
        payload["trackAllWorkspaces"] = trackAllWorkspaces
        payload["showDiscoveredBots"] = showDiscoveredBots
        payload["appearanceScope"] = appearanceScope.rawValue
        payload["engagedWindowSec"] = engagedWindowSec
        payload["maxConcurrentPets"] = maxConcurrentPets
        payload["keepVisibleWhileWorking"] = keepVisibleWhileWorking
        payload["lingerSeconds"] = lingerSeconds
        payload["botKeepVisibleWhileWorking"] = botKeepVisibleWhileWorking
        payload["botLingerSeconds"] = botLingerSeconds
        payload["dockEdge"] = dockEdge.rawValue
        payload["bottomSafeInset"] = bottomSafeInset
        payload["roamRadiusPt"] = roamRadiusPt
        payload["hostMode"] = hostMode.rawValue
        payload["customHostApps"] = customHostApps
        payload["edgePeekEnabled"] = edgePeekEnabled
        payload["hideInFullscreen"] = hideInFullscreen
        payload["optionPassthroughEnabled"] = optionPassthroughEnabled
        payload["askingSoundEnabled"] = askingSoundEnabled
        payload["doneSoundEnabled"] = doneSoundEnabled
        payload["interactionEffectsEnabled"] = interactionEffectsEnabled
        payload["pixelParticlesEnabled"] = pixelParticlesEnabled
        payload["animationActivity"] = animationActivity.rawValue
        payload["crosspetBridgeEnabled"] = crosspetBridgeEnabled
        payload["crosspetStateDir"] = crosspetStateDir
        if let phrases = clickPhrases {
            payload["clickPhrases"] = phrases
        }
        return payload
    }

    public func jsonObject(sanitized: Bool = false) -> [String: Any] {
        let outPetsDirs = sanitized ? petsDirs.map { PathRedactor.redact($0) } : petsDirs
        let outBotPets: [String: String] = sanitized
            ? botPets.mapValues { val in
                if val.hasPrefix("/") || val.hasPrefix("~") {
                    return PathRedactor.redact(val)
                }
                return val
            }
            : botPets
        let outSpeakCmd: Any = sanitized ? NSNull() : (ttsSpeakCommand as Any? ?? NSNull())
        let outStatusUrl: Any = {
            if sanitized { return ttsStatusUrl != nil ? "[configured]" : NSNull() }
            if let url = ttsStatusUrl { return url }
            return NSNull()
        }()
        let outSpeakUrl: Any = {
            if sanitized { return ttsSpeakUrl != nil ? "[configured]" : NSNull() }
            if let url = ttsSpeakUrl { return url }
            return NSNull()
        }()
        let commandConfirmed = isTTSCommandConfirmed
        let commandPending = (ttsSpeakCommand != nil && !commandConfirmed)

        return [
            "schema_version": schemaVersion,
            "schemaVersion": schemaVersion,
            "display_mode": displayMode.rawValue,
            "displayMode": displayMode.rawValue,
            "paused": paused,
            "pause_until": (paused ? pauseUntil : nil) as Any? ?? NSNull(),
            "pauseUntil": (paused ? pauseUntil : nil) as Any? ?? NSNull(),
            "pinned_bots": pinnedBots,
            "pinnedBots": pinnedBots,
            "enabled": enabled,
            "duty_bot": dutyBot as Any? ?? NSNull(),
            "dutyBot": dutyBot as Any? ?? NSNull(),
            "sprite_scale": spriteScale,
            "spriteScale": spriteScale,
            "bubble_duration_sec": bubbleDurationSec,
            "bubbleDurationSec": bubbleDurationSec,
            "bubble_style": bubbleStyle.rawValue,
            "bubbleStyle": bubbleStyle.rawValue,
            "language": language.rawValue,
            "language_override": languageOverride?.rawValue as Any? ?? NSNull(),
            "languageOverride": languageOverride?.rawValue as Any? ?? NSNull(),
            "pets_dirs": outPetsDirs,
            "petsDirs": outPetsDirs,
            "bot_pets": outBotPets,
            "botPets": outBotPets,
            "bot_colors": botColors,
            "botColors": botColors,
            "status_messages": statusMessages.jsonObject(),
            "statusMessages": statusMessages.jsonObject(),
            "tts_status_url": outStatusUrl,
            "ttsStatusUrl": outStatusUrl,
            "tts_speak_url": outSpeakUrl,
            "ttsSpeakUrl": outSpeakUrl,
            "tts_speak_command": outSpeakCmd,
            "ttsSpeakCommand": outSpeakCmd,
            "tts_speak_command_configured": ttsSpeakCommand != nil,
            "tts_command_confirmed": commandConfirmed,
            "ttsCommandConfirmed": commandConfirmed,
            "tts_command_pending_confirmation": commandPending,
            "ttsCommandPendingConfirmation": commandPending,
            "allow_non_loopback_tts": allowNonLoopbackTts,
            "allowNonLoopbackTts": allowNonLoopbackTts,
            "tts_speak_enabled": ttsSpeakEnabled,
            "ttsSpeakEnabled": ttsSpeakEnabled,
            "tts_speak_emotion": ttsSpeakEmotion,
            "ttsSpeakEmotion": ttsSpeakEmotion,
            "click_cooldown_sec": clickCooldownSec,
            "clickCooldownSec": clickCooldownSec,
            "click_phrases": clickPhrases as Any? ?? NSNull(),
            "clickPhrases": clickPhrases as Any? ?? NSNull(),
            "bot_click_phrases": botClickPhrases,
            "botClickPhrases": botClickPhrases,
            "track_all_workspaces": trackAllWorkspaces,
            "trackAllWorkspaces": trackAllWorkspaces,
            "show_discovered_bots": showDiscoveredBots,
            "showDiscoveredBots": showDiscoveredBots,
            "appearance_scope": appearanceScope.rawValue,
            "appearanceScope": appearanceScope.rawValue,
            "engaged_window_sec": engagedWindowSec,
            "engagedWindowSec": engagedWindowSec,
            "max_concurrent_pets": maxConcurrentPets,
            "maxConcurrentPets": maxConcurrentPets,
            "max_visible_pets": maxConcurrentPets,
            "maxVisiblePets": maxConcurrentPets,
            "keep_visible_while_working": keepVisibleWhileWorking,
            "keepVisibleWhileWorking": keepVisibleWhileWorking,
            "linger_seconds": lingerSeconds,
            "lingerSeconds": lingerSeconds,
            "bot_keep_visible_while_working": botKeepVisibleWhileWorking,
            "botKeepVisibleWhileWorking": botKeepVisibleWhileWorking,
            "bot_linger_seconds": botLingerSeconds,
            "botLingerSeconds": botLingerSeconds,
            "dock_edge": dockEdge.rawValue,
            "dockEdge": dockEdge.rawValue,
            "bottom_safe_inset": bottomSafeInset,
            "bottomSafeInset": bottomSafeInset,
            "roam_radius_pt": roamRadiusPt,
            "roamRadiusPt": roamRadiusPt,
            "host_mode": hostMode.rawValue,
            "hostMode": hostMode.rawValue,
            "custom_host_apps": sanitized ? customHostApps.map { ($0.hasPrefix("/") || $0.hasPrefix("~")) ? PathRedactor.redact($0) : $0 } : customHostApps,
            "customHostApps": sanitized ? customHostApps.map { ($0.hasPrefix("/") || $0.hasPrefix("~")) ? PathRedactor.redact($0) : $0 } : customHostApps,
            "edge_peek_enabled": edgePeekEnabled,
            "edgePeekEnabled": edgePeekEnabled,
            "hide_in_fullscreen": hideInFullscreen,
            "hideInFullscreen": hideInFullscreen,
            "option_passthrough_enabled": optionPassthroughEnabled,
            "optionPassthroughEnabled": optionPassthroughEnabled,
            "asking_sound_enabled": askingSoundEnabled,
            "askingSoundEnabled": askingSoundEnabled,
            "done_sound_enabled": doneSoundEnabled,
            "doneSoundEnabled": doneSoundEnabled,
            "interaction_effects_enabled": interactionEffectsEnabled,
            "interactionEffectsEnabled": interactionEffectsEnabled,
            "pixel_particles_enabled": pixelParticlesEnabled,
            "pixelParticlesEnabled": pixelParticlesEnabled,
            "animation_activity": animationActivity.rawValue,
            "animationActivity": animationActivity.rawValue,
            "crosspet_bridge_enabled": crosspetBridgeEnabled,
            "crosspetBridgeEnabled": crosspetBridgeEnabled,
            "crosspet_state_dir": sanitized ? PathRedactor.redact(crosspetStateDir) : crosspetStateDir,
            "crosspetStateDir": sanitized ? PathRedactor.redact(crosspetStateDir) : crosspetStateDir
        ]
    }
}

// MARK: - StageConfigPatch (Strict HTTP Guard + v2 Patching)

public enum OptionalPatch<T: Sendable>: Sendable {
    case unchanged
    case set(T?)
}

public struct StageConfigPatch: Sendable {
    public var displayMode: DisplayMode?
    public var paused: Bool?
    public var pauseUntil: OptionalPatch<Double>
    public var pinnedBots: [String]?
    public var ttsCommandConfirmedHash: OptionalPatch<String>
    public var ttsCommandPendingConfirmation: Bool?
    public var unknownFieldsUpdates: [String: JSONValue]?

    public var enabled: Bool?
    public var dutyBot: OptionalPatch<String>
    public var spriteScale: Double?
    public var bubbleDurationSec: Double?
    public var bubbleStyle: BubbleStyle?
    public var languageOverride: OptionalPatch<StageLanguage>
    public var petsDirs: [String]?
    public var botPetsUpdates: [String: String?]?
    public var botColorsUpdates: [String: String?]?
    public var statusMessages: StatusMessageBank?
    public var ttsStatusUrl: OptionalPatch<String>
    public var ttsSpeakUrl: OptionalPatch<String>
    public var ttsSpeakCommand: OptionalPatch<String>
    public var allowNonLoopbackTts: Bool?
    public var ttsSpeakEnabled: Bool?
    public var ttsSpeakEmotion: String?
    public var clickCooldownSec: Double?
    public var clickPhrases: OptionalPatch<[String]>
    public var botClickPhrasesUpdates: [String: [String]?]?
    public var trackAllWorkspaces: Bool?
    public var showDiscoveredBots: Bool?
    public var appearanceScope: AppearanceScope?
    public var engagedWindowSec: Double?
    public var maxConcurrentPets: Int?
    public var keepVisibleWhileWorking: Bool?
    public var lingerSeconds: Double?
    public var botKeepVisibleWhileWorkingUpdates: [String: Bool?]?
    public var botLingerSecondsUpdates: [String: Double?]?
    public var dockEdge: DockEdge?
    public var bottomSafeInset: Double?
    public var roamRadiusPt: Double?
    public var hostMode: HostMode?
    public var customHostApps: [String]?
    public var edgePeekEnabled: Bool?
    public var hideInFullscreen: Bool?
    public var optionPassthroughEnabled: Bool?
    public var askingSoundEnabled: Bool?
    public var doneSoundEnabled: Bool?
    public var interactionEffectsEnabled: Bool?
    public var pixelParticlesEnabled: Bool?
    public var animationActivity: AnimationActivityLevel?
    public var crosspetBridgeEnabled: Bool?
    public var crosspetStateDir: String?

    public init(
        displayMode: DisplayMode? = nil,
        paused: Bool? = nil,
        pauseUntil: OptionalPatch<Double> = .unchanged,
        pinnedBots: [String]? = nil,
        ttsCommandConfirmedHash: OptionalPatch<String> = .unchanged,
        ttsCommandPendingConfirmation: Bool? = nil,
        unknownFieldsUpdates: [String: JSONValue]? = nil,
        enabled: Bool? = nil,
        dutyBot: OptionalPatch<String> = .unchanged,
        spriteScale: Double? = nil,
        bubbleDurationSec: Double? = nil,
        bubbleStyle: BubbleStyle? = nil,
        languageOverride: OptionalPatch<StageLanguage> = .unchanged,
        petsDirs: [String]? = nil,
        botPetsUpdates: [String: String?]? = nil,
        botColorsUpdates: [String: String?]? = nil,
        statusMessages: StatusMessageBank? = nil,
        ttsStatusUrl: OptionalPatch<String> = .unchanged,
        ttsSpeakUrl: OptionalPatch<String> = .unchanged,
        ttsSpeakCommand: OptionalPatch<String> = .unchanged,
        allowNonLoopbackTts: Bool? = nil,
        ttsSpeakEnabled: Bool? = nil,
        ttsSpeakEmotion: String? = nil,
        clickCooldownSec: Double? = nil,
        clickPhrases: OptionalPatch<[String]> = .unchanged,
        botClickPhrasesUpdates: [String: [String]?]? = nil,
        trackAllWorkspaces: Bool? = nil,
        showDiscoveredBots: Bool? = nil,
        appearanceScope: AppearanceScope? = nil,
        engagedWindowSec: Double? = nil,
        maxConcurrentPets: Int? = nil,
        keepVisibleWhileWorking: Bool? = nil,
        lingerSeconds: Double? = nil,
        botKeepVisibleWhileWorkingUpdates: [String: Bool?]? = nil,
        botLingerSecondsUpdates: [String: Double?]? = nil,
        dockEdge: DockEdge? = nil,
        bottomSafeInset: Double? = nil,
        roamRadiusPt: Double? = nil,
        hostMode: HostMode? = nil,
        customHostApps: [String]? = nil,
        edgePeekEnabled: Bool? = nil,
        hideInFullscreen: Bool? = nil,
        optionPassthroughEnabled: Bool? = nil,
        askingSoundEnabled: Bool? = nil,
        doneSoundEnabled: Bool? = nil,
        interactionEffectsEnabled: Bool? = nil,
        pixelParticlesEnabled: Bool? = nil,
        animationActivity: AnimationActivityLevel? = nil,
        crosspetBridgeEnabled: Bool? = nil,
        crosspetStateDir: String? = nil
    ) {
        self.displayMode = displayMode
        self.paused = paused
        self.pauseUntil = pauseUntil
        self.pinnedBots = pinnedBots
        self.ttsCommandConfirmedHash = ttsCommandConfirmedHash
        self.ttsCommandPendingConfirmation = ttsCommandPendingConfirmation
        self.unknownFieldsUpdates = unknownFieldsUpdates
        self.enabled = enabled
        self.dutyBot = dutyBot
        self.spriteScale = spriteScale
        self.bubbleDurationSec = bubbleDurationSec
        self.bubbleStyle = bubbleStyle
        self.languageOverride = languageOverride
        self.petsDirs = petsDirs
        self.botPetsUpdates = botPetsUpdates
        self.botColorsUpdates = botColorsUpdates
        self.statusMessages = statusMessages
        self.ttsStatusUrl = ttsStatusUrl
        self.ttsSpeakUrl = ttsSpeakUrl
        self.ttsSpeakCommand = ttsSpeakCommand
        self.allowNonLoopbackTts = allowNonLoopbackTts
        self.ttsSpeakEnabled = ttsSpeakEnabled
        self.ttsSpeakEmotion = ttsSpeakEmotion
        self.clickCooldownSec = clickCooldownSec
        self.clickPhrases = clickPhrases
        self.botClickPhrasesUpdates = botClickPhrasesUpdates
        self.trackAllWorkspaces = trackAllWorkspaces
        self.showDiscoveredBots = showDiscoveredBots
        self.appearanceScope = appearanceScope
        self.engagedWindowSec = engagedWindowSec
        self.maxConcurrentPets = maxConcurrentPets
        self.keepVisibleWhileWorking = keepVisibleWhileWorking
        self.lingerSeconds = lingerSeconds
        self.botKeepVisibleWhileWorkingUpdates = botKeepVisibleWhileWorkingUpdates
        self.botLingerSecondsUpdates = botLingerSecondsUpdates
        self.dockEdge = dockEdge
        self.bottomSafeInset = bottomSafeInset
        self.roamRadiusPt = roamRadiusPt
        self.hostMode = hostMode
        self.customHostApps = customHostApps
        self.edgePeekEnabled = edgePeekEnabled
        self.hideInFullscreen = hideInFullscreen
        self.optionPassthroughEnabled = optionPassthroughEnabled
        self.askingSoundEnabled = askingSoundEnabled
        self.doneSoundEnabled = doneSoundEnabled
        self.interactionEffectsEnabled = interactionEffectsEnabled
        self.pixelParticlesEnabled = pixelParticlesEnabled
        self.animationActivity = animationActivity
        self.crosspetBridgeEnabled = crosspetBridgeEnabled
        self.crosspetStateDir = crosspetStateDir
    }

    public static let privilegedHTTPKeys: Set<String> = [
        "schema_version", "schemaVersion",
        "tts_status_url", "ttsStatusUrl",
        "tts_speak_url", "ttsSpeakUrl",
        "tts_speak_command", "ttsSpeakCommand",
        "tts_command_confirmed_hash", "ttsCommandConfirmedHash",
        "tts_command_pending_confirmation", "ttsCommandPendingConfirmation",
        "pets_dirs", "petsDirs",
        "allow_non_loopback_tts", "allowNonLoopbackTts",
        "custom_host_apps", "customHostApps",
        "crosspet_bridge_enabled", "crosspetBridgeEnabled",
        "crosspet_state_dir", "crosspetStateDir"
    ]

    /// Strict parser for HTTP `POST /config`: rejects privileged local-only fields and arbitrary filesystem paths in `botPets`.
    /// Never grants HTTP callers access to `schemaVersion`, command confirmation hashes, or privileged local settings.
    public static func fromHTTPJSONObject(
        _ obj: [String: Any],
        allowedPackIds: Set<String>
    ) -> HTTPConfigPatchResult {
        var rejected: [String] = []
        for key in privilegedHTTPKeys where obj.keys.contains(key) {
            rejected.append(key)
        }

        // Validate botPets values when coming over HTTP: only discovered pack IDs, "__procedural__", or auto/null
        var sanitizedObj = obj
        if let rawBotPets = (obj["bot_pets"] ?? obj["botPets"]) as? [String: Any] {
            var allowedUpdates: [String: Any] = [:]
            for (rawBot, rawVal) in rawBotPets {
                guard let key = PersistedEntityKey.normalize(rawBot) else {
                    rejected.append("botPets.\(rawBot)")
                    continue
                }
                if rawVal is NSNull {
                    allowedUpdates[key] = rawVal
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = trimmed.lowercased()
                    if trimmed.isEmpty || lower == "__auto__" || lower == "auto" || lower == PetResolver.proceduralPackToken {
                        allowedUpdates[key] = trimmed
                    } else if !trimmed.contains("/") && !trimmed.contains("\\") && !trimmed.hasPrefix("~") && allowedPackIds.contains(lower) {
                        allowedUpdates[key] = trimmed
                    } else {
                        rejected.append("botPets.\(rawBot)")
                    }
                }
            }
            sanitizedObj.removeValue(forKey: "bot_pets")
            sanitizedObj["botPets"] = allowedUpdates
        }

        if obj.keys.contains("bot_keep_visible_while_working") || obj.keys.contains("botKeepVisibleWhileWorking") {
            let rawAny = obj["bot_keep_visible_while_working"] ?? obj["botKeepVisibleWhileWorking"]
            if let rawBotKeep = rawAny as? [String: Any] {
                var allowedKeep: [String: Any] = [:]
                let sortedEntries = rawBotKeep.sorted(by: { $0.key < $1.key })
                for (rawBot, rawVal) in sortedEntries {
                    guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot) else {
                        rejected.append("botKeepVisibleWhileWorking.\(rawBot)")
                        continue
                    }
                    guard rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key else { continue }
                    if rawVal is NSNull {
                        allowedKeep[key] = rawVal
                    } else if let boolVal = JSONTypeHelper.bool(rawVal) {
                        allowedKeep[key] = boolVal
                    } else {
                        rejected.append("botKeepVisibleWhileWorking.\(rawBot)")
                    }
                }
                for (rawBot, rawVal) in sortedEntries {
                    guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                          rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key else { continue }
                    if rawVal is NSNull {
                        allowedKeep[key] = rawVal
                    } else if let boolVal = JSONTypeHelper.bool(rawVal) {
                        allowedKeep[key] = boolVal
                    } else {
                        rejected.append("botKeepVisibleWhileWorking.\(rawBot)")
                    }
                }
                sanitizedObj.removeValue(forKey: "bot_keep_visible_while_working")
                sanitizedObj["botKeepVisibleWhileWorking"] = allowedKeep
            } else {
                rejected.append("botKeepVisibleWhileWorking")
                sanitizedObj.removeValue(forKey: "bot_keep_visible_while_working")
                sanitizedObj.removeValue(forKey: "botKeepVisibleWhileWorking")
            }
        }

        if obj.keys.contains("bot_linger_seconds") || obj.keys.contains("botLingerSeconds") {
            let rawAny = obj["bot_linger_seconds"] ?? obj["botLingerSeconds"]
            if let rawBotLinger = rawAny as? [String: Any] {
                var allowedLinger: [String: Any] = [:]
                let sortedEntries = rawBotLinger.sorted(by: { $0.key < $1.key })
                for (rawBot, rawVal) in sortedEntries {
                    guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot) else {
                        rejected.append("botLingerSeconds.\(rawBot)")
                        continue
                    }
                    guard rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key else { continue }
                    if rawVal is NSNull {
                        allowedLinger[key] = rawVal
                    } else if let dblVal = JSONTypeHelper.double(rawVal) {
                        allowedLinger[key] = StageConfig.clampLingerSeconds(dblVal)
                    } else {
                        rejected.append("botLingerSeconds.\(rawBot)")
                    }
                }
                for (rawBot, rawVal) in sortedEntries {
                    guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                          rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key else { continue }
                    if rawVal is NSNull {
                        allowedLinger[key] = rawVal
                    } else if let dblVal = JSONTypeHelper.double(rawVal) {
                        allowedLinger[key] = StageConfig.clampLingerSeconds(dblVal)
                    } else {
                        rejected.append("botLingerSeconds.\(rawBot)")
                    }
                }
                sanitizedObj.removeValue(forKey: "bot_linger_seconds")
                sanitizedObj["botLingerSeconds"] = allowedLinger
            } else {
                rejected.append("botLingerSeconds")
                sanitizedObj.removeValue(forKey: "bot_linger_seconds")
                sanitizedObj.removeValue(forKey: "botLingerSeconds")
            }
        }

        for key in privilegedHTTPKeys {
            sanitizedObj.removeValue(forKey: key)
        }

        // Do not let HTTP requests inject arbitrary unknown top-level keys into config.json.
        for key in Array(sanitizedObj.keys) where !StageConfig.knownJSONKeys.contains(key) {
            sanitizedObj.removeValue(forKey: key)
        }

        let patch = fromJSONObject(sanitizedObj)
        return HTTPConfigPatchResult(patch: patch, rejectedFields: rejected.sorted())
    }

    public static func fromJSONObject(_ obj: [String: Any]) -> StageConfigPatch {
        var patch = StageConfigPatch()
        if let rawDisplay = (obj["display_mode"] ?? obj["displayMode"]) as? String,
           let parsedDisplay = DisplayMode(fuzzy: rawDisplay) {
            patch.displayMode = parsedDisplay
        }
        if let paused = JSONTypeHelper.bool(obj["paused"]) {
            patch.paused = paused
        }
        if obj.keys.contains("pause_until") || obj.keys.contains("pauseUntil") {
            let raw = obj["pause_until"] ?? obj["pauseUntil"]
            if raw == nil || raw is NSNull {
                patch.pauseUntil = .set(nil)
            } else if let ts = JSONTypeHelper.double(raw), ts > 0 {
                patch.pauseUntil = .set(ts)
            }
        }
        if let rawPinned = (obj["pinned_bots"] ?? obj["pinnedBots"]) as? [String] {
            patch.pinnedBots = StageConfig.cleanBotIdList(rawPinned)
        }
        if obj.keys.contains("tts_command_confirmed_hash") || obj.keys.contains("ttsCommandConfirmedHash") {
            let raw = obj["tts_command_confirmed_hash"] ?? obj["ttsCommandConfirmedHash"]
            if raw == nil || raw is NSNull {
                patch.ttsCommandConfirmedHash = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                patch.ttsCommandConfirmedHash = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if let pending = JSONTypeHelper.bool(obj["tts_command_pending_confirmation"] ?? obj["ttsCommandPendingConfirmation"]) {
            patch.ttsCommandPendingConfirmation = pending
        }

        if let enabled = JSONTypeHelper.bool(obj["enabled"]) {
            patch.enabled = enabled
        }
        if obj.keys.contains("duty_bot") || obj.keys.contains("dutyBot") {
            let raw = obj["duty_bot"] ?? obj["dutyBot"]
            if raw == nil || raw is NSNull {
                patch.dutyBot = .set(nil)
            } else if let str = raw as? String {
                patch.dutyBot = .set(PersistedEntityKey.normalize(str))
            }
        }
        if let scale = JSONTypeHelper.double(obj["sprite_scale"] ?? obj["spriteScale"]) {
            patch.spriteScale = scale
        }
        if let dur = JSONTypeHelper.double(obj["bubble_duration_sec"] ?? obj["bubbleDurationSec"]) {
            patch.bubbleDurationSec = dur
        }
        if obj.keys.contains("bubble_style") || obj.keys.contains("bubbleStyle") {
            patch.bubbleStyle = .orange
        }

        // Prefer explicit `language_override` / `languageOverride` over `language` to prevent round-trip lock-in
        if obj.keys.contains("language_override") || obj.keys.contains("languageOverride") {
            let raw = obj["language_override"] ?? obj["languageOverride"]
            if raw == nil || raw is NSNull {
                patch.languageOverride = .set(nil)
            } else if let lang = raw as? String {
                let lower = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.isEmpty || lower == "auto" || lower == "system" {
                    patch.languageOverride = .set(nil)
                } else {
                    patch.languageOverride = .set(StageLanguage(fuzzy: lower))
                }
            }
        } else if obj.keys.contains("language") {
            let raw = obj["language"]
            if raw == nil || raw is NSNull {
                patch.languageOverride = .set(nil)
            } else if let lang = raw as? String {
                let lower = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.isEmpty || lower == "auto" || lower == "system" {
                    patch.languageOverride = .set(nil)
                } else {
                    patch.languageOverride = .set(StageLanguage(fuzzy: lower))
                }
            }
        }

        if let dirs = (obj["pets_dirs"] ?? obj["petsDirs"]) as? [String] {
            patch.petsDirs = dirs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let rawBotPets = (obj["bot_pets"] ?? obj["botPets"]) as? [String: Any] {
            var updates: [String: String?] = [:]
            for (rawBot, rawVal) in rawBotPets {
                guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed == "__auto__" || trimmed.lowercased() == "auto" {
                        updates.updateValue(nil, forKey: botId)
                    } else {
                        updates.updateValue(trimmed, forKey: botId)
                    }
                }
            }
            patch.botPetsUpdates = updates
        }
        if let rawBotColors = (obj["bot_colors"] ?? obj["botColors"]) as? [String: Any] {
            var updates: [String: String?] = [:]
            for (rawBot, rawVal) in rawBotColors {
                guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        updates.updateValue(nil, forKey: botId)
                    } else if let rgb = BotRGB(hexString: trimmed) {
                        updates.updateValue(rgb.hexString, forKey: botId)
                    }
                }
            }
            patch.botColorsUpdates = updates
        }
        if let rawMessages = (obj["status_messages"] ?? obj["statusMessages"]) as? [String: Any] {
            patch.statusMessages = StatusMessageBank.fromJSONObject(rawMessages)
        }
        if obj.keys.contains("tts_status_url") || obj.keys.contains("ttsStatusUrl") {
            let raw = obj["tts_status_url"] ?? obj["ttsStatusUrl"]
            if raw == nil || raw is NSNull {
                patch.ttsStatusUrl = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsStatusUrl = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if obj.keys.contains("tts_speak_url") || obj.keys.contains("ttsSpeakUrl") {
            let raw = obj["tts_speak_url"] ?? obj["ttsSpeakUrl"]
            if raw == nil || raw is NSNull {
                patch.ttsSpeakUrl = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsSpeakUrl = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if obj.keys.contains("tts_speak_command") || obj.keys.contains("ttsSpeakCommand") {
            let raw = obj["tts_speak_command"] ?? obj["ttsSpeakCommand"]
            if raw == nil || raw is NSNull {
                patch.ttsSpeakCommand = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsSpeakCommand = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if let allowNonLoopback = JSONTypeHelper.bool(obj["allow_non_loopback_tts"] ?? obj["allowNonLoopbackTts"]) {
            patch.allowNonLoopbackTts = allowNonLoopback
        }
        if let speakEnabled = JSONTypeHelper.bool(obj["tts_speak_enabled"] ?? obj["ttsSpeakEnabled"]) {
            patch.ttsSpeakEnabled = speakEnabled
        }
        if let emotion = (obj["tts_speak_emotion"] ?? obj["ttsSpeakEmotion"]) as? String {
            let trimmed = emotion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                patch.ttsSpeakEmotion = trimmed
            }
        }
        if let cd = JSONTypeHelper.double(obj["click_cooldown_sec"] ?? obj["clickCooldownSec"]) {
            patch.clickCooldownSec = cd
        }
        if obj.keys.contains("click_phrases") || obj.keys.contains("clickPhrases") {
            let raw = obj["click_phrases"] ?? obj["clickPhrases"]
            if raw == nil || raw is NSNull {
                patch.clickPhrases = .set(nil)
            } else if let arr = raw as? [String] {
                patch.clickPhrases = .set(StageConfig.cleanPhraseList(arr))
            }
        }
        if let rawBotPhrases = (obj["bot_click_phrases"] ?? obj["botClickPhrases"]) as? [String: Any] {
            var updates: [String: [String]?] = [:]
            for (rawBot, rawVal) in rawBotPhrases {
                guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let arr = rawVal as? [String] {
                    updates.updateValue(StageConfig.cleanPhraseList(arr), forKey: botId)
                }
            }
            patch.botClickPhrasesUpdates = updates
        }
        if let trackAll = JSONTypeHelper.bool(obj["track_all_workspaces"] ?? obj["trackAllWorkspaces"]) {
            patch.trackAllWorkspaces = trackAll
        }
        if let showDiscovered = JSONTypeHelper.bool(obj["show_discovered_bots"] ?? obj["showDiscoveredBots"]) {
            patch.showDiscoveredBots = showDiscovered
        }
        if let rawScope = (obj["appearance_scope"] ?? obj["appearanceScope"]) as? String,
           let parsedScope = AppearanceScope(fuzzy: rawScope) {
            patch.appearanceScope = parsedScope
        }
        if let engagedWin = JSONTypeHelper.double(obj["engaged_window_sec"] ?? obj["engagedWindowSec"]) {
            patch.engagedWindowSec = engagedWin
        }
        if let maxPets = JSONTypeHelper.int(
            obj["maxConcurrentPets"]
                ?? obj["max_concurrent_pets"]
                ?? obj["maxVisiblePets"]
                ?? obj["max_visible_pets"]
        ) {
            patch.maxConcurrentPets = maxPets
        }
        if let keepWorking = JSONTypeHelper.bool(obj["keep_visible_while_working"] ?? obj["keepVisibleWhileWorking"]) {
            patch.keepVisibleWhileWorking = keepWorking
        }
        if let linger = JSONTypeHelper.double(obj["linger_seconds"] ?? obj["lingerSeconds"]) {
            patch.lingerSeconds = linger
        }
        if let rawBotKeep = (obj["bot_keep_visible_while_working"] ?? obj["botKeepVisibleWhileWorking"]) as? [String: Any] {
            var updates: [String: Bool?] = [:]
            let sortedEntries = rawBotKeep.sorted(by: { $0.key < $1.key })
            for (rawBot, rawVal) in sortedEntries {
                guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                      rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: key)
                } else if let b = JSONTypeHelper.bool(rawVal) {
                    updates.updateValue(b, forKey: key)
                }
            }
            for (rawBot, rawVal) in sortedEntries {
                guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                      rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: key)
                } else if let b = JSONTypeHelper.bool(rawVal) {
                    updates.updateValue(b, forKey: key)
                }
            }
            patch.botKeepVisibleWhileWorkingUpdates = updates
        }
        if let rawBotLinger = (obj["bot_linger_seconds"] ?? obj["botLingerSeconds"]) as? [String: Any] {
            var updates: [String: Double?] = [:]
            let sortedEntries = rawBotLinger.sorted(by: { $0.key < $1.key })
            for (rawBot, rawVal) in sortedEntries {
                guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                      rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != key else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: key)
                } else if let d = JSONTypeHelper.double(rawVal) {
                    updates.updateValue(StageConfig.clampLingerSeconds(d), forKey: key)
                }
            }
            for (rawBot, rawVal) in sortedEntries {
                guard let key = StageConfig.canonicalBehaviorBotKey(for: rawBot),
                      rawBot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: key)
                } else if let d = JSONTypeHelper.double(rawVal) {
                    updates.updateValue(StageConfig.clampLingerSeconds(d), forKey: key)
                }
            }
            patch.botLingerSecondsUpdates = updates
        }
        if let rawDock = (obj["dock_edge"] ?? obj["dockEdge"]) as? String,
           let parsedDock = DockEdge(fuzzy: rawDock) {
            patch.dockEdge = parsedDock
        }
        if let inset = JSONTypeHelper.double(obj["bottom_safe_inset"] ?? obj["bottomSafeInset"]) {
            patch.bottomSafeInset = inset
        }
        if let radius = JSONTypeHelper.double(obj["roam_radius_pt"] ?? obj["roamRadiusPt"]) {
            patch.roamRadiusPt = radius
        }
        if let rawHostMode = (obj["host_mode"] ?? obj["hostMode"]) as? String,
           let parsedHostMode = HostMode(fuzzy: rawHostMode) {
            patch.hostMode = parsedHostMode
        }
        if let apps = (obj["custom_host_apps"] ?? obj["customHostApps"]) as? [String] {
            patch.customHostApps = StageConfig.cleanHostAppList(apps)
        }
        if let val = JSONTypeHelper.bool(obj["edge_peek_enabled"] ?? obj["edgePeekEnabled"]) {
            patch.edgePeekEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["hide_in_fullscreen"] ?? obj["hideInFullscreen"]) {
            patch.hideInFullscreen = val
        }
        if let val = JSONTypeHelper.bool(obj["option_passthrough_enabled"] ?? obj["optionPassthroughEnabled"]) {
            patch.optionPassthroughEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["asking_sound_enabled"] ?? obj["askingSoundEnabled"]) {
            patch.askingSoundEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["done_sound_enabled"] ?? obj["doneSoundEnabled"]) {
            patch.doneSoundEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["interaction_effects_enabled"] ?? obj["interactionEffectsEnabled"]) {
            patch.interactionEffectsEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["pixel_particles_enabled"] ?? obj["pixelParticlesEnabled"]) {
            patch.pixelParticlesEnabled = val
        }
        if let rawActivity = (obj["animation_activity"] ?? obj["animationActivity"]) as? String,
           let parsed = AnimationActivityLevel(fuzzy: rawActivity) {
            patch.animationActivity = parsed
        }
        if let val = JSONTypeHelper.bool(obj["crosspet_bridge_enabled"] ?? obj["crosspetBridgeEnabled"]) {
            patch.crosspetBridgeEnabled = val
        }
        if let rawDir = (obj["crosspet_state_dir"] ?? obj["crosspetStateDir"]) as? String {
            let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                patch.crosspetStateDir = trimmed
            }
        }

        // Preserve any unknown top-level keys from local JSON objects.
        var extras: [String: JSONValue] = [:]
        for (key, value) in obj where !StageConfig.knownJSONKeys.contains(key) {
            if let converted = JSONValue(any: value) {
                extras[key] = converted
            }
        }
        if !extras.isEmpty {
            patch.unknownFieldsUpdates = extras
        }

        return patch
    }

    public func apply(to config: StageConfig) -> StageConfig {
        var next = config
        next.schemaVersion = StageConfig.currentSchemaVersion

        // Reconcile displayMode & legacy hostMode while keeping existing HTTP hostMode=orca behavior intact.
        if let hostMode {
            next.hostMode = hostMode
            if displayMode == nil {
                next.displayMode = hostMode.displayMode
            }
        }
        if let displayMode {
            next.displayMode = displayMode
            if hostMode == nil {
                next.hostMode = displayMode.defaultHostMode
            }
        }

        // Reconcile recoverable pause & legacy enabled without ever producing a dead-end state.
        if let paused {
            next.paused = paused
            next.enabled = !paused
            if !paused {
                next.pauseUntil = nil
            }
        } else if let enabled {
            next.enabled = enabled
            next.paused = !enabled
            if enabled {
                next.pauseUntil = nil
            }
        }
        switch pauseUntil {
        case .unchanged:
            break
        case .set(let until):
            if next.paused, let until, until.isFinite, until > 0 {
                next.pauseUntil = until
            } else {
                next.pauseUntil = nil
            }
        }

        if let pinnedBots {
            next.pinnedBots = StageConfig.cleanBotIdList(pinnedBots)
        }

        switch dutyBot {
        case .unchanged: break
        case .set(let botId): next.dutyBot = PersistedEntityKey.normalize(botId)
        }
        if let spriteScale { next.spriteScale = StageConfig.clampScale(spriteScale) }
        if let bubbleDurationSec { next.bubbleDurationSec = StageConfig.clampBubbleDuration(bubbleDurationSec) }
        if let bubbleStyle { next.bubbleStyle = bubbleStyle }
        switch languageOverride {
        case .unchanged: break
        case .set(let lang): next.languageOverride = lang
        }
        if let petsDirs { next.petsDirs = petsDirs }
        if let botPetsUpdates {
            for (botId, petOpt) in botPetsUpdates {
                guard let key = PersistedEntityKey.normalize(botId) else { continue }
                if let pet = petOpt, !pet.isEmpty {
                    next.botPets[key] = pet
                } else {
                    next.botPets.removeValue(forKey: key)
                }
            }
        }
        if let botColorsUpdates {
            for (botId, colorOpt) in botColorsUpdates {
                guard let key = PersistedEntityKey.normalize(botId) else { continue }
                if let hex = colorOpt, let rgb = BotRGB(hexString: hex) {
                    next.botColors[key] = rgb.hexString
                } else {
                    next.botColors.removeValue(forKey: key)
                }
            }
        }
        if let statusMessages { next.statusMessages = statusMessages }
        switch ttsStatusUrl {
        case .unchanged: break
        case .set(let url): next.ttsStatusUrl = url
        }
        switch ttsSpeakUrl {
        case .unchanged: break
        case .set(let url): next.ttsSpeakUrl = url
        }

        let oldCmd = next.ttsSpeakCommand
        switch ttsSpeakCommand {
        case .unchanged:
            break
        case .set(let cmd):
            let trimmed = cmd?.trimmingCharacters(in: .whitespacesAndNewlines)
            next.ttsSpeakCommand = (trimmed?.isEmpty == false) ? trimmed : nil
        }

        let cmdChanged = (oldCmd != next.ttsSpeakCommand)
        if let newCmd = next.ttsSpeakCommand {
            let expectedHash = StageConfig.commandFingerprint(newCmd)
            var candidateHash: String? = next.ttsCommandConfirmedHash
            switch ttsCommandConfirmedHash {
            case .unchanged:
                if cmdChanged {
                    candidateHash = nil
                }
            case .set(let provided):
                candidateHash = provided?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }

            let pendingFlag: Bool
            if let explicitPending = ttsCommandPendingConfirmation {
                pendingFlag = explicitPending
            } else if cmdChanged {
                pendingFlag = true
            } else {
                pendingFlag = next.ttsCommandPendingConfirmation
            }

            if !pendingFlag,
               let hash = candidateHash,
               AuthTokenManager.constantTimeEqual(hash, expectedHash) {
                next.ttsCommandConfirmedHash = hash
                next.ttsCommandPendingConfirmation = false
            } else {
                next.ttsCommandConfirmedHash = nil
                next.ttsCommandPendingConfirmation = true
            }
        } else {
            next.ttsCommandConfirmedHash = nil
            next.ttsCommandPendingConfirmation = false
        }

        if let allowNonLoopbackTts { next.allowNonLoopbackTts = allowNonLoopbackTts }
        if let ttsSpeakEnabled { next.ttsSpeakEnabled = ttsSpeakEnabled }
        if let ttsSpeakEmotion { next.ttsSpeakEmotion = ttsSpeakEmotion }
        if let clickCooldownSec { next.clickCooldownSec = StageConfig.clampClickCooldown(clickCooldownSec) }
        switch clickPhrases {
        case .unchanged: break
        case .set(let list): next.clickPhrases = StageConfig.cleanPhraseList(list)
        }
        if let botClickPhrasesUpdates {
            for (botId, phrasesOpt) in botClickPhrasesUpdates {
                guard let key = PersistedEntityKey.normalize(botId) else { continue }
                if let cleaned = StageConfig.cleanPhraseList(phrasesOpt) {
                    next.botClickPhrases[key] = cleaned
                } else {
                    next.botClickPhrases.removeValue(forKey: key)
                }
            }
        }
        if let trackAllWorkspaces { next.trackAllWorkspaces = trackAllWorkspaces }
        if let showDiscoveredBots { next.showDiscoveredBots = showDiscoveredBots }
        if let appearanceScope { next.appearanceScope = appearanceScope }
        if let engagedWindowSec { next.engagedWindowSec = StageConfig.clampEngagedWindowSec(engagedWindowSec) }
        if let maxConcurrentPets { next.maxConcurrentPets = StageConfig.clampMaxConcurrentPets(maxConcurrentPets) }
        if let keepVisibleWhileWorking { next.keepVisibleWhileWorking = keepVisibleWhileWorking }
        if let lingerSeconds { next.lingerSeconds = StageConfig.clampLingerSeconds(lingerSeconds) }
        if let botKeepVisibleWhileWorkingUpdates {
            for (botId, valOpt) in botKeepVisibleWhileWorkingUpdates.sorted(by: { $0.key < $1.key }) {
                next = next.settingBotKeepVisibleWhileWorking(valOpt, for: botId)
            }
        }
        if let botLingerSecondsUpdates {
            for (botId, valOpt) in botLingerSecondsUpdates.sorted(by: { $0.key < $1.key }) {
                next = next.settingBotLingerSeconds(valOpt, for: botId)
            }
        }
        if let dockEdge { next.dockEdge = dockEdge }
        if let bottomSafeInset { next.bottomSafeInset = StageConfig.clampBottomSafeInset(bottomSafeInset) }
        if let roamRadiusPt { next.roamRadiusPt = StageConfig.clampRoamRadius(roamRadiusPt) }
        if let customHostApps { next.customHostApps = StageConfig.cleanHostAppList(customHostApps) }
        if let edgePeekEnabled { next.edgePeekEnabled = edgePeekEnabled }
        if let hideInFullscreen { next.hideInFullscreen = hideInFullscreen }
        if let optionPassthroughEnabled { next.optionPassthroughEnabled = optionPassthroughEnabled }
        if let askingSoundEnabled { next.askingSoundEnabled = askingSoundEnabled }
        if let doneSoundEnabled { next.doneSoundEnabled = doneSoundEnabled }
        if let interactionEffectsEnabled { next.interactionEffectsEnabled = interactionEffectsEnabled }
        if let pixelParticlesEnabled { next.pixelParticlesEnabled = pixelParticlesEnabled }
        if let animationActivity { next.animationActivity = animationActivity }
        if let crosspetBridgeEnabled { next.crosspetBridgeEnabled = crosspetBridgeEnabled }
        if let crosspetStateDir {
            let trimmed = crosspetStateDir.trimmingCharacters(in: .whitespacesAndNewlines)
            next.crosspetStateDir = trimmed.isEmpty ? StageConfig.defaultCrosspetStateDir : trimmed
        }
        if let unknownFieldsUpdates {
            for (key, value) in unknownFieldsUpdates where !StageConfig.knownJSONKeys.contains(key) {
                next.unknownFields[key] = value
            }
        }
        return next
    }
}

// MARK: - ConfigStore (Single-Writer App Store with Schema v2 Migration, CAS, Backup & Watching)

public final class ConfigStore: @unchecked Sendable {
    public let fileURL: URL
    public let orcaBotsDirectory: URL
    private let knownOrcaBotIdsProvider: (() -> Set<String>)?
    private let expectedUID: uid_t

    private let serialQueue = DispatchQueue(label: "com.orca-pet-stage.config-store.serial")
    private var lastValidConfig: StageConfig = .default
    private var lastRevision: FileRevision?
    private var lastStatus: ConfigStoreStatus = .missing
    private var lastSelfWrittenRevision: FileRevision?
    private var watcher: DirectoryFileWatcher?

    public static var defaultFileURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["ORCA_PET_STAGE_CONFIG_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        if let path = env["ORCA_PET_STAGE_CONFIG"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/orca-pet-stage/config.json")
    }

    public static var defaultOrcaBotsDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["ORCA_BOTS_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let home = env["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".orca/bots", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orca/bots", isDirectory: true)
    }

    public init(
        fileURL: URL = ConfigStore.defaultFileURL,
        orcaBotsDirectory: URL = ConfigStore.defaultOrcaBotsDirectory,
        knownOrcaBotIdsProvider: (() -> Set<String>)? = nil
    ) {
        self.fileURL = fileURL
        self.orcaBotsDirectory = orcaBotsDirectory
        self.knownOrcaBotIdsProvider = knownOrcaBotIdsProvider
        self.expectedUID = getuid()
    }

    init(
        fileURL: URL,
        orcaBotsDirectory: URL = ConfigStore.defaultOrcaBotsDirectory,
        knownOrcaBotIdsProvider: (() -> Set<String>)? = nil,
        expectedUID: uid_t
    ) {
        self.fileURL = fileURL
        self.orcaBotsDirectory = orcaBotsDirectory
        self.knownOrcaBotIdsProvider = knownOrcaBotIdsProvider
        self.expectedUID = expectedUID
    }

    deinit {
        watcher?.stop()
    }

    public var currentLastValidConfig: StageConfig {
        serialQueue.sync { lastValidConfig }
    }

    public var currentRevision: FileRevision? {
        serialQueue.sync { lastRevision }
    }

    public var currentStatus: ConfigStoreStatus {
        serialQueue.sync { lastStatus }
    }

    public var isWatching: Bool {
        serialQueue.sync { watcher?.isActive ?? false }
    }

    /// Backward-compatible read API. Safely reads and migrates v1->v2 in memory without modifying disk.
    /// Returns the last valid config (or `.default` if none was ever loaded) on errors, future versions, or insecure files.
    public func load() -> StageConfig {
        loadResult().config
    }

    /// Backward-compatible save API. Never overwrites corrupt JSON, future schema versions, or insecure/symlinked files.
    public func save(_ config: StageConfig) {
        _ = try? write(config, expectation: .any)
    }

    public func loadResult() -> ConfigLoadResult {
        serialQueue.sync {
            readLocked(hardenPermissions: true)
        }
    }

    /// Explicit startup migration step (idempotent).
    /// - Missing file: returns `.missing` without creating anything.
    /// - Already v2: returns `.upToDate` without rewriting or creating a backup.
    /// - Legacy v1: backs up exact raw bytes (`0600`), verifies CAS revision, atomically writes v2 (`0600`), and records self-write hash.
    /// - Corrupt / future version / insecure: refuses to overwrite and preserves `lastValidConfig`.
    public func loadAndMigrateIfNeeded() -> ConfigMigrationResult {
        serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent

            let dirFDOpt: Int32?
            do {
                dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                    dirURL,
                    createIfMissing: false,
                    hardenTo0700: true,
                    expectedUID: expectedUID
                )
            } catch let err as ConfigStoreError {
                lastStatus = .insecure(error: err)
                return ConfigMigrationResult(
                    outcome: .refusedInsecure(error: err),
                    config: lastValidConfig,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            } catch {
                let err = ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: errno)
                lastStatus = .insecure(error: err)
                return ConfigMigrationResult(
                    outcome: .failed(error: err),
                    config: lastValidConfig,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            }

            guard let dirFD = dirFDOpt else {
                lastStatus = .missing
                lastRevision = nil
                return ConfigMigrationResult(
                    outcome: .missing,
                    config: lastValidConfig,
                    revision: nil,
                    status: .missing,
                    permissionsHardened: false
                )
            }
            defer { close(dirFD) }

            do {
                return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
                    let readOutcomeOpt: SecureConfigFileIO.ReadOutcome?
                do {
                    readOutcomeOpt = try SecureConfigFileIO.readSecureFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        maxBytes: SecureConfigFileIO.maxConfigBytes,
                        hardenModeTo0600: true,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    lastStatus = .insecure(error: err)
                    return ConfigMigrationResult(
                        outcome: .refusedInsecure(error: err),
                        config: lastValidConfig,
                        revision: lastRevision,
                        status: lastStatus,
                        permissionsHardened: false
                    )
                } catch {
                    let err = ConfigStoreError.ioFailure(operation: "read", errnoCode: errno)
                    lastStatus = .insecure(error: err)
                    return ConfigMigrationResult(
                        outcome: .failed(error: err),
                        config: lastValidConfig,
                        revision: lastRevision,
                        status: lastStatus,
                        permissionsHardened: false
                    )
                }

                guard let readOutcome = readOutcomeOpt else {
                    lastStatus = .missing
                    lastRevision = nil
                    return ConfigMigrationResult(
                        outcome: .missing,
                        config: lastValidConfig,
                        revision: nil,
                        status: .missing,
                        permissionsHardened: false
                    )
                }

                let obj: [String: Any]
                let foundVersion: Int
                do {
                    obj = try SecureConfigFileIO.parseStrictJSONObject(readOutcome.data)
                    foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                } catch let err as ConfigStoreError {
                    lastStatus = .corrupt(error: err, revision: readOutcome.revision)
                    lastRevision = readOutcome.revision
                    return ConfigMigrationResult(
                        outcome: .refusedCorrupt(error: err),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
                    lastStatus = .corrupt(error: err, revision: readOutcome.revision)
                    lastRevision = readOutcome.revision
                    return ConfigMigrationResult(
                        outcome: .refusedCorrupt(error: err),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                if foundVersion > StageConfig.currentSchemaVersion {
                    lastStatus = .futureVersion(
                        foundVersion: foundVersion,
                        supportedVersion: StageConfig.currentSchemaVersion,
                        revision: readOutcome.revision
                    )
                    lastRevision = readOutcome.revision
                    return ConfigMigrationResult(
                        outcome: .refusedFutureVersion(
                            foundVersion: foundVersion,
                            supportedVersion: StageConfig.currentSchemaVersion
                        ),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                if foundVersion == StageConfig.currentSchemaVersion {
                    let config = decodeV2Object(obj)
                    lastValidConfig = config
                    lastRevision = readOutcome.revision
                    lastStatus = .valid(version: foundVersion, revision: readOutcome.revision)
                    return ConfigMigrationResult(
                        outcome: .upToDate,
                        config: config,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                // Legacy v1 -> v2 migration with raw-bytes backup and atomic 0600 replace.
                let migrated = migrateV1Object(obj)
                let serialized: Data
                do {
                    serialized = try serialize(migrated.config)
                } catch let err as ConfigStoreError {
                    return ConfigMigrationResult(
                        outcome: .failed(error: err),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    return ConfigMigrationResult(
                        outcome: .failed(error: .serializationFailed),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let backupURL: URL
                do {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: foundVersion,
                        rawData: readOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    return ConfigMigrationResult(
                        outcome: .failed(error: err),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    return ConfigMigrationResult(
                        outcome: .failed(error: .backupFailed(detail: error.localizedDescription)),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let newRevision: FileRevision
                do {
                    newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        data: serialized,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    return ConfigMigrationResult(
                        outcome: .failed(error: err),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    return ConfigMigrationResult(
                        outcome: .failed(error: .ioFailure(operation: "write_migration", errnoCode: errno)),
                        config: lastValidConfig,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                recordSelfWriteLocked(revision: newRevision)
                lastValidConfig = migrated.config
                lastRevision = newRevision
                lastStatus = .migrated(
                    fromVersion: foundVersion,
                    toVersion: StageConfig.currentSchemaVersion,
                    backupURL: backupURL,
                    actions: migrated.actions,
                    revision: newRevision
                )
                return ConfigMigrationResult(
                    outcome: .migrated(
                        fromVersion: foundVersion,
                        toVersion: StageConfig.currentSchemaVersion,
                        backupURL: backupURL,
                        actions: migrated.actions
                    ),
                    config: migrated.config,
                    revision: newRevision,
                    status: lastStatus,
                    permissionsHardened: readOutcome.permissionsHardened
                )
                }
            } catch let err as ConfigStoreError {
                return ConfigMigrationResult(
                    outcome: .failed(error: err),
                    config: lastValidConfig,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            } catch {
                let err = ConfigStoreError.ioFailure(operation: "flock", errnoCode: errno)
                return ConfigMigrationResult(
                    outcome: .failed(error: err),
                    config: lastValidConfig,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            }
        }
    }

    public func write(
        _ config: StageConfig,
        expectation: RevisionExpectation = .any,
        forceOverwriteCorrupt: Bool = false
    ) throws -> ConfigWriteResult {
        try serialQueue.sync {
            try writeLocked(config, expectation: expectation, forceOverwriteCorrupt: forceOverwriteCorrupt)
        }
    }

    public func update(
        expectation: RevisionExpectation = .any,
        _ transform: (inout StageConfig) -> Void
    ) throws -> ConfigWriteResult {
        try serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent
            let createDirIfMissing: Bool
            switch expectation {
            case .any, .missing:
                createDirIfMissing = true
            case .matches:
                createDirIfMissing = false
            }

            let dirFDOpt: Int32?
            do {
                dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                    dirURL,
                    createIfMissing: createDirIfMissing,
                    hardenTo0700: true,
                    expectedUID: expectedUID
                )
            } catch let err as ConfigStoreError {
                lastStatus = .insecure(error: err)
                throw err
            }

            guard let dirFD = dirFDOpt else {
                lastStatus = .missing
                lastRevision = nil
                try checkExpectation(expectation, actual: nil)
                throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
            }
            defer { close(dirFD) }

            // Hold flock across the entire read -> validate -> transform -> backup -> atomic rename cycle
            // so concurrent ConfigStore instances / processes serialize cleanly without spurious conflicts.
            return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
                let currentOutcome: SecureConfigFileIO.ReadOutcome?
                do {
                    currentOutcome = try SecureConfigFileIO.readSecureFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        maxBytes: SecureConfigFileIO.maxConfigBytes,
                        hardenModeTo0600: true,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    lastStatus = .insecure(error: err)
                    throw err
                }

                let baseConfig: StageConfig
                var sourceVersionToBackup: Int? = nil
                var rawDataToBackup: Data? = nil

                if let currentOutcome {
                    let obj: [String: Any]
                    let foundVersion: Int
                    do {
                        obj = try SecureConfigFileIO.parseStrictJSONObject(currentOutcome.data)
                        foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                    } catch let err as ConfigStoreError {
                        lastStatus = .corrupt(error: err, revision: currentOutcome.revision)
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteCorrupt(detail: "\(err)")
                    }

                    if foundVersion > StageConfig.currentSchemaVersion {
                        lastStatus = .futureVersion(
                            foundVersion: foundVersion,
                            supportedVersion: StageConfig.currentSchemaVersion,
                            revision: currentOutcome.revision
                        )
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteFutureVersion(
                            found: foundVersion,
                            supported: StageConfig.currentSchemaVersion
                        )
                    }

                    try checkExpectation(expectation, actual: currentOutcome.revision)

                    if foundVersion == StageConfig.currentSchemaVersion {
                        baseConfig = decodeV2Object(obj)
                    } else {
                        baseConfig = migrateV1Object(obj).config
                        sourceVersionToBackup = foundVersion
                        rawDataToBackup = currentOutcome.data
                    }
                } else {
                    try checkExpectation(expectation, actual: nil)
                    baseConfig = .default
                }

                var next = baseConfig
                transform(&next)
                let normalized = normalizeForWrite(next)
                let serialized = try serialize(normalized)

                var backupURL: URL? = nil
                if let sourceVersion = sourceVersionToBackup, let rawData = rawDataToBackup {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: sourceVersion,
                        rawData: rawData,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                }

                let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                    dirFD: dirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    data: serialized,
                    expectedUID: expectedUID
                )
                recordSelfWriteLocked(revision: newRevision)
                lastValidConfig = normalized
                lastRevision = newRevision
                lastStatus = .valid(version: StageConfig.currentSchemaVersion, revision: newRevision)
                return ConfigWriteResult(config: normalized, revision: newRevision, backupURL: backupURL, status: lastStatus)
            }
        }
    }

    /// Explicit in-process trust confirmation for the currently stored `ttsSpeakCommand`.
    public func confirmTTSCommand(expectation: RevisionExpectation = .any) throws -> ConfigWriteResult {
        try update(expectation: expectation) { config in
            config = config.confirmingTTSCommand()
        }
    }

    public func listBackups() -> [URL] {
        serialQueue.sync {
            SecureConfigFileIO.listBackupURLs(
                dirURL: fileURL.deletingLastPathComponent(),
                baseFileName: fileURL.lastPathComponent,
                expectedUID: expectedUID
            )
        }
    }

    /// Restores exact raw bytes from the specified (or latest) backup file with `0600` atomic replacement.
    public func restoreBackup(
        from backupURL: URL? = nil,
        expectation: RevisionExpectation = .any
    ) throws -> ConfigRestoreResult {
        try serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent

            let resolvedBackup: URL
            if let backupURL {
                resolvedBackup = backupURL
            } else if let latest = SecureConfigFileIO.listBackupURLs(
                dirURL: dirURL,
                baseFileName: fileName,
                expectedUID: expectedUID
            ).first {
                resolvedBackup = latest
            } else {
                throw ConfigStoreError.backupNotFound
            }

            let backupDirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                resolvedBackup.deletingLastPathComponent(),
                createIfMissing: false,
                hardenTo0700: false,
                expectedUID: expectedUID
            )
            guard let backupDirFD = backupDirFDOpt else {
                throw ConfigStoreError.backupNotFound
            }
            defer { close(backupDirFD) }

            guard let backupOutcome = try SecureConfigFileIO.readSecureFile(
                dirFD: backupDirFD,
                fileName: resolvedBackup.lastPathComponent,
                displayPath: resolvedBackup.path,
                maxBytes: SecureConfigFileIO.maxConfigBytes,
                hardenModeTo0600: true,
                expectedUID: expectedUID
            ) else {
                throw ConfigStoreError.backupNotFound
            }

            let targetDirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                dirURL,
                createIfMissing: true,
                hardenTo0700: true,
                expectedUID: expectedUID
            )
            guard let targetDirFD = targetDirFDOpt else {
                throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
            }
            defer { close(targetDirFD) }

            return try SecureConfigFileIO.withDirectoryLock(dirFD: targetDirFD) {
                let currentOutcome = try SecureConfigFileIO.readSecureFile(
                    dirFD: targetDirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    maxBytes: SecureConfigFileIO.maxConfigBytes,
                    hardenModeTo0600: false,
                    expectedUID: expectedUID
                )
                try checkExpectation(expectation, actual: currentOutcome?.revision)

                let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                    dirFD: targetDirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    data: backupOutcome.data,
                    expectedUID: expectedUID
                )
                recordSelfWriteLocked(revision: newRevision)

                // Refresh in-memory view from the restored raw bytes.
                let reloaded = readLocked(hardenPermissions: true)
                return ConfigRestoreResult(
                    config: reloaded.config,
                    restoredFrom: resolvedBackup,
                    revision: newRevision,
                    status: reloaded.status
                )
            }
        }
    }

    // MARK: - Parent Directory Watcher Interface (Slice 13 Wiring)

    @discardableResult
    public func startWatching(
        debounceInterval: TimeInterval = 0.15,
        queue: DispatchQueue = .main,
        onChange: @escaping @Sendable (ConfigChangeEvent) -> Void
    ) -> Result<Void, ConfigStoreError> {
        // Detach any prior watcher under serialQueue and stop it outside to prevent lock inversion.
        let previous: DirectoryFileWatcher? = serialQueue.sync {
            let old = watcher
            watcher = nil
            // Capture current baseline so unrelated directory events do not emit spurious callbacks.
            _ = readLocked(hardenPermissions: false)
            return old
        }
        previous?.stop()

        let newWatcher = DirectoryFileWatcher(
            fileURL: fileURL,
            debounceInterval: debounceInterval,
            callbackQueue: queue,
            expectedUID: expectedUID
        ) { [weak self] in
            self?.handleDebouncedWatchEvent(onChange: onChange)
        }
        let result = newWatcher.start()
        if case .success = result {
            serialQueue.sync {
                watcher = newWatcher
            }
        }
        return result
    }

    public func stopWatching() {
        let old: DirectoryFileWatcher? = serialQueue.sync {
            let current = watcher
            watcher = nil
            return current
        }
        old?.stop()
    }

    // MARK: - Internal Implementation

    private func handleDebouncedWatchEvent(onChange: @escaping @Sendable (ConfigChangeEvent) -> Void) {
        let eventOpt: (ConfigChangeEvent, DirectoryFileWatcher)? = serialQueue.sync {
            guard let activeWatcher = watcher, activeWatcher.isActive else { return nil }
            let previousConfig = lastValidConfig
            let previousRevision = lastRevision
            let previousStatus = lastStatus

            let result = readLocked(hardenPermissions: true)
            let now = Date().timeIntervalSince1970

            if let selfRev = lastSelfWrittenRevision,
               let rev = result.revision,
               rev.inode == selfRev.inode,
               rev.sha256 == selfRev.sha256,
               rev.mode == selfRev.mode {
                return nil
            }

            let reason: ConfigChangeReason
            switch result.status {
            case .missing:
                if case .missing = previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalDelete
            case .insecure:
                if result.status == previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalPermissionChange
            case .corrupt, .futureVersion:
                if result.revision == previousRevision && result.status == previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalError
            case .valid, .migrated:
                if result.revision == previousRevision { return nil }
                if let prev = previousRevision,
                   let curr = result.revision,
                   prev.sha256 == curr.sha256,
                   prev.mode == curr.mode {
                    return nil
                }
                lastSelfWrittenRevision = nil
                reason = .externalModify
            }

            let event = ConfigChangeEvent(
                loadResult: result,
                previousConfig: previousConfig,
                reason: reason,
                occurredAt: now
            )
            return (event, activeWatcher)
        }

        if let (event, activeWatcher) = eventOpt {
            activeWatcher.dispatchCallback {
                onChange(event)
            }
        }
    }

    private func readLocked(hardenPermissions: Bool) -> ConfigLoadResult {
        let dirURL = fileURL.deletingLastPathComponent()
        let fileName = fileURL.lastPathComponent

        let dirFDOpt: Int32?
        do {
            dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                dirURL,
                createIfMissing: false,
                hardenTo0700: hardenPermissions,
                expectedUID: expectedUID
            )
        } catch let err as ConfigStoreError {
            lastStatus = .insecure(error: err)
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: errno)
            lastStatus = .insecure(error: err)
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        }

        guard let dirFD = dirFDOpt else {
            lastStatus = .missing
            lastRevision = nil
            return ConfigLoadResult(
                config: lastValidConfig,
                status: .missing,
                revision: nil,
                error: nil,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: false
            )
        }
        defer { close(dirFD) }

        let readOutcomeOpt: SecureConfigFileIO.ReadOutcome?
        do {
            readOutcomeOpt = try SecureConfigFileIO.readSecureFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                maxBytes: SecureConfigFileIO.maxConfigBytes,
                hardenModeTo0600: hardenPermissions,
                expectedUID: expectedUID
            )
        } catch let err as ConfigStoreError {
            lastStatus = .insecure(error: err)
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.ioFailure(operation: "read", errnoCode: errno)
            lastStatus = .insecure(error: err)
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        }

        guard let readOutcome = readOutcomeOpt else {
            lastStatus = .missing
            lastRevision = nil
            return ConfigLoadResult(
                config: lastValidConfig,
                status: .missing,
                revision: nil,
                error: nil,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: false
            )
        }

        let obj: [String: Any]
        let foundVersion: Int
        do {
            obj = try SecureConfigFileIO.parseStrictJSONObject(readOutcome.data)
            foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
        } catch let err as ConfigStoreError {
            lastStatus = .corrupt(error: err, revision: readOutcome.revision)
            lastRevision = readOutcome.revision
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
            lastStatus = .corrupt(error: err, revision: readOutcome.revision)
            lastRevision = readOutcome.revision
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        }

        if foundVersion > StageConfig.currentSchemaVersion {
            let err = ConfigStoreError.futureSchemaVersion(
                found: foundVersion,
                supported: StageConfig.currentSchemaVersion
            )
            lastStatus = .futureVersion(
                foundVersion: foundVersion,
                supportedVersion: StageConfig.currentSchemaVersion,
                revision: readOutcome.revision
            )
            lastRevision = readOutcome.revision
            return ConfigLoadResult(
                config: lastValidConfig,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        }

        if foundVersion == StageConfig.currentSchemaVersion {
            let config = decodeV2Object(obj)
            lastValidConfig = config
            lastRevision = readOutcome.revision
            lastStatus = .valid(version: foundVersion, revision: readOutcome.revision)
            return ConfigLoadResult(
                config: config,
                status: lastStatus,
                revision: readOutcome.revision,
                error: nil,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: false
            )
        }

        // Legacy v1 -> in-memory v2 migration (no disk write inside load()).
        let migrated = migrateV1Object(obj)
        lastValidConfig = migrated.config
        lastRevision = readOutcome.revision
        lastStatus = .valid(version: foundVersion, revision: readOutcome.revision)
        return ConfigLoadResult(
            config: migrated.config,
            status: lastStatus,
            revision: readOutcome.revision,
            error: nil,
            migrationActions: migrated.actions,
            permissionsHardened: readOutcome.permissionsHardened,
            usedLastValidFallback: false
        )
    }

    private func normalizeForWrite(_ config: StageConfig) -> StageConfig {
        var normalized = config
        normalized.schemaVersion = StageConfig.currentSchemaVersion
        // Reconcile pause/enabled and TTS command confirmation hash even after direct struct mutations.
        let effectivePaused = normalized.paused || !normalized.enabled
        normalized.paused = effectivePaused
        normalized.enabled = !effectivePaused
        if !effectivePaused {
            normalized.pauseUntil = nil
        }
        let trimmedCmd = normalized.ttsSpeakCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.ttsSpeakCommand = (trimmedCmd?.isEmpty == false) ? trimmedCmd : nil
        if let cmd = normalized.ttsSpeakCommand {
            let expectedHash = StageConfig.commandFingerprint(cmd)
            let cleanedHash = normalized.ttsCommandConfirmedHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.ttsCommandPendingConfirmation,
               let hash = cleanedHash,
               AuthTokenManager.constantTimeEqual(hash, expectedHash) {
                normalized.ttsCommandConfirmedHash = hash
                normalized.ttsCommandPendingConfirmation = false
            } else {
                normalized.ttsCommandConfirmedHash = nil
                normalized.ttsCommandPendingConfirmation = true
            }
        } else {
            normalized.ttsCommandConfirmedHash = nil
            normalized.ttsCommandPendingConfirmation = false
        }
        return normalized
    }

    private func writeLocked(
        _ config: StageConfig,
        expectation: RevisionExpectation,
        forceOverwriteCorrupt: Bool
    ) throws -> ConfigWriteResult {
        let normalized = normalizeForWrite(config)
        let serialized = try serialize(normalized)

        let dirURL = fileURL.deletingLastPathComponent()
        let fileName = fileURL.lastPathComponent
        guard let dirFD = try SecureConfigFileIO.openSecureParentDirectory(
            dirURL,
            createIfMissing: true,
            hardenTo0700: true,
            expectedUID: expectedUID
        ) else {
            throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
        }
        defer { close(dirFD) }

        return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
            let currentOutcome = try SecureConfigFileIO.readSecureFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                maxBytes: SecureConfigFileIO.maxConfigBytes,
                hardenModeTo0600: false,
                expectedUID: expectedUID
            )

            var backupURL: URL? = nil
            if let currentOutcome {
                let obj: [String: Any]
                let foundVersion: Int
                do {
                    obj = try SecureConfigFileIO.parseStrictJSONObject(currentOutcome.data)
                    foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                } catch let err as ConfigStoreError {
                    if !forceOverwriteCorrupt {
                        lastStatus = .corrupt(error: err, revision: currentOutcome.revision)
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteCorrupt(detail: "\(err)")
                    }
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: 0,
                        rawData: currentOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                    try checkExpectation(expectation, actual: currentOutcome.revision)
                    let newRev = try SecureConfigFileIO.atomicWritePrivateFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        data: serialized,
                        expectedUID: expectedUID
                    )
                    recordSelfWriteLocked(revision: newRev)
                    lastValidConfig = normalized
                    lastRevision = newRev
                    lastStatus = .valid(version: StageConfig.currentSchemaVersion, revision: newRev)
                    return ConfigWriteResult(config: normalized, revision: newRev, backupURL: backupURL, status: lastStatus)
                }

                if foundVersion > StageConfig.currentSchemaVersion {
                    lastStatus = .futureVersion(
                        foundVersion: foundVersion,
                        supportedVersion: StageConfig.currentSchemaVersion,
                        revision: currentOutcome.revision
                    )
                    lastRevision = currentOutcome.revision
                    throw ConfigStoreError.refusedOverwriteFutureVersion(
                        found: foundVersion,
                        supported: StageConfig.currentSchemaVersion
                    )
                }

                try checkExpectation(expectation, actual: currentOutcome.revision)

                if foundVersion < StageConfig.currentSchemaVersion {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: foundVersion,
                        rawData: currentOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                }
            } else {
                try checkExpectation(expectation, actual: nil)
            }

            let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                data: serialized,
                expectedUID: expectedUID
            )
            recordSelfWriteLocked(revision: newRevision)
            lastValidConfig = normalized
            lastRevision = newRevision
            lastStatus = .valid(version: StageConfig.currentSchemaVersion, revision: newRevision)
            return ConfigWriteResult(config: normalized, revision: newRevision, backupURL: backupURL, status: lastStatus)
        }
    }

    private func decodeV2Object(_ obj: [String: Any]) -> StageConfig {
        let patch = StageConfigPatch.fromJSONObject(obj)
        var config = patch.apply(to: .default)
        config.schemaVersion = StageConfig.currentSchemaVersion
        return config
    }

    private func migrateV1Object(_ obj: [String: Any]) -> (config: StageConfig, actions: [String]) {
        var actions: [String] = []
        let patch = StageConfigPatch.fromJSONObject(obj)
        var config = patch.apply(to: .default)
        config.schemaVersion = StageConfig.currentSchemaVersion

        // 1. Legacy hostMode: hosts/orca -> follow (and hostMode=hosts), standalone -> desktop.
        if let explicitDisplay = patch.displayMode {
            config.displayMode = explicitDisplay
            config.hostMode = explicitDisplay.defaultHostMode
        } else if let legacyHost = patch.hostMode {
            switch legacyHost {
            case .hosts:
                config.displayMode = .follow
                config.hostMode = .hosts
                actions.append("hostMode:hosts->displayMode:follow")
            case .orca:
                config.displayMode = .follow
                config.hostMode = .hosts
                actions.append("hostMode:orca->displayMode:follow")
            case .standalone:
                config.displayMode = .desktop
                config.hostMode = .standalone
                actions.append("hostMode:standalone->displayMode:desktop")
            }
        } else {
            config.displayMode = .follow
            config.hostMode = .hosts
        }

        // 2. Legacy enabled=false -> recoverable paused=true (pauseUntil=nil).
        if patch.paused == nil && patch.enabled == false {
            config.paused = true
            config.pauseUntil = nil
            config.enabled = false
            actions.append("enabled:false->paused:true")
        }

        // 3. Legacy showDiscoveredBots=true -> pin ONLY known Orca bots (never external harnesses).
        // Namespace harness-colliding Orca bot slugs (e.g. `codex` -> `orca:codex`) so they never pin the harness.
        if patch.showDiscoveredBots == true {
            let knownOrca = resolveKnownOrcaBotIds()
            var pins = Set(config.pinnedBots)
            for rawId in knownOrca {
                guard let parsed = PersistedEntityKey(raw: rawId) else { continue }
                switch parsed {
                case .orcaBot:
                    pins.insert(parsed.storageKey)
                case .flat(let id):
                    if HarnessIdNormalizer.isHarnessOrAlias(id) {
                        pins.insert(PersistedEntityKey.orcaBot(slug: id).storageKey)
                    } else {
                        pins.insert(id)
                    }
                }
            }
            config.pinnedBots = pins.sorted()
            config.showDiscoveredBots = false
            actions.append("showDiscoveredBots:true->pinnedBots:\(knownOrca.count)")
        }

        // 4. Legacy ttsSpeakCommand -> preserve command, require explicit confirmation before enabling.
        if config.ttsSpeakCommand != nil {
            config.ttsCommandConfirmedHash = nil
            config.ttsCommandPendingConfirmation = true
            actions.append("ttsSpeakCommand->pendingConfirmation")
        }

        return (config, actions)
    }

    private func resolveKnownOrcaBotIds() -> Set<String> {
        if let provider = knownOrcaBotIdsProvider {
            return Set(provider().compactMap { PersistedEntityKey.normalize($0) })
        }
        return SecureConfigFileIO.discoverKnownOrcaBotIds(in: orcaBotsDirectory, expectedUID: expectedUID)
    }

    private func serialize(_ config: StageConfig) throws -> Data {
        let payload = config.toPersistenceJSONObject()
        guard JSONSerialization.isValidJSONObject(payload) else {
            throw ConfigStoreError.serializationFailed
        }
        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        } catch {
            throw ConfigStoreError.serializationFailed
        }
    }

    private func checkExpectation(_ expectation: RevisionExpectation, actual: FileRevision?) throws {
        switch expectation {
        case .any:
            return
        case .missing:
            if actual != nil {
                throw ConfigStoreError.versionConflict(expected: expectation, actual: actual)
            }
        case .matches(let expected):
            if actual != expected {
                throw ConfigStoreError.versionConflict(expected: expectation, actual: actual)
            }
        }
    }

    private func recordSelfWriteLocked(revision: FileRevision) {
        lastSelfWrittenRevision = revision
    }
}
