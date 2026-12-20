import CryptoKit
import Darwin
import Foundation
import OrcaPetStageCore
import ServiceManagement

// MARK: - Errors & Models

/// Errors emitted by `ResourceInstaller`. All descriptions redact home prefixes.
public enum ResourceInstallerError: Error, Equatable, Sendable, CustomStringConvertible {
    case isolationViolation(String)
    case missingBundledResource(displayPath: String)
    case invalidResourcePath(displayPath: String, reason: String)
    case symlinkRejected(displayPath: String)
    case hardlinkRejected(displayPath: String, linkCount: Int)
    case notRegularFile(displayPath: String)
    case notDirectory(displayPath: String)
    case ownershipMismatch(displayPath: String, ownerUID: UInt32, expectedUID: UInt32)
    case insecurePermissions(displayPath: String, mode: UInt16)
    case fileTooLarge(displayPath: String, size: Int64, maxBytes: Int)
    case invalidBinaryFormat(displayPath: String, detail: String)
    case crossVolumeUnsupported(sourceDevice: UInt64, targetDevice: UInt64)
    case lockFailed(displayPath: String, errnoCode: Int32)
    case backupFailed(detail: String)
    case rollbackFailed(detail: String)
    case legacyAgentUnowned(displayPath: String)
    case loginItemError(detail: String)
    case ioFailure(operation: String, errnoCode: Int32)

    public var errorCode: String {
        switch self {
        case .isolationViolation: return "isolation_violation"
        case .missingBundledResource: return "missing_bundled_resource"
        case .invalidResourcePath: return "invalid_resource_path"
        case .symlinkRejected: return "symlink_rejected"
        case .hardlinkRejected: return "hardlink_rejected"
        case .notRegularFile: return "not_regular_file"
        case .notDirectory: return "not_directory"
        case .ownershipMismatch: return "ownership_mismatch"
        case .insecurePermissions: return "insecure_permissions"
        case .fileTooLarge: return "file_too_large"
        case .invalidBinaryFormat: return "invalid_binary_format"
        case .crossVolumeUnsupported: return "cross_volume_unsupported"
        case .lockFailed: return "lock_failed"
        case .backupFailed: return "backup_failed"
        case .rollbackFailed: return "rollback_failed"
        case .legacyAgentUnowned: return "legacy_agent_unowned"
        case .loginItemError: return "login_item_error"
        case .ioFailure: return "io_failure"
        }
    }

    public var description: String {
        switch self {
        case .isolationViolation(let detail):
            return "Isolation mode violation: \(detail)"
        case .missingBundledResource(let path):
            return "Missing bundled resource: \(path)"
        case .invalidResourcePath(let path, let reason):
            return "Invalid resource path (\(path)): \(reason)"
        case .symlinkRejected(let path):
            return "Refusing to traverse or modify symlink: \(path)"
        case .hardlinkRejected(let path, let count):
            return "Refusing to use hardlinked file (\(count) links): \(path)"
        case .notRegularFile(let path):
            return "Expected regular file: \(path)"
        case .notDirectory(let path):
            return "Expected directory: \(path)"
        case .ownershipMismatch(let path, let owner, let expected):
            return "Ownership mismatch at \(path) (owner uid \(owner), expected \(expected))"
        case .insecurePermissions(let path, let mode):
            return String(format: "Insecure writable permissions (0%o) at %@", mode, path)
        case .fileTooLarge(let path, let size, let maxBytes):
            return "File too large at \(path) (\(size) bytes > \(maxBytes))"
        case .invalidBinaryFormat(let path, let detail):
            return "Invalid helper binary format at \(path): \(detail)"
        case .crossVolumeUnsupported(let src, let dst):
            return "Atomic replacement requires same volume (staging device \(src) != target device \(dst))"
        case .lockFailed(let path, let code):
            return "Failed to acquire directory lock for \(path) (errno \(code))"
        case .backupFailed(let detail):
            return "Backup failed: \(detail)"
        case .rollbackFailed(let detail):
            return "Rollback failed: \(detail)"
        case .legacyAgentUnowned(let path):
            return "Refusing to modify unowned LaunchAgent plist: \(path)"
        case .loginItemError(let detail):
            return "Login item handoff error: \(detail)"
        case .ioFailure(let operation, let code):
            return "Filesystem error during \(operation) (errno \(code))"
        }
    }
}

/// Migration-only login-item status scoped to legacy KeepAlive LaunchAgent handoff.
/// Runtime launch-at-login controls belong exclusively to `LoginController` / `OrcaPetStageCore.LoginItemStatus`.
public enum LegacyMigrationLoginStatus: String, Equatable, Sendable {
    case notRegistered = "not_registered"
    case enabled = "enabled"
    case requiresApproval = "requires_approval"
    case notFound = "not_found"
    case unavailable = "unavailable"
}

public protocol LaunchAgentManaging: Sendable {
    func isLoaded(label: String) -> Bool
    func bootout(label: String, plistURL: URL) throws
}

public protocol LoginItemManaging: Sendable {
    var status: LegacyMigrationLoginStatus { get }
    func register() throws
    func unregister() throws
}

/// Safe no-op manager used automatically in isolated mode so tests never touch shared launchd.
public struct DisabledLaunchAgentManager: LaunchAgentManaging {
    public init() {}
    public func isLoaded(label: String) -> Bool { false }
    public func bootout(label: String, plistURL: URL) throws {
        throw ResourceInstallerError.isolationViolation("Shared launchd access is disabled.")
    }
}

/// Production launchd adapter; refuses execution unless explicitly allowed outside isolated mode.
public struct SystemLaunchAgentManager: LaunchAgentManaging {
    private let uid: uid_t

    public init(uid: uid_t = getuid()) {
        self.uid = uid
    }

    public func isLoaded(label: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["print", "gui/\(uid)/\(label)"]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    public func bootout(label: String, plistURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["bootout", "gui/\(uid)/\(label)"]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 && isLoaded(label: label) {
            throw ResourceInstallerError.ioFailure(operation: "launchctl_bootout", errnoCode: proc.terminationStatus)
        }
    }
}

/// Safe no-op manager used in isolated mode or when `SMAppService` is disabled.
public struct DisabledLoginItemManager: LoginItemManaging {
    public init() {}
    public var status: LegacyMigrationLoginStatus { .unavailable }
    public func register() throws {
        throw ResourceInstallerError.isolationViolation("SMAppService access is disabled.")
    }
    public func unregister() throws {
        throw ResourceInstallerError.isolationViolation("SMAppService access is disabled.")
    }
}

/// macOS 13+ `SMAppService.mainApp` wrapper for login-item registration without KeepAlive plists.
public struct SystemSMAppServiceManager: LoginItemManaging {
    public init() {}

    public var status: LegacyMigrationLoginStatus {
        guard #available(macOS 13.0, *) else { return .unavailable }
        switch SMAppService.mainApp.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unavailable
        }
    }

    public func register() throws {
        guard #available(macOS 13.0, *) else {
            throw ResourceInstallerError.loginItemError(detail: "SMAppService requires macOS 13+")
        }
        do {
            try SMAppService.mainApp.register()
        } catch {
            throw ResourceInstallerError.loginItemError(detail: error.localizedDescription)
        }
    }

    public func unregister() throws {
        guard #available(macOS 13.0, *) else {
            throw ResourceInstallerError.loginItemError(detail: "SMAppService requires macOS 13+")
        }
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            throw ResourceInstallerError.loginItemError(detail: error.localizedDescription)
        }
    }
}

// MARK: - Configuration & Result Contracts

public struct ResourceInstallerConfig: Sendable {
    public static let defaultLegacyPlistLabel = "com.local.orca-pet-stage"
    public static let defaultDisplayName = "AI Pet Stage"
    public static let defaultAppBundleName = "OrcaPetStage.app"
    public static let modelPetsDirectoryName = "model-pets"

    public let sourceAppBundleURL: URL
    public let installRootURL: URL
    public let binDirectoryURL: URL
    public let configFileURL: URL
    public let stateFileURL: URL
    public let tokenFileURL: URL
    public let launchAgentsDirectoryURL: URL
    public let backupDirectoryURL: URL
    public let metadataFileURL: URL
    public let legacyPlistLabel: String
    public let port: UInt16
    public let isolatedMode: Bool
    public let allowSystemLaunchd: Bool
    public let allowSMAppService: Bool
    public let requireMachOHelper: Bool
    public let allowedSourceOwnerUIDs: Set<uid_t>

    public init(
        sourceAppBundleURL: URL = Bundle.main.bundleURL,
        installRootURL: URL? = nil,
        binDirectoryURL: URL? = nil,
        configFileURL: URL? = nil,
        stateFileURL: URL? = nil,
        tokenFileURL: URL? = nil,
        launchAgentsDirectoryURL: URL? = nil,
        backupDirectoryURL: URL? = nil,
        metadataFileURL: URL? = nil,
        legacyPlistLabel: String = ResourceInstallerConfig.defaultLegacyPlistLabel,
        port: UInt16 = StageProtocol.defaultPort,
        isolatedMode: Bool = false,
        allowSystemLaunchd: Bool? = nil,
        allowSMAppService: Bool? = nil,
        requireMachOHelper: Bool = true,
        allowedSourceOwnerUIDs: Set<uid_t> = [getuid(), 0],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        let resolvedRoot = (installRootURL ?? homeDirectory.appendingPathComponent(".local/share/orca-pet-stage", isDirectory: true)).standardizedFileURL
        self.sourceAppBundleURL = sourceAppBundleURL.standardizedFileURL
        self.installRootURL = resolvedRoot
        self.binDirectoryURL = (binDirectoryURL ?? resolvedRoot.appendingPathComponent("bin", isDirectory: true)).standardizedFileURL
        self.configFileURL = (configFileURL ?? homeDirectory.appendingPathComponent(".config/orca-pet-stage/config.json")).standardizedFileURL
        self.stateFileURL = (stateFileURL ?? resolvedRoot.appendingPathComponent("state.json")).standardizedFileURL
        self.tokenFileURL = (tokenFileURL ?? resolvedRoot.appendingPathComponent("auth.token")).standardizedFileURL
        self.launchAgentsDirectoryURL = (launchAgentsDirectoryURL ?? homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)).standardizedFileURL
        self.backupDirectoryURL = (backupDirectoryURL ?? resolvedRoot.appendingPathComponent("backups/resource-installer", isDirectory: true)).standardizedFileURL
        self.metadataFileURL = (metadataFileURL ?? resolvedRoot.appendingPathComponent("state/resource-deployment.json")).standardizedFileURL
        self.legacyPlistLabel = legacyPlistLabel
        self.port = port
        self.isolatedMode = isolatedMode
        self.allowSystemLaunchd = isolatedMode ? false : (allowSystemLaunchd ?? true)
        self.allowSMAppService = isolatedMode ? false : (allowSMAppService ?? true)
        self.requireMachOHelper = requireMachOHelper
        self.allowedSourceOwnerUIDs = allowedSourceOwnerUIDs
    }

    /// Builds configuration from process environment, enforcing strict isolation checks when
    /// `ORCA_PET_STAGE_ISOLATED=1` is set so tests never touch shared launchd, GUI, or live data.
    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> ResourceInstallerConfig {
        let isolated = environment["ORCA_PET_STAGE_ISOLATED"] == "1"
        let disableSM = environment["ORCA_PET_STAGE_DISABLE_SMAPPSERVICE"] == "1"

        func envURL(_ key: String, isDirectory: Bool = false) -> URL? {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            let expanded = (raw as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: isDirectory).standardizedFileURL
        }

        let port: UInt16
        if let rawPort = environment["ORCA_PET_STAGE_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPort.isEmpty {
            guard let parsed = UInt16(rawPort), parsed >= 1024 else {
                throw ResourceInstallerError.isolationViolation("Invalid ORCA_PET_STAGE_PORT (expected 1024..65535).")
            }
            port = parsed
        } else if isolated {
            throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_PORT must be set explicitly in isolated mode.")
        } else {
            port = StageProtocol.defaultPort
        }

        let rootURL = envURL("ORCA_PET_STAGE_ROOT", isDirectory: true)
        let binURL = envURL("ORCA_PET_STAGE_BIN_DIR", isDirectory: true)
        let configURL = envURL("ORCA_PET_STAGE_CONFIG_PATH") ?? envURL("ORCA_PET_STAGE_CONFIG")
        let stateURL = envURL("ORCA_PET_STAGE_STATE_PATH")
        let tokenURL = envURL("ORCA_PET_STAGE_TOKEN_PATH")
        let plistDirURL = envURL("ORCA_PET_STAGE_PLIST_DIR", isDirectory: true)
        let rawLabel = environment["ORCA_PET_STAGE_PLIST_LABEL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = rawLabel.isEmpty
            ? (isolated ? "com.local.orca-pet-stage.isolated" : defaultLegacyPlistLabel)
            : rawLabel

        if isolated {
            if port == StageProtocol.defaultPort {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not use live default port \(StageProtocol.defaultPort).")
            }
            if label == defaultLegacyPlistLabel {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not use live LaunchAgent label \(defaultLegacyPlistLabel).")
            }
            guard rootURL != nil else {
                throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_ROOT is required in isolated mode.")
            }
            guard configURL != nil else {
                throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_CONFIG_PATH is required in isolated mode.")
            }
            guard stateURL != nil else {
                throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_STATE_PATH is required in isolated mode.")
            }
            guard tokenURL != nil else {
                throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_TOKEN_PATH is required in isolated mode.")
            }
            guard plistDirURL != nil else {
                throw ResourceInstallerError.isolationViolation("ORCA_PET_STAGE_PLIST_DIR is required in isolated mode.")
            }
            let liveLaunchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true).standardizedFileURL
            if plistDirURL!.path == liveLaunchAgents.path {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not target ~/Library/LaunchAgents.")
            }
        }

        return ResourceInstallerConfig(
            sourceAppBundleURL: bundle.bundleURL,
            installRootURL: rootURL,
            binDirectoryURL: binURL,
            configFileURL: configURL ?? ConfigStore.defaultFileURL,
            stateFileURL: stateURL ?? PetStateStore.defaultFileURL,
            tokenFileURL: tokenURL ?? AuthTokenManager.defaultFileURL,
            launchAgentsDirectoryURL: plistDirURL,
            legacyPlistLabel: label,
            port: port,
            isolatedMode: isolated,
            allowSystemLaunchd: !isolated,
            allowSMAppService: !isolated && !disableSM,
            homeDirectory: homeDirectory
        )
    }

    public var notifyScriptDestinationURL: URL {
        binDirectoryURL.appendingPathComponent("notify-stage.sh")
    }

    public var stageHelperDestinationURL: URL {
        binDirectoryURL.appendingPathComponent("StageHelper")
    }

    public var legacyPlistURL: URL {
        launchAgentsDirectoryURL.appendingPathComponent("\(legacyPlistLabel).plist")
    }

    public var bundledNotifyScriptURL: URL {
        sourceAppBundleURL.appendingPathComponent("Contents/Resources/bin/notify-stage.sh")
    }

    public var bundledStageHelperURL: URL {
        let preferred = sourceAppBundleURL.appendingPathComponent("Contents/Helpers/StageHelper")
        if FileManager.default.fileExists(atPath: preferred.path) {
            return preferred
        }
        return sourceAppBundleURL.appendingPathComponent("Contents/Resources/bin/StageHelper")
    }

    public var bundledModelPetsURL: URL {
        sourceAppBundleURL
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(Self.modelPetsDirectoryName, isDirectory: true)
    }
}

public enum ResourceDeploymentOutcome: String, Equatable, Sendable {
    case installed = "installed"
    case upgraded = "upgraded"
    case upToDate = "up_to_date"
    case skippedNoBundledHelper = "skipped_no_bundled_helper"
}

public struct BundledModelPetsReport: Equatable, Sendable {
    public let present: Bool
    public let approvedAssetIds: [String]
    public let warnings: [String]

    public var count: Int { approvedAssetIds.count }
    public var hasGap: Bool { approvedAssetIds.isEmpty }
}

public struct ResourceDeploymentMetadata: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let appVersion: String
    public let bundleIdentifier: String
    public let displayName: String
    public let notifyScriptSHA256: String
    public let stageHelperSHA256: String
    public let deployedAtMs: Int64
    public let modelPetsCount: Int
    public let modelPetsIds: [String]
    public let legacyKeepAliveMigrated: Bool
}

public struct ResourceDeploymentResult: Equatable, Sendable {
    public let outcome: ResourceDeploymentOutcome
    public let notifyScriptDisplayPath: String
    public let stageHelperDisplayPath: String
    public let appVersion: String
    public let backupDisplayPath: String?
    public let modelPets: BundledModelPetsReport
    public let legacyAgentMigration: LegacyAgentMigrationResult?
    public let warnings: [String]
}

public enum LegacyAgentMigrationOutcome: String, Equatable, Sendable {
    case notFound = "not_found"
    case alreadyNonKeepAlive = "already_non_keep_alive"
    case migratedKeepAliveDisabled = "migrated_keep_alive_disabled"
    case migratedToSMAppService = "migrated_to_sm_app_service"
    case pendingSMAppServiceApproval = "pending_sm_app_service_approval"
    case skippedUnowned = "skipped_unowned"
    case failedPreservedOriginal = "failed_preserved_original"
}

public struct LegacyAgentMigrationResult: Equatable, Sendable {
    public let outcome: LegacyAgentMigrationOutcome
    public let hadKeepAlive: Bool
    public let backupURL: URL?
    public let backupDisplayPath: String?
    public let loginItemStatus: LegacyMigrationLoginStatus?
    public let pendingBootoutOnExit: Bool
    public let warning: String?
}

public struct HelperHealthReport: Equatable, Sendable {
    public let ok: Bool
    public let notifyScriptDisplayPath: String
    public let stageHelperDisplayPath: String
    public let issues: [String]
}

// MARK: - Internal File Descriptors & Metadata

private struct FileSnapshot {
    let dev: dev_t
    let ino: ino_t
    let mode: mode_t
    let bytes: Data
    let sha256: String
}

private struct ReplacedArtifact {
    let name: String
    let previous: FileSnapshot?
    let writtenDev: dev_t
    let writtenIno: ino_t
    let writtenSHA256: String
}

// MARK: - ResourceInstaller

/// Zero-CLT, zero-Python, pure-Swift first-launch resource deployer for binary `OrcaPetStage.app`.
/// Deploys co-located `{notify-stage.sh, StageHelper}` into the stable bin directory using same-volume
/// atomic replacement with raw backups and rollback, inspects optional approved `model-pets/`, and
/// safely migrates legacy `KeepAlive=true` LaunchAgents toward app-managed `SMAppService` login items.
public final class ResourceInstaller {
    private static let maxNotifyScriptBytes: Int = 256 * 1024 // 256 KiB
    private static let maxStageHelperBytes: Int = 64 * 1024 * 1024 // 64 MiB
    private static let maxPlistBytes: Int = 64 * 1024 // 64 KiB
    private static let maxManifestBytes: Int = 256 * 1024 // 256 KiB
    private static let maxFlockEINTRRetries: Int = 1024
    private static let metadataSchemaVersion: Int = 1

    public let config: ResourceInstallerConfig
    private let launchAgentManager: LaunchAgentManaging
    private let loginItemManager: LoginItemManaging
    private let volumeIDProvider: (Int32) -> dev_t?
    private let postStageHook: ((String) throws -> Void)?
    private let nowMs: () -> Int64
    private let queue = DispatchQueue(label: "com.local.orca-pet-stage.resource-installer")

    public init(
        config: ResourceInstallerConfig,
        launchAgentManager: LaunchAgentManaging? = nil,
        loginItemManager: LoginItemManaging? = nil,
        volumeIDProvider: ((Int32) -> dev_t?)? = nil,
        postStageHook: ((String) throws -> Void)? = nil,
        nowMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) }
    ) {
        self.config = config
        if let launchAgentManager {
            self.launchAgentManager = launchAgentManager
        } else if config.allowSystemLaunchd && !config.isolatedMode {
            self.launchAgentManager = SystemLaunchAgentManager()
        } else {
            self.launchAgentManager = DisabledLaunchAgentManager()
        }

        if let loginItemManager {
            self.loginItemManager = loginItemManager
        } else if config.allowSMAppService && !config.isolatedMode {
            self.loginItemManager = SystemSMAppServiceManager()
        } else {
            self.loginItemManager = DisabledLoginItemManager()
        }

        self.volumeIDProvider = volumeIDProvider ?? Self.defaultDeviceID(forFD:)
        self.postStageHook = postStageHook
        self.nowMs = nowMs
    }

    // MARK: - Public API

    /// Runs idempotent first-launch resource deployment and optional legacy LaunchAgent migration.
    /// Development runs outside a packaged `.app` bundle (no bundled helper) return `.skippedNoBundledHelper`.
    public func ensureResourcesAndReport(
        migrateLegacyAgent: Bool = true,
        enableLoginItem: Bool? = nil
    ) throws -> ResourceDeploymentResult {
        try queue.sync {
            try validateIsolationConstraints()

            let modelPetsReport = inspectBundledModelPets()
            var warnings = modelPetsReport.warnings
            let appVersion = readAppVersion()
            let bundleId = readBundleIdentifier()

            let srcNotify = config.bundledNotifyScriptURL
            let srcHelper = config.bundledStageHelperURL
            let notifyExists = fileExistsWithoutFollowing(at: srcNotify)
            let helperExists = fileExistsWithoutFollowing(at: srcHelper)

            let notifyDisplay = PathRedactor.redact(config.notifyScriptDestinationURL.path)
            let helperDisplay = PathRedactor.redact(config.stageHelperDestinationURL.path)

            if !notifyExists && !helperExists {
                warnings.append("Bundled helper resources are absent; skipping stable helper deployment (expected for unbundled dev builds).")
                let migration = migrateLegacyAgent
                    ? try migrateLegacyKeepAliveAgentLocked(enableLoginItem: enableLoginItem, appVersion: appVersion)
                    : nil
                return ResourceDeploymentResult(
                    outcome: .skippedNoBundledHelper,
                    notifyScriptDisplayPath: notifyDisplay,
                    stageHelperDisplayPath: helperDisplay,
                    appVersion: appVersion,
                    backupDisplayPath: nil,
                    modelPets: modelPetsReport,
                    legacyAgentMigration: migration,
                    warnings: warnings
                )
            }

            guard notifyExists else {
                throw ResourceInstallerError.missingBundledResource(displayPath: PathRedactor.redact(srcNotify.path))
            }
            guard helperExists else {
                throw ResourceInstallerError.missingBundledResource(displayPath: PathRedactor.redact(srcHelper.path))
            }

            let notifyBytes = try readValidatedSourceFile(
                at: srcNotify,
                maxBytes: Self.maxNotifyScriptBytes,
                expectMachO: false
            )
            let helperBytes = try readValidatedSourceFile(
                at: srcHelper,
                maxBytes: Self.maxStageHelperBytes,
                expectMachO: config.requireMachOHelper
            )

            let notifySHA = Self.sha256Hex(notifyBytes)
            let helperSHA = Self.sha256Hex(helperBytes)

            // Validate & create target directory tree safely (O_NOFOLLOW per component, 0700).
            let binDirFD = try ensureSafeDirectoryFD(at: config.binDirectoryURL, mode: 0o700)
            defer { close(binDirFD) }

            try acquireExclusiveLock(fd: binDirFD, displayPath: PathRedactor.redact(config.binDirectoryURL.path))
            defer { _ = flock(binDirFD, LOCK_UN) }

            let existingNotify = try readExistingDestination(dirFD: binDirFD, name: "notify-stage.sh", maxBytes: Self.maxNotifyScriptBytes, baseURL: config.binDirectoryURL)
            let existingHelper = try readExistingDestination(dirFD: binDirFD, name: "StageHelper", maxBytes: Self.maxStageHelperBytes, baseURL: config.binDirectoryURL)

            let existingMeta = readDeploymentMetadataIfPresent()
            let notifyCurrent = existingNotify.map { $0.sha256 == notifySHA && ($0.mode & 0o777) == 0o755 } ?? false
            let helperCurrent = existingHelper.map { $0.sha256 == helperSHA && ($0.mode & 0o777) == 0o755 } ?? false

            if notifyCurrent && helperCurrent && existingMeta?.appVersion == appVersion {
                let migration = migrateLegacyAgent
                    ? try migrateLegacyKeepAliveAgentLocked(enableLoginItem: enableLoginItem, appVersion: appVersion)
                    : nil
                if let migration, migration.outcome == .migratedKeepAliveDisabled || migration.outcome == .migratedToSMAppService {
                    try writeDeploymentMetadata(
                        appVersion: appVersion,
                        bundleId: bundleId,
                        notifySHA: notifySHA,
                        helperSHA: helperSHA,
                        modelPets: modelPetsReport,
                        legacyMigrated: true
                    )
                }
                return ResourceDeploymentResult(
                    outcome: .upToDate,
                    notifyScriptDisplayPath: notifyDisplay,
                    stageHelperDisplayPath: helperDisplay,
                    appVersion: appVersion,
                    backupDisplayPath: nil,
                    modelPets: modelPetsReport,
                    legacyAgentMigration: migration,
                    warnings: warnings
                )
            }

            let isUpgrade = (existingNotify != nil || existingHelper != nil)
            var backupURL: URL?
            if isUpgrade {
                backupURL = try createHelperBackup(
                    notify: existingNotify,
                    helper: existingHelper,
                    previousVersion: existingMeta?.appVersion
                )
            }

            var replaced: [ReplacedArtifact] = []
            do {
                let notifyArtifact = try atomicStageAndReplace(
                    dirFD: binDirFD,
                    targetName: "notify-stage.sh",
                    bytes: notifyBytes,
                    sha256: notifySHA,
                    mode: 0o755,
                    previous: existingNotify
                )
                replaced.append(notifyArtifact)
                if let postStageHook {
                    try postStageHook("notify-stage.sh")
                }

                let helperArtifact = try atomicStageAndReplace(
                    dirFD: binDirFD,
                    targetName: "StageHelper",
                    bytes: helperBytes,
                    sha256: helperSHA,
                    mode: 0o755,
                    previous: existingHelper
                )
                replaced.append(helperArtifact)
                if let postStageHook {
                    try postStageHook("StageHelper")
                }

                if fsync(binDirFD) != 0 {
                    throw ResourceInstallerError.ioFailure(operation: "fsync_bin_dir", errnoCode: errno)
                }

                let migration = migrateLegacyAgent
                    ? try migrateLegacyKeepAliveAgentLocked(enableLoginItem: enableLoginItem, appVersion: appVersion)
                    : nil

                let didMigrate = migration.map {
                    $0.outcome == .migratedKeepAliveDisabled
                        || $0.outcome == .migratedToSMAppService
                        || $0.outcome == .pendingSMAppServiceApproval
                } ?? (existingMeta?.legacyKeepAliveMigrated ?? false)

                try writeDeploymentMetadata(
                    appVersion: appVersion,
                    bundleId: bundleId,
                    notifySHA: notifySHA,
                    helperSHA: helperSHA,
                    modelPets: modelPetsReport,
                    legacyMigrated: didMigrate
                )

                return ResourceDeploymentResult(
                    outcome: isUpgrade ? .upgraded : .installed,
                    notifyScriptDisplayPath: notifyDisplay,
                    stageHelperDisplayPath: helperDisplay,
                    appVersion: appVersion,
                    backupDisplayPath: backupURL.map { PathRedactor.redact($0.path) },
                    modelPets: modelPetsReport,
                    legacyAgentMigration: migration,
                    warnings: warnings
                )
            } catch {
                let rollbackErrors = rollbackArtifacts(dirFD: binDirFD, replaced: replaced)
                if !rollbackErrors.isEmpty {
                    let backupHint = backupURL.map { PathRedactor.redact($0.path) } ?? "none"
                    throw ResourceInstallerError.rollbackFailed(
                        detail: "Primary error: \(error). Rollback errors: \(rollbackErrors.joined(separator: "; ")). Backup: \(backupHint)"
                    )
                }
                throw error
            }
        }
    }

    /// Explicitly migrates a legacy `KeepAlive=true` LaunchAgent plist:
    /// 1. Saves an exact raw-bytes `0600` backup before touching anything.
    /// 2. Verifies ownership so unrelated plists are never altered.
    /// 3. Attempts optional `SMAppService` handoff if requested and enabled.
    /// 4. Disables `KeepAlive` so quitting the app never triggers an automatic restart,
    ///    and avoids killing the currently running process via self-`bootout`.
    public func migrateLegacyKeepAliveAgent(enableLoginItem: Bool? = nil) throws -> LegacyAgentMigrationResult {
        try queue.sync {
            try validateIsolationConstraints()
            return try migrateLegacyKeepAliveAgentLocked(enableLoginItem: enableLoginItem, appVersion: readAppVersion())
        }
    }

    /// Restores an exact raw-bytes LaunchAgent backup file (e.g. rollback on user request).
    public func restoreLegacyAgentBackup(from backupURL: URL) throws {
        try queue.sync {
            try validateIsolationConstraints()
            let raw = try readValidatedSourceFile(
                at: backupURL,
                maxBytes: Self.maxPlistBytes,
                expectMachO: false,
                allowedOwners: [getuid()]
            )
            let dirFD = try ensureSafeDirectoryFD(at: config.launchAgentsDirectoryURL, mode: 0o700)
            defer { close(dirFD) }
            try acquireExclusiveLock(fd: dirFD, displayPath: PathRedactor.redact(config.launchAgentsDirectoryURL.path))
            defer { _ = flock(dirFD, LOCK_UN) }

            let name = config.legacyPlistURL.lastPathComponent
            let existing = try readExistingDestination(dirFD: dirFD, name: name, maxBytes: Self.maxPlistBytes, baseURL: config.launchAgentsDirectoryURL)
            _ = try atomicStageAndReplace(
                dirFD: dirFD,
                targetName: name,
                bytes: raw,
                sha256: Self.sha256Hex(raw),
                mode: 0o600,
                previous: existing
            )
            if fsync(dirFD) != 0 {
                throw ResourceInstallerError.ioFailure(operation: "fsync_plist_dir", errnoCode: errno)
            }
        }
    }

    /// Read-only inspection of the bundled optional `Contents/Resources/model-pets/` directory.
    /// Never enforces a fixed 7-pack list and never fails when the directory is absent.
    public func inspectBundledModelPets() -> BundledModelPetsReport {
        let dirURL = config.bundledModelPetsURL
        var st = stat()
        if lstat(dirURL.path, &st) != 0 {
            return BundledModelPetsReport(present: false, approvedAssetIds: [], warnings: [])
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            return BundledModelPetsReport(
                present: true,
                approvedAssetIds: [],
                warnings: ["Bundled model-pets directory is a symlink and was ignored."]
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return BundledModelPetsReport(
                present: true,
                approvedAssetIds: [],
                warnings: ["Bundled model-pets entry is not a directory and was ignored."]
            )
        }

        let dirFD = open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            return BundledModelPetsReport(
                present: true,
                approvedAssetIds: [],
                warnings: ["Bundled model-pets directory could not be opened safely."]
            )
        }
        defer { close(dirFD) }

        let manifestURL = dirURL.appendingPathComponent("manifest.json")
        guard fileExistsWithoutFollowing(at: manifestURL) else {
            return BundledModelPetsReport(
                present: true,
                approvedAssetIds: [],
                warnings: ["Bundled model-pets manifest.json is missing; refusing unreviewed assets."]
            )
        }

        do {
            let data = try readValidatedFileInDir(
                dirFD: dirFD,
                name: "manifest.json",
                displayPath: PathRedactor.redact(manifestURL.path),
                maxBytes: Self.maxManifestBytes,
                allowedOwners: config.allowedSourceOwnerUIDs
            )
            let obj = try JSONSerialization.jsonObject(with: data, options: [])
            guard let root = obj as? [String: Any],
                  let schemaVersion = root["schemaVersion"] as? Int, schemaVersion == 1,
                  let assets = root["assets"] as? [[String: Any]] else {
                return BundledModelPetsReport(
                    present: true,
                    approvedAssetIds: [],
                    warnings: ["Bundled model-pets manifest.json schema is invalid."]
                )
            }

            var approved: [String] = []
            var warnings: [String] = []
            var seen: Set<String> = []
            for entry in assets {
                guard let id = entry["id"] as? String,
                      Self.isValidAssetID(id),
                      !seen.contains(id) else {
                    warnings.append("Skipped invalid or duplicate model-pets manifest entry.")
                    continue
                }
                let reviewStatus = entry["reviewStatus"] as? String
                let distribution = entry["distribution"] as? String
                let retracted = (entry["retracted"] as? Bool) ?? true
                guard reviewStatus == "approved", distribution == "public", !retracted else {
                    warnings.append("Skipped unapproved, private, or retracted model-pet entry '\(id)'.")
                    continue
                }
                let assetDirFD = openat(dirFD, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard assetDirFD >= 0 else {
                    warnings.append("Skipped missing or unsafe model-pet directory '\(id)'.")
                    continue
                }
                defer { close(assetDirFD) }
                let petJSONData: Data
                do {
                    petJSONData = try readValidatedFileInDir(
                        dirFD: assetDirFD,
                        name: "pet.json",
                        displayPath: PathRedactor.redact(dirURL.appendingPathComponent("\(id)/pet.json").path),
                        maxBytes: Self.maxManifestBytes,
                        allowedOwners: config.allowedSourceOwnerUIDs
                    )
                } catch {
                    warnings.append("Skipped model-pet entry '\(id)': missing or invalid pet.json.")
                    continue
                }
                guard let petObj = try? JSONSerialization.jsonObject(with: petJSONData, options: []) as? [String: Any],
                      (petObj["id"] as? String) == id,
                      (petObj["spritesheetPath"] as? String) == "spritesheet.webp" else {
                    warnings.append("Skipped model-pet entry '\(id)': pet.json must match id and require spritesheet.webp.")
                    continue
                }
                let sheetFD = openat(assetDirFD, "spritesheet.webp", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard sheetFD >= 0 else {
                    warnings.append("Skipped model-pet entry '\(id)': missing or symlinked spritesheet.webp.")
                    continue
                }
                var sheetStat = stat()
                let sheetValid = fstat(sheetFD, &sheetStat) == 0
                    && (sheetStat.st_mode & S_IFMT) == S_IFREG
                    && sheetStat.st_nlink == 1
                    && config.allowedSourceOwnerUIDs.contains(sheetStat.st_uid)
                    && (sheetStat.st_mode & 0o022) == 0
                    && sheetStat.st_size > 0
                close(sheetFD)
                guard sheetValid else {
                    warnings.append("Skipped model-pet entry '\(id)': spritesheet.webp failed file validation.")
                    continue
                }
                seen.insert(id)
                approved.append(id)
            }
            return BundledModelPetsReport(present: true, approvedAssetIds: approved.sorted(), warnings: warnings)
        } catch {
            return BundledModelPetsReport(
                present: true,
                approvedAssetIds: [],
                warnings: ["Failed to inspect bundled model-pets manifest: \(error)"]
            )
        }
    }

    /// Verifies deployed co-located `{notify-stage.sh, StageHelper}` integrity for diagnostics.
    public func verifyCoLocatedHelperHealth() -> HelperHealthReport {
        var issues: [String] = []
        let notifyDisplay = PathRedactor.redact(config.notifyScriptDestinationURL.path)
        let helperDisplay = PathRedactor.redact(config.stageHelperDestinationURL.path)

        let dirFD = open(config.binDirectoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            return HelperHealthReport(
                ok: false,
                notifyScriptDisplayPath: notifyDisplay,
                stageHelperDisplayPath: helperDisplay,
                issues: ["Stable bin directory is missing or unsafe: \(PathRedactor.redact(config.binDirectoryURL.path))"]
            )
        }
        defer { close(dirFD) }

        var dirStat = stat()
        if fstat(dirFD, &dirStat) != 0 || dirStat.st_uid != getuid() || (dirStat.st_mode & 0o022) != 0 {
            issues.append("Stable bin directory ownership or permissions are unsafe.")
        }

        for (name, maxBytes, needMachO) in [
            ("notify-stage.sh", Self.maxNotifyScriptBytes, false),
            ("StageHelper", Self.maxStageHelperBytes, config.requireMachOHelper)
        ] {
            let display = PathRedactor.redact(config.binDirectoryURL.appendingPathComponent(name).path)
            let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 {
                issues.append("Missing or symlinked helper file: \(display)")
                continue
            }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0 else {
                issues.append("Failed to stat \(display)")
                continue
            }
            if (st.st_mode & S_IFMT) != S_IFREG {
                issues.append("Helper is not a regular file: \(display)")
            } else if st.st_nlink != 1 {
                issues.append("Helper has unexpected hardlinks (\(st.st_nlink)): \(display)")
            } else if st.st_uid != getuid() {
                issues.append("Helper owner UID mismatch: \(display)")
            } else if (st.st_mode & 0o022) != 0 {
                issues.append("Helper is group/world writable: \(display)")
            } else if (st.st_mode & 0o100) == 0 {
                issues.append("Helper is not owner executable: \(display)")
            } else if st.st_size <= 0 || st.st_size > Int64(maxBytes) {
                issues.append("Helper file size out of range: \(display)")
            } else if needMachO {
                var magicBytes = Data(count: 4)
                let readCount = magicBytes.withUnsafeMutableBytes { buf in
                    guard let base = buf.baseAddress else { return -1 }
                    return read(fd, base, 4)
                }
                if readCount != 4 || !Self.isMachOHeader(magicBytes) {
                    issues.append("StageHelper is not a valid Mach-O binary: \(display)")
                }
            }
        }

        return HelperHealthReport(
            ok: issues.isEmpty,
            notifyScriptDisplayPath: notifyDisplay,
            stageHelperDisplayPath: helperDisplay,
            issues: issues
        )
    }

    // MARK: - Internal Migration

    private func migrateLegacyKeepAliveAgentLocked(
        enableLoginItem: Bool?,
        appVersion: String
    ) throws -> LegacyAgentMigrationResult {
        let plistURL = config.legacyPlistURL
        let plistDisplay = PathRedactor.redact(plistURL.path)

        var lstatBuf = stat()
        if lstat(plistURL.path, &lstatBuf) != 0 {
            if errno == ENOENT {
                return LegacyAgentMigrationResult(
                    outcome: .notFound,
                    hadKeepAlive: false,
                    backupURL: nil,
                    backupDisplayPath: nil,
                    loginItemStatus: nil,
                    pendingBootoutOnExit: false,
                    warning: nil
                )
            }
            throw ResourceInstallerError.ioFailure(operation: "lstat_legacy_plist", errnoCode: errno)
        }

        if (lstatBuf.st_mode & S_IFMT) == S_IFLNK {
            throw ResourceInstallerError.symlinkRejected(displayPath: plistDisplay)
        }

        let dirFD = try ensureSafeDirectoryFD(at: config.launchAgentsDirectoryURL, mode: 0o700, createIfMissing: false)
        defer { close(dirFD) }
        try acquireExclusiveLock(fd: dirFD, displayPath: PathRedactor.redact(config.launchAgentsDirectoryURL.path))
        defer { _ = flock(dirFD, LOCK_UN) }

        guard let existing = try readExistingDestination(
            dirFD: dirFD,
            name: plistURL.lastPathComponent,
            maxBytes: Self.maxPlistBytes,
            baseURL: config.launchAgentsDirectoryURL
        ) else {
            return LegacyAgentMigrationResult(
                outcome: .notFound,
                hadKeepAlive: false,
                backupURL: nil,
                backupDisplayPath: nil,
                loginItemStatus: nil,
                pendingBootoutOnExit: false,
                warning: nil
            )
        }

        let plistObj: Any
        do {
            plistObj = try PropertyListSerialization.propertyList(from: existing.bytes, options: [], format: nil)
        } catch {
            throw ResourceInstallerError.legacyAgentUnowned(displayPath: plistDisplay)
        }
        guard var dict = plistObj as? [String: Any],
              (dict["Label"] as? String) == config.legacyPlistLabel,
              let programArgs = dict["ProgramArguments"] as? [String],
              let firstArg = programArgs.first,
              Self.isOwnedProgramPath(firstArg) else {
            return LegacyAgentMigrationResult(
                outcome: .skippedUnowned,
                hadKeepAlive: false,
                backupURL: nil,
                backupDisplayPath: nil,
                loginItemStatus: nil,
                pendingBootoutOnExit: false,
                warning: "Existing plist does not match OrcaPetStage; left untouched."
            )
        }

        let hadKeepAlive: Bool
        if let boolVal = dict["KeepAlive"] as? Bool {
            hadKeepAlive = boolVal
        } else if let dictVal = dict["KeepAlive"] as? [String: Any] {
            hadKeepAlive = !dictVal.isEmpty
        } else {
            hadKeepAlive = false
        }

        let wantLoginItem = enableLoginItem ?? false
        if !hadKeepAlive && !wantLoginItem {
            return LegacyAgentMigrationResult(
                outcome: .alreadyNonKeepAlive,
                hadKeepAlive: false,
                backupURL: nil,
                backupDisplayPath: nil,
                loginItemStatus: loginItemManager.status,
                pendingBootoutOnExit: false,
                warning: nil
            )
        }

        // Always save an exact raw-bytes 0600 backup before altering the legacy LaunchAgent plist.
        let backupURL = try createLegacyPlistBackup(rawBytes: existing.bytes, appVersion: appVersion, hadKeepAlive: hadKeepAlive)
        let backupDisplay = PathRedactor.redact(backupURL.path)

        var loginStatus: LegacyMigrationLoginStatus?
        var outcome: LegacyAgentMigrationOutcome = .migratedKeepAliveDisabled
        var warning: String?

        if wantLoginItem {
            do {
                try loginItemManager.register()
                let st = loginItemManager.status
                loginStatus = st
                if st == .enabled {
                    dict["RunAtLoad"] = false
                    outcome = .migratedToSMAppService
                } else if st == .requiresApproval {
                    dict["RunAtLoad"] = false
                    outcome = .pendingSMAppServiceApproval
                    warning = "Login item requires user approval in System Settings -> General -> Login Items."
                } else {
                    warning = "SMAppService returned status '\(st.rawValue)'; kept legacy RunAtLoad while disabling KeepAlive."
                }
            } catch {
                // Preserve the original plist untouched so we never silently break login launch on failure.
                return LegacyAgentMigrationResult(
                    outcome: .failedPreservedOriginal,
                    hadKeepAlive: hadKeepAlive,
                    backupURL: backupURL,
                    backupDisplayPath: backupDisplay,
                    loginItemStatus: loginItemManager.status,
                    pendingBootoutOnExit: false,
                    warning: "SMAppService registration failed; original LaunchAgent plist preserved: \(error)"
                )
            }
        }

        // Always disable KeepAlive so quitting never restarts the app unexpectedly.
        dict["KeepAlive"] = false

        let serialized: Data
        do {
            serialized = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        } catch {
            throw ResourceInstallerError.ioFailure(operation: "serialize_plist", errnoCode: EINVAL)
        }

        _ = try atomicStageAndReplace(
            dirFD: dirFD,
            targetName: plistURL.lastPathComponent,
            bytes: serialized,
            sha256: Self.sha256Hex(serialized),
            mode: 0o600,
            previous: existing
        )
        if fsync(dirFD) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fsync_plist_dir", errnoCode: errno)
        }

        // Defer `launchctl bootout` when this process is managed by the same label to avoid self-SIGTERM.
        let runningUnderThisLabel = launchAgentManager.isLoaded(label: config.legacyPlistLabel)
            && (ProcessInfo.processInfo.environment["LAUNCH_JOB_LABEL"] == config.legacyPlistLabel || getppid() == 1)

        var pendingBootout = false
        if runningUnderThisLabel {
            pendingBootout = true
        } else if outcome == .migratedToSMAppService && launchAgentManager.isLoaded(label: config.legacyPlistLabel) {
            do {
                try launchAgentManager.bootout(label: config.legacyPlistLabel, plistURL: plistURL)
            } catch {
                pendingBootout = true
                warning = "LaunchAgent bootout deferred: \(error)"
            }
        }

        return LegacyAgentMigrationResult(
            outcome: outcome,
            hadKeepAlive: hadKeepAlive,
            backupURL: backupURL,
            backupDisplayPath: backupDisplay,
            loginItemStatus: loginStatus ?? loginItemManager.status,
            pendingBootoutOnExit: pendingBootout,
            warning: warning
        )
    }

    // MARK: - Isolation & Filesystem Security Helpers

    private func validateIsolationConstraints() throws {
        if config.isolatedMode {
            if config.port == StageProtocol.defaultPort {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not use live port \(StageProtocol.defaultPort).")
            }
            if config.allowSystemLaunchd {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not enable system launchd.")
            }
            if config.allowSMAppService {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not enable SMAppService.")
            }
            if config.legacyPlistLabel == ResourceInstallerConfig.defaultLegacyPlistLabel {
                throw ResourceInstallerError.isolationViolation("Isolated mode must not use live LaunchAgent label.")
            }
        }
    }

    private static func normalizeSystemRootPrefix(_ path: String) -> String {
        if path == "/var" { return "/private/var" }
        if path.hasPrefix("/var/") { return "/private" + path }
        if path == "/tmp" { return "/private/tmp" }
        if path.hasPrefix("/tmp/") { return "/private" + path }
        return path
    }

    private func ensureSafeDirectoryFD(at dirURL: URL, mode: mode_t, createIfMissing: Bool = true) throws -> Int32 {
        let standardized = Self.normalizeSystemRootPrefix(dirURL.standardizedFileURL.path)
        guard standardized.hasPrefix("/") else {
            throw ResourceInstallerError.invalidResourcePath(displayPath: PathRedactor.redact(standardized), reason: "Path must be absolute.")
        }
        let components = standardized.split(separator: "/").map(String.init)
        var currentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw ResourceInstallerError.ioFailure(operation: "open_root", errnoCode: errno)
        }

        let uid = getuid()
        var currentPath = ""
        for comp in components {
            currentPath += "/" + comp
            var nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 && errno == ENOENT && createIfMissing {
                if mkdirat(currentFD, comp, mode) != 0 && errno != EEXIST {
                    let code = errno
                    close(currentFD)
                    throw ResourceInstallerError.ioFailure(operation: "mkdirat", errnoCode: code)
                }
                nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 {
                let code = errno
                close(currentFD)
                if code == ELOOP || code == ENOTDIR {
                    var st = stat()
                    if lstat(currentPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                        throw ResourceInstallerError.symlinkRejected(displayPath: PathRedactor.redact(currentPath))
                    }
                    throw ResourceInstallerError.notDirectory(displayPath: PathRedactor.redact(currentPath))
                }
                throw ResourceInstallerError.ioFailure(operation: "openat_dir", errnoCode: code)
            }
            var compStat = stat()
            if fstat(nextFD, &compStat) == 0 && compStat.st_uid == uid {
                let compPerms = compStat.st_mode & 0o777
                if (compPerms & 0o022) != 0 {
                    close(nextFD)
                    close(currentFD)
                    throw ResourceInstallerError.insecurePermissions(displayPath: PathRedactor.redact(currentPath), mode: UInt16(compPerms))
                }
            }
            close(currentFD)
            currentFD = nextFD
        }

        var st = stat()
        guard fstat(currentFD, &st) == 0 else {
            let code = errno
            close(currentFD)
            throw ResourceInstallerError.ioFailure(operation: "fstat_dir", errnoCode: code)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            close(currentFD)
            throw ResourceInstallerError.notDirectory(displayPath: PathRedactor.redact(standardized))
        }
        guard st.st_uid == uid else {
            close(currentFD)
            throw ResourceInstallerError.ownershipMismatch(displayPath: PathRedactor.redact(standardized), ownerUID: st.st_uid, expectedUID: uid)
        }
        let perms = st.st_mode & 0o777
        guard (perms & 0o022) == 0 else {
            close(currentFD)
            throw ResourceInstallerError.insecurePermissions(displayPath: PathRedactor.redact(standardized), mode: UInt16(perms))
        }
        return currentFD
    }

    private func acquireExclusiveLock(fd: Int32, displayPath: String) throws {
        var retries = 0
        while true {
            if flock(fd, LOCK_EX) == 0 {
                return
            }
            if errno == EINTR && retries < Self.maxFlockEINTRRetries {
                retries += 1
                continue
            }
            throw ResourceInstallerError.lockFailed(displayPath: displayPath, errnoCode: errno)
        }
    }

    private func readValidatedSourceFile(
        at url: URL,
        maxBytes: Int,
        expectMachO: Bool,
        allowedOwners: Set<uid_t>? = nil
    ) throws -> Data {
        let display = PathRedactor.redact(url.path)
        let allowed = allowedOwners ?? config.allowedSourceOwnerUIDs
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ELOOP {
                throw ResourceInstallerError.symlinkRejected(displayPath: display)
            }
            if code == ENOENT {
                throw ResourceInstallerError.missingBundledResource(displayPath: display)
            }
            throw ResourceInstallerError.ioFailure(operation: "open_source", errnoCode: code)
        }
        defer { close(fd) }
        return try readValidatedFD(fd: fd, displayPath: display, maxBytes: maxBytes, expectMachO: expectMachO, allowedOwners: allowed)
    }

    private func readValidatedFileInDir(
        dirFD: Int32,
        name: String,
        displayPath: String,
        maxBytes: Int,
        allowedOwners: Set<uid_t>
    ) throws -> Data {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ELOOP {
                throw ResourceInstallerError.symlinkRejected(displayPath: displayPath)
            }
            throw ResourceInstallerError.ioFailure(operation: "openat_read", errnoCode: code)
        }
        defer { close(fd) }
        return try readValidatedFD(fd: fd, displayPath: displayPath, maxBytes: maxBytes, expectMachO: false, allowedOwners: allowedOwners)
    }

    private func readValidatedFD(
        fd: Int32,
        displayPath: String,
        maxBytes: Int,
        expectMachO: Bool,
        allowedOwners: Set<uid_t>
    ) throws -> Data {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ResourceInstallerError.ioFailure(operation: "fstat_source", errnoCode: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ResourceInstallerError.notRegularFile(displayPath: displayPath)
        }
        guard st.st_nlink == 1 else {
            throw ResourceInstallerError.hardlinkRejected(displayPath: displayPath, linkCount: Int(st.st_nlink))
        }
        guard allowedOwners.contains(st.st_uid) else {
            throw ResourceInstallerError.ownershipMismatch(displayPath: displayPath, ownerUID: st.st_uid, expectedUID: getuid())
        }
        let perms = st.st_mode & 0o777
        guard (perms & 0o022) == 0 else {
            throw ResourceInstallerError.insecurePermissions(displayPath: displayPath, mode: UInt16(perms))
        }
        guard st.st_size > 0 else {
            throw ResourceInstallerError.invalidResourcePath(displayPath: displayPath, reason: "File is empty.")
        }
        guard st.st_size <= Int64(maxBytes) else {
            throw ResourceInstallerError.fileTooLarge(displayPath: displayPath, size: st.st_size, maxBytes: maxBytes)
        }

        let data = try readAllBytes(fd: fd, limit: maxBytes)
        if expectMachO && !Self.isMachOHeader(data) {
            throw ResourceInstallerError.invalidBinaryFormat(displayPath: displayPath, detail: "Expected Mach-O or universal binary header.")
        }
        return data
    }

    private func readExistingDestination(
        dirFD: Int32,
        name: String,
        maxBytes: Int,
        baseURL: URL
    ) throws -> FileSnapshot? {
        let display = PathRedactor.redact(baseURL.appendingPathComponent(name).path)
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT {
                return nil
            }
            if code == ELOOP {
                throw ResourceInstallerError.symlinkRejected(displayPath: display)
            }
            throw ResourceInstallerError.ioFailure(operation: "openat_existing", errnoCode: code)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ResourceInstallerError.ioFailure(operation: "fstat_existing", errnoCode: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ResourceInstallerError.notRegularFile(displayPath: display)
        }
        guard st.st_nlink == 1 else {
            throw ResourceInstallerError.hardlinkRejected(displayPath: display, linkCount: Int(st.st_nlink))
        }
        guard st.st_uid == getuid() else {
            throw ResourceInstallerError.ownershipMismatch(displayPath: display, ownerUID: st.st_uid, expectedUID: getuid())
        }
        let perms = st.st_mode & 0o777
        guard (perms & 0o022) == 0 else {
            throw ResourceInstallerError.insecurePermissions(displayPath: display, mode: UInt16(perms))
        }
        guard st.st_size <= Int64(maxBytes) else {
            throw ResourceInstallerError.fileTooLarge(displayPath: display, size: st.st_size, maxBytes: maxBytes)
        }

        let bytes = try readAllBytes(fd: fd, limit: maxBytes)
        return FileSnapshot(
            dev: st.st_dev,
            ino: st.st_ino,
            mode: perms,
            bytes: bytes,
            sha256: Self.sha256Hex(bytes)
        )
    }

    private func atomicStageAndReplace(
        dirFD: Int32,
        targetName: String,
        bytes: Data,
        sha256: String,
        mode: mode_t,
        previous: FileSnapshot?
    ) throws -> ReplacedArtifact {
        guard let dirDev = volumeIDProvider(dirFD) else {
            throw ResourceInstallerError.ioFailure(operation: "fstat_target_dir", errnoCode: errno)
        }

        let tempName = ".tmp-\(targetName)-\(UUID().uuidString)"
        let tempFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tempFD >= 0 else {
            throw ResourceInstallerError.ioFailure(operation: "openat_temp", errnoCode: errno)
        }

        var cleanupTemp = true
        defer {
            close(tempFD)
            if cleanupTemp {
                _ = unlinkat(dirFD, tempName, 0)
            }
        }

        guard let tempDev = volumeIDProvider(tempFD) else {
            throw ResourceInstallerError.ioFailure(operation: "fstat_temp", errnoCode: errno)
        }
        guard tempDev == dirDev else {
            throw ResourceInstallerError.crossVolumeUnsupported(sourceDevice: UInt64(tempDev), targetDevice: UInt64(dirDev))
        }

        try writeAllBytes(bytes, to: tempFD)
        if fchmod(tempFD, mode) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fchmod_temp", errnoCode: errno)
        }
        if fsync(tempFD) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fsync_temp", errnoCode: errno)
        }

        var tempStat = stat()
        guard fstat(tempFD, &tempStat) == 0 else {
            throw ResourceInstallerError.ioFailure(operation: "fstat_temp_final", errnoCode: errno)
        }

        if renameat(dirFD, tempName, dirFD, targetName) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "renameat", errnoCode: errno)
        }
        cleanupTemp = false

        return ReplacedArtifact(
            name: targetName,
            previous: previous,
            writtenDev: tempStat.st_dev,
            writtenIno: tempStat.st_ino,
            writtenSHA256: sha256
        )
    }

    private func rollbackArtifacts(dirFD: Int32, replaced: [ReplacedArtifact]) -> [String] {
        var errors: [String] = []
        for item in replaced.reversed() {
            // Confirm current disk entry matches what we wrote so concurrent external changes are not clobbered.
            let checkFD = openat(dirFD, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if checkFD < 0 {
                errors.append("\(item.name): unable to inspect before rollback (errno \(errno))")
                continue
            }
            var st = stat()
            let statOK = fstat(checkFD, &st) == 0
            let currentBytes = try? readAllBytes(fd: checkFD, limit: Self.maxStageHelperBytes)
            close(checkFD)
            guard statOK,
                  st.st_dev == item.writtenDev,
                  st.st_ino == item.writtenIno,
                  let currentBytes,
                  Self.sha256Hex(currentBytes) == item.writtenSHA256 else {
                errors.append("\(item.name): skipped rollback due to concurrent external modification")
                continue
            }

            if let prev = item.previous {
                do {
                    _ = try atomicStageAndReplace(
                        dirFD: dirFD,
                        targetName: item.name,
                        bytes: prev.bytes,
                        sha256: prev.sha256,
                        mode: prev.mode,
                        previous: nil
                    )
                } catch {
                    errors.append("\(item.name): failed to restore previous bytes (\(error))")
                }
            } else {
                if unlinkat(dirFD, item.name, 0) != 0 && errno != ENOENT {
                    errors.append("\(item.name): failed to unlink newly installed file (errno \(errno))")
                }
            }
        }
        _ = fsync(dirFD)
        return errors
    }

    private func createHelperBackup(
        notify: FileSnapshot?,
        helper: FileSnapshot?,
        previousVersion: String?
    ) throws -> URL {
        let dirURL = config.backupDirectoryURL
            .appendingPathComponent("helpers-\(nowMs())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let dirFD = try ensureSafeDirectoryFD(at: dirURL, mode: 0o700)
        defer { close(dirFD) }

        var manifest: [String: Any] = [
            "schemaVersion": Self.metadataSchemaVersion,
            "createdAtMs": nowMs(),
            "previousAppVersion": previousVersion ?? NSNull()
        ]
        if let notify {
            try writePrivateInDir(dirFD: dirFD, name: "notify-stage.sh.bak", bytes: notify.bytes)
            manifest["notify-stage.sh"] = ["sha256": notify.sha256, "mode": String(format: "%04o", notify.mode)]
        }
        if let helper {
            try writePrivateInDir(dirFD: dirFD, name: "StageHelper.bak", bytes: helper.bytes)
            manifest["StageHelper"] = ["sha256": helper.sha256, "mode": String(format: "%04o", helper.mode)]
        }
        do {
            let metaBytes = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try writePrivateInDir(dirFD: dirFD, name: "backup-manifest.json", bytes: metaBytes)
            _ = fsync(dirFD)
            return dirURL
        } catch {
            throw ResourceInstallerError.backupFailed(detail: "\(error)")
        }
    }

    private func createLegacyPlistBackup(rawBytes: Data, appVersion: String, hadKeepAlive: Bool) throws -> URL {
        let dirFD = try ensureSafeDirectoryFD(at: config.backupDirectoryURL, mode: 0o700)
        defer { close(dirFD) }

        let baseName = "legacy-launchagent-\(nowMs())-\(UUID().uuidString.prefix(8))"
        let plistName = "\(baseName).plist"
        let metaName = "\(baseName).meta.json"
        let meta: [String: Any] = [
            "schemaVersion": Self.metadataSchemaVersion,
            "label": config.legacyPlistLabel,
            "hadKeepAlive": hadKeepAlive,
            "appVersion": appVersion,
            "sha256": Self.sha256Hex(rawBytes),
            "backedUpAtMs": nowMs()
        ]
        do {
            try writePrivateInDir(dirFD: dirFD, name: plistName, bytes: rawBytes)
            let metaBytes = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            try writePrivateInDir(dirFD: dirFD, name: metaName, bytes: metaBytes)
            _ = fsync(dirFD)
            return config.backupDirectoryURL.appendingPathComponent(plistName)
        } catch {
            throw ResourceInstallerError.backupFailed(detail: "\(error)")
        }
    }

    private func writePrivateInDir(dirFD: Int32, name: String, bytes: Data) throws {
        let fd = openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ResourceInstallerError.ioFailure(operation: "openat_backup", errnoCode: errno)
        }
        defer { close(fd) }
        try writeAllBytes(bytes, to: fd)
        if fchmod(fd, 0o600) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fchmod_backup", errnoCode: errno)
        }
        if fsync(fd) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fsync_backup", errnoCode: errno)
        }
    }

    private func readDeploymentMetadataIfPresent() -> ResourceDeploymentMetadata? {
        let metaDir = config.metadataFileURL.deletingLastPathComponent()
        guard let dirFD = try? ensureSafeDirectoryFD(at: metaDir, mode: 0o700, createIfMissing: false) else {
            return nil
        }
        defer { close(dirFD) }
        guard let snap = try? readExistingDestination(
            dirFD: dirFD,
            name: config.metadataFileURL.lastPathComponent,
            maxBytes: Self.maxManifestBytes,
            baseURL: metaDir
        ) else {
            return nil
        }
        return try? JSONDecoder().decode(ResourceDeploymentMetadata.self, from: snap.bytes)
    }

    private func writeDeploymentMetadata(
        appVersion: String,
        bundleId: String,
        notifySHA: String,
        helperSHA: String,
        modelPets: BundledModelPetsReport,
        legacyMigrated: Bool
    ) throws {
        let metaDir = config.metadataFileURL.deletingLastPathComponent()
        let dirFD = try ensureSafeDirectoryFD(at: metaDir, mode: 0o700)
        defer { close(dirFD) }
        let meta = ResourceDeploymentMetadata(
            schemaVersion: Self.metadataSchemaVersion,
            appVersion: appVersion,
            bundleIdentifier: bundleId,
            displayName: ResourceInstallerConfig.defaultDisplayName,
            notifyScriptSHA256: notifySHA,
            stageHelperSHA256: helperSHA,
            deployedAtMs: nowMs(),
            modelPetsCount: modelPets.count,
            modelPetsIds: modelPets.approvedAssetIds,
            legacyKeepAliveMigrated: legacyMigrated
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(meta)
        let name = config.metadataFileURL.lastPathComponent
        let prev = try readExistingDestination(dirFD: dirFD, name: name, maxBytes: Self.maxManifestBytes, baseURL: metaDir)
        _ = try atomicStageAndReplace(
            dirFD: dirFD,
            targetName: name,
            bytes: bytes,
            sha256: Self.sha256Hex(bytes),
            mode: 0o600,
            previous: prev
        )
        if fsync(dirFD) != 0 {
            throw ResourceInstallerError.ioFailure(operation: "fsync_metadata_dir", errnoCode: errno)
        }
    }

    private func readAllBytes(fd: Int32, limit: Int) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if n > 0 {
                if result.count + n > limit {
                    throw ResourceInstallerError.fileTooLarge(displayPath: "<fd>", size: Int64(result.count + n), maxBytes: limit)
                }
                result.append(buffer, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw ResourceInstallerError.ioFailure(operation: "read", errnoCode: errno)
            }
        }
        return result
    }

    private func writeAllBytes(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    throw ResourceInstallerError.ioFailure(operation: "write", errnoCode: errno)
                }
            }
        }
    }

    private func readAppVersion() -> String {
        let infoURL = config.sourceAppBundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? readValidatedSourceFile(at: infoURL, maxBytes: Self.maxPlistBytes, expectMachO: false),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let ver = plist["CFBundleShortVersionString"] as? String, !ver.isEmpty else {
            return "0.0.0"
        }
        return ver
    }

    private func readBundleIdentifier() -> String {
        let infoURL = config.sourceAppBundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? readValidatedSourceFile(at: infoURL, maxBytes: Self.maxPlistBytes, expectMachO: false),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let bid = plist["CFBundleIdentifier"] as? String, !bid.isEmpty else {
            return ResourceInstallerConfig.defaultLegacyPlistLabel
        }
        return bid
    }

    private func fileExistsWithoutFollowing(at url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private static func defaultDeviceID(forFD fd: Int32) -> dev_t? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return st.st_dev
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isMachOHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let magic = data.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        switch magic {
        case 0xFEEDFACE, 0xCEFAEDFE, // MH_MAGIC / MH_CIGAM (32-bit)
             0xFEEDFACF, 0xCFFAEDFE, // MH_MAGIC_64 / MH_CIGAM_64 (64-bit)
             0xCAFEBABE, 0xBEBAFECA, // FAT_MAGIC / FAT_CIGAM (universal)
             0xCAFEBABF, 0xBFBAFECA: // FAT_MAGIC_64 / FAT_CIGAM_64
            return true
        default:
            return false
        }
    }

    private static let reservedModelAssetIdentifiers: Set<String> = {
        var set = PetAssetLoader.reservedPreinstalledIdentifiers
        for harness in [HarnessID.orca, HarnessID.external] {
            for alias in HarnessIdNormalizer.aliases(for: harness) {
                set.insert(alias.lowercased())
            }
        }
        set.insert(BotRegistry.onboardingGuideProfileId.lowercased())
        set.formUnion(["__procedural__", "auto", "none", "null", "undefined", "__none__"])
        return set
    }()

    private static func isValidAssetID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        let lower = id.lowercased()
        guard !lower.hasPrefix("model:"),
              !lower.hasPrefix("preinstalled:"),
              !reservedModelAssetIdentifiers.contains(lower),
              !HarnessIdNormalizer.isHarnessOrAlias(lower) else {
            return false
        }
        guard let first = id.unicodeScalars.first,
              (first.value >= 97 && first.value <= 122) || (first.value >= 48 && first.value <= 57) else {
            return false
        }
        return id.unicodeScalars.allSatisfy { s in
            (s.value >= 97 && s.value <= 122)
                || (s.value >= 48 && s.value <= 57)
                || s == "_" || s == "-"
        }
    }

    private static func isOwnedProgramPath(_ path: String) -> Bool {
        path.hasSuffix("/OrcaPetStage.app/Contents/MacOS/OrcaPetStage")
            || path.hasSuffix("/OrcaPetStage")
    }
}
