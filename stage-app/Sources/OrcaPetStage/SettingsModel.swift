import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore
import ServiceManagement

// MARK: - Launch At Login Abstraction (macOS 13+ SMAppService)

public protocol LaunchAtLoginControlling: AnyObject {
    var currentState: LaunchAtLoginState { get }
    func setEnabled(_ enabled: Bool) -> (state: LaunchAtLoginState, errorMessage: String?)
}

/// Live macOS 13+ login-item controller backed by `SMAppService.mainApp`.
/// Never invoked by unit tests or offscreen preview renderers (inject a fake double instead).
public final class SMAppServiceLaunchAtLoginController: LaunchAtLoginControlling {
    private let isManagedByLaunchAgent: () -> Bool

    public init(isManagedByLaunchAgent: @escaping () -> Bool = { false }) {
        self.isManagedByLaunchAgent = isManagedByLaunchAgent
    }

    public var currentState: LaunchAtLoginState {
        if isManagedByLaunchAgent() {
            return .managedByLaunchAgent
        }
        return Self.mapStatus(SMAppService.mainApp.status)
    }

    public func setEnabled(_ enabled: Bool) -> (state: LaunchAtLoginState, errorMessage: String?) {
        if isManagedByLaunchAgent() {
            return (.managedByLaunchAgent, nil)
        }
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            let mapped = Self.mapStatus(SMAppService.mainApp.status)
            return (mapped, nil)
        } catch {
            return (Self.mapStatus(SMAppService.mainApp.status), error.localizedDescription)
        }
    }

    private static func mapStatus(_ status: SMAppService.Status) -> LaunchAtLoginState {
        switch status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .disabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .error
        }
    }
}

/// Safe inert double for offscreen rendering or tests that never touches system login items.
public final class NoOpLaunchAtLoginController: LaunchAtLoginControlling {
    public var currentState: LaunchAtLoginState

    public init(initialState: LaunchAtLoginState = .disabled) {
        self.currentState = initialState
    }

    public func setEnabled(_ enabled: Bool) -> (state: LaunchAtLoginState, errorMessage: String?) {
        guard currentState.canToggle else {
            return (.managedByLaunchAgent, nil)
        }
        currentState = enabled ? .enabled : .disabled
        return (currentState, nil)
    }
}

// MARK: - Runtime Native App Icon Provider (Never Bundles Third-Party Trademarks)

public final class WorkspaceHarnessAppLocator: HarnessAppLocating, @unchecked Sendable {
    public init() {}

    public func applicationURL(forBundleIdentifier bundleId: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
    }

    public func fileExists(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

public protocol HarnessAppIconProviding: AnyObject {
    func resolveDescriptor(for harness: HarnessID) -> HarnessAppIconResolution
    func nativeIcon(for harness: HarnessID, pointSize: CGFloat) -> NSImage?
}

/// Reads native `.app` icons dynamically from the user's Mac at runtime via `NSWorkspace.shared.icon(forFile:)`.
/// Returns copies so offscreen/concurrent rendering never mutates shared AppKit image instances.
public final class WorkspaceHarnessAppIconProvider: HarnessAppIconProviding {
    private let locator: HarnessAppLocating
    private let iconLoader: (String) -> NSImage
    private let lock = NSLock()
    private var descriptorCache: [HarnessID: HarnessAppIconResolution] = [:]
    private var imageCache: [String: NSImage] = [:]

    public init(
        locator: HarnessAppLocating = WorkspaceHarnessAppLocator(),
        iconLoader: @escaping (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) {
        self.locator = locator
        self.iconLoader = iconLoader
    }

    public func resolveDescriptor(for harness: HarnessID) -> HarnessAppIconResolution {
        lock.lock()
        if let cached = descriptorCache[harness] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = HarnessAppIconCatalog.resolve(for: harness, locator: locator)
        lock.lock()
        descriptorCache[harness] = resolved
        lock.unlock()
        return resolved
    }

    public func nativeIcon(for harness: HarnessID, pointSize: CGFloat = 40) -> NSImage? {
        guard case .nativeApp(let path, _) = resolveDescriptor(for: harness) else {
            return nil
        }
        let roundedSize = max(1, Int(pointSize.rounded()))
        let cacheKey = "\(path)|\(roundedSize)"
        lock.lock()
        if let cached = imageCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let raw = iconLoader(path)
        let copy = (raw.copy() as? NSImage) ?? raw
        copy.size = NSSize(width: CGFloat(roundedSize), height: CGFloat(roundedSize))
        copy.isTemplate = false

        lock.lock()
        imageCache[cacheKey] = copy
        lock.unlock()
        return copy
    }
}

/// Safe inert double for tests or offscreen rendering without querying `NSWorkspace`.
public final class NoOpHarnessAppIconProvider: HarnessAppIconProviding {
    private let descriptors: [HarnessID: HarnessAppIconResolution]
    private let images: [HarnessID: NSImage]

    public init(
        descriptors: [HarnessID: HarnessAppIconResolution] = [:],
        images: [HarnessID: NSImage] = [:]
    ) {
        self.descriptors = descriptors
        self.images = images
    }

    public func resolveDescriptor(for harness: HarnessID) -> HarnessAppIconResolution {
        descriptors[harness] ?? .fallbackSymbol(systemName: HarnessAppIconCatalog.spec(for: harness).fallbackSystemName)
    }

    public func nativeIcon(for harness: HarnessID, pointSize: CGFloat = 40) -> NSImage? {
        _ = pointSize
        return images[harness]
    }
}

// MARK: - Injectable Dependencies

public struct SettingsDependencies {
    public let configStore: ConfigStore
    public let hookInstaller: HookInstaller
    public let trustStore: TTSCommandTrustStoring
    public let petResolver: PetResolver
    public let botRegistry: BotRegistry
    public let launchAtLogin: LaunchAtLoginControlling
    public let appIconProvider: HarnessAppIconProviding
    public let orcaAppInstalledProvider: (() -> Bool)?
    public let snapshotProvider: () -> Snapshot?
    public let nowMs: () -> Int64

    /// Optional hooks for Slice 13 (`StageController`) to stay synchronized without duplicate writers.
    public let onConfigDidChange: ((StageConfig, FileRevision) -> Void)?
    public let onIntegrationDidChange: ((IntegrationApplyResult) -> Void)?
    public let onUninstallAllCompleted: ((HookBatchResult) -> Void)?
    public let onResumeStage: (() -> Void)?
    public let onSetOrcaSplitNamedBots: ((Bool) -> Void)?
    public let onFocusHost: ((PetTarget, HostBinding?) -> Void)?
    public let onOpenFile: ((URL) -> Bool)?
    public let onOpenConfigDocs: (() -> Bool)?
    public let onCopyToClipboard: ((String) -> Bool)?
    public let onResetAllState: (() -> Result<Void, Error>)?
    public let onIntentObserver: ((SettingsIntent) -> Void)?
    /// Exact managed root (`~/.config/orca-pet-stage/pets` in production; isolated temp root in tests).
    public let managedPetsDirectory: URL
    /// System Trash directory descriptor source. Production defaults to the volume-appropriate
    /// system Trash directory; tests inject a temp fake Trash directory so no real files move.
    public let trashDirectoryProvider: (@Sendable (URL) -> URL?)?
    /// Legacy path-based test hook retained for source compatibility. Production leaves it nil
    /// and uses descriptor-relative moves into `trashDirectoryProvider`.
    public let trashItem: (@Sendable (URL) throws -> URL?)?
    /// Called after an asset discovery result was published through the shared PetResolver.
    public let onPetDiscoveryDidChange: (() -> Void)?
    /// Canonical managed-pack paths currently occupied by an active desktop preview or visible
    /// stage pet. Deletion rechecks this immediately before confirmation.
    public let occupiedManagedPackPathsProvider: (() -> Set<String>)?

    /// Optional transient live-preview callbacks for Stage (never persist to disk).
    /// Both default to `nil` so existing callers keep compiling unchanged.
    public let onPreviewSkin: ((_ target: PetTarget, _ packId: String?) -> Void)?
    public let onCancelSkinPreview: ((_ target: PetTarget, _ restorePackId: String?) -> Void)?

    public init(
        configStore: ConfigStore,
        hookInstaller: HookInstaller,
        trustStore: TTSCommandTrustStoring = LocalTTSCommandTrustStore(),
        petResolver: PetResolver,
        botRegistry: BotRegistry,
        launchAtLogin: LaunchAtLoginControlling = SMAppServiceLaunchAtLoginController(),
        appIconProvider: HarnessAppIconProviding = WorkspaceHarnessAppIconProvider(),
        orcaAppInstalledProvider: (() -> Bool)? = nil,
        snapshotProvider: @escaping () -> Snapshot? = { nil },
        nowMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) },
        onConfigDidChange: ((StageConfig, FileRevision) -> Void)? = nil,
        onIntegrationDidChange: ((IntegrationApplyResult) -> Void)? = nil,
        onUninstallAllCompleted: ((HookBatchResult) -> Void)? = nil,
        onResumeStage: (() -> Void)? = nil,
        onSetOrcaSplitNamedBots: ((Bool) -> Void)? = nil,
        onFocusHost: ((PetTarget, HostBinding?) -> Void)? = nil,
        onOpenFile: ((URL) -> Bool)? = nil,
        onOpenConfigDocs: (() -> Bool)? = nil,
        onCopyToClipboard: ((String) -> Bool)? = nil,
        onResetAllState: (() -> Result<Void, Error>)? = nil,
        onIntentObserver: ((SettingsIntent) -> Void)? = nil,
        onPreviewSkin: ((_ target: PetTarget, _ packId: String?) -> Void)? = nil,
        onCancelSkinPreview: ((_ target: PetTarget, _ restorePackId: String?) -> Void)? = nil,
        managedPetsDirectory: URL = PetAssetLoader.defaultManagedPetsDirectory,
        trashItem: (@Sendable (URL) throws -> URL?)? = nil,
        onPetDiscoveryDidChange: (() -> Void)? = nil,
        occupiedManagedPackPathsProvider: (() -> Set<String>)? = nil,
        trashDirectoryProvider: (@Sendable (URL) -> URL?)? = nil
    ) {
        self.configStore = configStore
        self.hookInstaller = hookInstaller
        self.trustStore = trustStore
        self.petResolver = petResolver
        self.botRegistry = botRegistry
        self.launchAtLogin = launchAtLogin
        self.appIconProvider = appIconProvider
        self.orcaAppInstalledProvider = orcaAppInstalledProvider
        self.snapshotProvider = snapshotProvider
        self.nowMs = nowMs
        self.onConfigDidChange = onConfigDidChange
        self.onIntegrationDidChange = onIntegrationDidChange
        self.onUninstallAllCompleted = onUninstallAllCompleted
        self.onResumeStage = onResumeStage
        self.onSetOrcaSplitNamedBots = onSetOrcaSplitNamedBots
        self.onFocusHost = onFocusHost
        self.onOpenFile = onOpenFile
        self.onOpenConfigDocs = onOpenConfigDocs
        self.onCopyToClipboard = onCopyToClipboard
        self.onResetAllState = onResetAllState
        self.onIntentObserver = onIntentObserver
        self.onPreviewSkin = onPreviewSkin
        self.onCancelSkinPreview = onCancelSkinPreview
        self.managedPetsDirectory = managedPetsDirectory
        self.trashItem = trashItem
        self.onPetDiscoveryDidChange = onPetDiscoveryDidChange
        self.occupiedManagedPackPathsProvider = occupiedManagedPackPathsProvider
        self.trashDirectoryProvider = trashDirectoryProvider
    }

    /// Thread-safe dynamic trust validator suitable for `TTSSpeaker.trustValidator` (including background queues).
    public func makeLiveTrustValidator() -> @Sendable (String) -> Bool {
        TTSCommandAuthorization.makeLiveTrustValidator(
            configStore: configStore,
            trustStore: trustStore
        )
    }
}

// MARK: - Observable Settings View Model

@MainActor
public final class SettingsModel: ObservableObject {
    private static let maxThumbnailCacheEntries = 128

    private struct PackDisplaySnapshot {
        let id: String
        let selectionId: String
        let displayName: String
        let directoryName: String
        let bundlePath: String
        let canonicalPath: String
        let bundlePathDisplay: String
        let originKind: PetPackOriginKind
        let isDeletable: Bool
        let stableID: String
        let managedIdentity: ManagedPetPackIdentity?
    }

    @Published public private(set) var state = SettingsViewState()

    /// Tracks whether the settings window is currently visible.
    /// While hidden, `updateSnapshot(_:)` caches snapshots without running reducer syncs or emitting `@Published` updates.
    public private(set) var isWindowVisible: Bool = false
    public private(set) var hasPendingSnapshotSync: Bool = false

    public let dependencies: SettingsDependencies
    private var latestStatuses: [HarnessID: HookToolStatus] = [:]
    private var latestConfig: StageConfig = .default
    private var latestConfigRevision: FileRevision?
    private var latestSnapshot: Snapshot?
    private var thumbnailCache: [String: NSImage] = [:]
    private var thumbnailOrder: [String] = []
    private var lastPackSignature: String = ""
    private var lastPackSignatureDiscoveryVersion: UInt64 = 0
    private var packDisplayCache: [String: PackDisplaySnapshot] = [:]
    private var packDisplayCacheDiscoveryVersion: UInt64 = 0
    private let packDeletionQueue = DispatchQueue(label: "com.local.orca-pet-stage.pack-deletion", qos: .userInitiated)

    public init(dependencies: SettingsDependencies) {
        self.dependencies = dependencies
        self.latestSnapshot = dependencies.snapshotProvider()
        refresh()
    }

    // MARK: - Public Integration API (for Slice 13 StageController)

    public func openWindowState(tab: SettingsTab = .pets, focusHarness: HarnessID? = nil) {
        isWindowVisible = true
        hasPendingSnapshotSync = false
        dispatch(.openWindow(tab: tab, focusHarness: focusHarness))
        refresh()
    }

    public func setWindowVisible(_ visible: Bool) {
        isWindowVisible = visible
        if visible && hasPendingSnapshotSync {
            hasPendingSnapshotSync = false
            pushSync(configLoad: nil, rescanStatuses: false)
        }
    }

    public func updateSnapshot(_ snapshot: Snapshot) {
        latestSnapshot = snapshot
        guard isWindowVisible else {
            hasPendingSnapshotSync = true
            return
        }
        hasPendingSnapshotSync = false
        pushSync(configLoad: nil, rescanStatuses: false)
    }

    public func refresh(snapshot: Snapshot? = nil) {
        if let snapshot {
            latestSnapshot = snapshot
        } else if let provided = dependencies.snapshotProvider() {
            latestSnapshot = provided
        }
        dependencies.botRegistry.reloadFromDisk()
        let load = dependencies.configStore.loadResult()
        latestConfig = load.config
        latestConfigRevision = load.revision
        invalidateThumbnailCacheIfNeeded()
        pushSync(configLoad: load, rescanStatuses: true)
    }

    /// Returns whether the currently stored `ttsSpeakCommand` is trusted via the local receipt store
    /// (bound to the live `config.json` revision, never trusting self-reported file hashes alone).
    public func isStoredTTSCommandTrusted() -> Bool {
        let load = dependencies.configStore.loadResult()
        guard let cmd = load.config.ttsSpeakCommand else { return false }
        return dependencies.trustStore.isTrusted(command: cmd, configRevision: load.revision)
    }

    /// Resolves effective speech configuration for `TTSSpeaker`.
    /// Custom commands are returned only when backed by a matching local trust receipt.
    public func effectiveTTSConfiguration() -> (voiceMode: VoiceMode, speakURL: String?, trustedCommand: String?) {
        let load = dependencies.configStore.loadResult()
        let cfg = load.config
        let mode = cfg.effectiveVoiceMode
        switch mode {
        case .off:
            return (.off, nil, nil)
        case .system:
            return (.system, nil, nil)
        case .custom:
            if let url = cfg.effectiveTTSSpeakURL() {
                return (.custom, url, nil)
            }
            if let cmd = cfg.ttsSpeakCommand,
               dependencies.trustStore.isTrusted(command: cmd, configRevision: load.revision) {
                return (.custom, nil, cmd)
            }
            return (.custom, nil, nil)
        }
    }

    /// Generates a safe redacted diagnostics report matching the Advanced tab copy action.
    public func formattedDiagnostics() -> String {
        let snapshot = latestSnapshot ?? makeFallbackSnapshot()
        let customConfigured = (latestConfig.ttsSpeakUrl != nil || latestConfig.ttsSpeakCommand != nil)
        return SettingsDiagnosticsFormatter.format(
            snapshot: snapshot,
            statuses: latestStatuses,
            language: state.language,
            voiceMode: latestConfig.effectiveVoiceMode,
            customTTSConfigured: customConfigured,
            ttsCommandConfirmed: dependencies.trustStore.isTrusted(
                command: latestConfig.ttsSpeakCommand,
                configRevision: latestConfigRevision
            ),
            launchAtLoginState: dependencies.launchAtLogin.currentState,
            orcaRosterCount: orcaBotRoster().count
        )
    }

    // MARK: - Thumbnail & Native App Icon Rendering

    public func nativeAppIcon(for harness: HarnessID, pointSize: CGFloat = 40) -> NSImage? {
        dependencies.appIconProvider.nativeIcon(for: harness, pointSize: pointSize)
    }

    public func skinOptionThumbnail(for option: SkinOptionItem, harness: HarnessID) -> NSImage? {
        let key = "opt|\(harness.rawValue)|\(option.id)|\(latestConfig.selectedHarnessColor(for: harness) ?? "")|\(latestConfig.proxyBot(for: harness) ?? "none")"
        if let cached = thumbnailCache[key] {
            return cached
        }
        let pack: LoadedPetPack
        switch option.kind {
        case .auto:
            let autoCfg = latestConfig.settingHarnessPet(for: harness, to: nil)
            pack = dependencies.petResolver.resolveHarness(
                for: harness,
                config: autoCfg,
                orcaBotRegistry: dependencies.botRegistry
            ).pack
        case .procedural:
            pack = dependencies.petResolver.proceduralPack(
                for: harness,
                accentColorHex: latestConfig.selectedHarnessColor(for: harness),
                displayName: harness.displayName
            )
        case .preinstalled, .preinstalledModel, .userPack:
            let tempCfg = latestConfig.settingHarnessPet(for: harness, to: option.packIdForIntent)
            pack = dependencies.petResolver.resolveHarness(
                for: harness,
                config: tempCfg,
                orcaBotRegistry: dependencies.botRegistry
            ).pack
        }
        let image = Self.makeNearestNeighborThumbnail(from: pack)
        cacheThumbnail(image, forKey: key)
        return image
    }

    // MARK: - Stage Behavior Settings (Global & Per-Bot Overrides)

    /// Valid range for `maxVisiblePets`, sourced directly from `StageConfig.maxConcurrentPetsRange` (`1...20`).
    public var maxVisiblePetsRange: ClosedRange<Int> {
        StageConfig.maxConcurrentPetsRange
    }

    /// Valid range for `lingerSeconds`, sourced directly from `StageConfig.lingerSecondsRange` (`0.0...300.0`).
    public var lingerSecondsRange: ClosedRange<Double> {
        StageConfig.lingerSecondsRange
    }

    /// Global maximum concurrently visible pets on stage (reuses `StageConfig.maxConcurrentPets`, default `3`).
    public var maxVisiblePets: Int {
        state.maxVisiblePets
    }

    /// Global stage visibility while working (`false` = existing on-demand behavior, `true` = keep visible while working).
    public var keepVisibleWhileWorking: Bool {
        state.keepVisibleWhileWorking
    }

    /// Global linger duration in seconds after a task completes (`0.0` = immediate exit, default `6.0`).
    public var lingerSeconds: Double {
        state.lingerSeconds
    }

    /// Global Stage Effects toggle (`pixelParticlesEnabled`, default `true`, respects system Reduce Motion).
    public var pixelParticlesEnabled: Bool {
        state.pixelParticlesEnabled
    }

    /// Global animation & VFX activity tier (`off` = static in place, `low`, `medium` default, `high`).
    public var animationActivity: AnimationActivityLevel {
        state.animationActivity
    }

    /// Updates and persists `pixelParticlesEnabled` (Stage Effects).
    @discardableResult
    public func setPixelParticlesEnabled(_ enabled: Bool) -> Bool {
        let ok = writeConfigUpdate { cfg in
            cfg.pixelParticlesEnabled = enabled
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Updates and persists `animationActivity` (Animation Activity tier including Off/Static).
    @discardableResult
    public func setAnimationActivity(_ level: AnimationActivityLevel) -> Bool {
        let ok = writeConfigUpdate { cfg in
            cfg.animationActivity = level
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Updates and persists the global maximum visible pet count (clamped to `maxVisiblePetsRange`).
    @discardableResult
    public func setMaxVisiblePets(_ value: Int) -> Bool {
        let clamped = StageConfig.clampMaxConcurrentPets(value)
        let ok = writeConfigUpdate { cfg in
            cfg.maxConcurrentPets = clamped
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Updates and persists global working-state visibility (`false` = on-demand, `true` = keep visible while working).
    @discardableResult
    public func setKeepVisibleWhileWorking(_ value: Bool) -> Bool {
        let ok = writeConfigUpdate { cfg in
            cfg.keepVisibleWhileWorking = value
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Updates and persists global post-task linger seconds (`0.0` = immediate exit; finite values clamped to `lingerSecondsRange`).
    /// Rejects non-finite values (`NaN`, `±Inf`) without mutating config.
    @discardableResult
    public func setLingerSeconds(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        let clamped = StageConfig.clampLingerSeconds(value)
        let ok = writeConfigUpdate { cfg in
            cfg.lingerSeconds = clamped
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Reads the optional per-bot `keepVisibleWhileWorking` override (`nil` = inherit global).
    /// Accepts stable roster IDs (`orca:<slug>`) and canonical/alias harness IDs without cross-wiring.
    public func botKeepVisibleWhileWorking(_ id: String) -> Bool? {
        state.botKeepVisibleWhileWorking(id)
    }

    /// Reads the optional per-bot `lingerSeconds` override in seconds (`nil` = inherit global).
    /// Accepts stable roster IDs (`orca:<slug>`) and canonical/alias harness IDs without cross-wiring.
    public func botLingerSeconds(_ id: String) -> Double? {
        state.botLingerSeconds(id)
    }

    /// Persists an optional per-bot `keepVisibleWhileWorking` override (`nil` restores inheritance).
    /// Returns `false` for invalid, group, or guide IDs, or when config write fails.
    @discardableResult
    public func setBotKeepVisibleWhileWorking(_ value: Bool?, for id: String) -> Bool {
        guard StageConfig.canonicalBehaviorBotKey(for: id) != nil else {
            return false
        }
        let ok = writeConfigUpdate { cfg in
            cfg = cfg.settingBotKeepVisibleWhileWorking(value, for: id)
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Persists an optional per-bot `lingerSeconds` override (`nil` restores inheritance; finite values clamped to `lingerSecondsRange`).
    /// Returns `false` for invalid/non-persistable IDs, non-finite values, or config write failure.
    @discardableResult
    public func setBotLingerSeconds(_ value: Double?, for id: String) -> Bool {
        guard StageConfig.canonicalBehaviorBotKey(for: id) != nil else {
            return false
        }
        if let value, !value.isFinite {
            return false
        }
        let ok = writeConfigUpdate { cfg in
            cfg = cfg.settingBotLingerSeconds(value, for: id)
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Unified global speech bubble style (retained for cross-branch compatibility; always `.orange`).
    public var bubbleStyle: BubbleStyle {
        .orange
    }

    /// Compatibility setter retained for cross-branch compilation; never reverts below unified `.orange`.
    @discardableResult
    public func setBubbleStyle(_ style: BubbleStyle) -> Bool {
        _ = style
        let ok = writeConfigUpdate { cfg in
            cfg.bubbleStyle = .orange
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    // MARK: - Dynamic Orca Bot Roster Query & Skin Binding API

    /// Returns the full dynamic Orca Bot roster (including inactive bots that have never opened a chat).
    /// Uses only minimal public roster fields (`botId`, `displayName`, `accentColorHex`) merged with live session status.
    public func orcaBotRoster() -> [OrcaBotRosterItem] {
        buildOrcaBotRoster()
    }

    /// Re-scans the local Orca bots directory and refreshes Settings state immediately.
    public func reloadOrcaBotRoster() {
        dependencies.botRegistry.reloadFromDisk()
        let load = dependencies.configStore.loadResult()
        latestConfig = load.config
        latestConfigRevision = load.revision
        invalidateThumbnailCacheIfNeeded()
        pushSync(configLoad: load, rescanStatuses: false)
    }

    /// Refreshes thumbnails, selected/deleted-pack reconciliation and counts after the shared
    /// `PetResolver` published a newer discovery snapshot. Collapse state is preserved across refresh.
    public func applyPublishedPetDiscoveryRefresh() {
        let load = dependencies.configStore.loadResult()
        latestConfig = load.config
        latestConfigRevision = load.revision
        invalidateThumbnailCacheIfNeeded()
        pushSync(configLoad: load, rescanStatuses: false)
    }

    /// Returns selectable installed pet packs for an Orca named bot (`Auto`, `Built-in pixel`, preinstalled, model, and user packs).
    public func availableOrcaBotSkinOptions(for rawBotId: String) -> [SkinOptionItem] {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawBotId),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return []
        }
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        let selected = latestConfig.selectedOrcaBotPet(for: entityId)
        let autoConfig = latestConfig.settingOrcaBotPet(for: entityId, to: nil)
        let autoProfile = dependencies.botRegistry.profile(for: entityId, config: autoConfig)
        let autoResolved = dependencies.petResolver.resolveOrcaBot(for: autoProfile, config: autoConfig)
        let discovered = dependencies.petResolver.availableSkinOptions(for: nil).map { pack in
            SettingsSkinDescriptor(
                id: pack.selectionId,
                displayName: pack.manifest.displayName,
                isPreinstalled: pack.isPreinstalled,
                preinstalledHarness: pack.preinstalledHarness,
                modelAssetId: pack.modelAssetId
            )
        }
        return SettingsReducer.buildOrcaBotSkinOptions(
            selectedPackId: selected,
            autoResolvedPetName: autoResolved.assignedPetName,
            discoveredPacks: discovered,
            language: state.language
        )
    }

    /// Persists an independent pet appearance binding for one Orca named bot under canonical key `"orca:<slug>"`.
    /// Passing `nil` or empty string restores automatic resolution. Never modifies chat models or other bots/harnesses.
    @discardableResult
    public func setOrcaBotSkin(for rawBotId: String, to packId: String?) -> Bool {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawBotId),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return false
        }
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        let ok = writeConfigUpdate { cfg in
            cfg = cfg.settingOrcaBotPet(for: entityId, to: packId)
        }
        if ok {
            pushSync(configLoad: nil, rescanStatuses: false)
        }
        return ok
    }

    /// Renders and caches a nearest-neighbor thumbnail for an Orca bot skin option (for UI skin picker rows).
    public func skinOptionThumbnail(for option: SkinOptionItem, orcaBotId: String) -> NSImage? {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: orcaBotId),
              BotRegistry.isPersistable(botId: slug) else {
            return nil
        }
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        let key = "orca|\(entityId)|\(option.id)|\(latestConfig.selectedOrcaBotColor(for: entityId) ?? "")"
        if let cached = thumbnailCache[key] {
            return cached
        }
        let pack: LoadedPetPack
        switch option.kind {
        case .auto:
            let autoCfg = latestConfig.settingOrcaBotPet(for: entityId, to: nil)
            let autoProfile = dependencies.botRegistry.profile(for: entityId, config: autoCfg)
            pack = dependencies.petResolver.resolveOrcaBot(for: autoProfile, config: autoCfg).pack
        case .procedural:
            let profile = dependencies.botRegistry.profile(for: entityId, config: latestConfig)
            pack = dependencies.petResolver.proceduralPack(for: profile)
        case .preinstalled, .preinstalledModel, .userPack:
            let tempCfg = latestConfig.settingOrcaBotPet(for: entityId, to: option.packIdForIntent)
            let tempProfile = dependencies.botRegistry.profile(for: entityId, config: tempCfg)
            pack = dependencies.petResolver.resolveOrcaBot(for: tempProfile, config: tempCfg).pack
        }
        let image = Self.makeNearestNeighborThumbnail(from: pack)
        cacheThumbnail(image, forKey: key)
        return image
    }

    private func buildOrcaBotRoster() -> [OrcaBotRosterItem] {
        var liveBySlug: [String: NamedBotSnapshot] = [:]
        if let orca = latestSnapshot?.harnesses.first(where: { $0.harness == .orca }) {
            for bot in orca.namedBots {
                if let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: bot.botId) {
                    liveBySlug[slug] = bot
                }
            }
        }
        // Only include real roster bots (discovered on disk / runtime) and any explicitly bound config bots;
        // deduplicate strictly by canonical slug so `orca:<slug>` and bare `<slug>` never duplicate.
        let profiles = dependencies.botRegistry.orcaNamedBotProfiles(config: latestConfig)
        return profiles.compactMap { profile -> OrcaBotRosterItem? in
            guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: profile.id),
                  BotRegistry.isPersistable(botId: slug),
                  !BotIdNormalizer.isGroupBotSlug(slug) else {
                return nil
            }
            let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
            let selected = latestConfig.selectedOrcaBotPet(for: entityId)
            let resolved = dependencies.petResolver.resolveOrcaBot(for: profile, config: latestConfig)
            let live = liveBySlug[slug]
            let isActive = (live?.sessions.isEmpty == false)
            return OrcaBotRosterItem(
                botId: slug,
                entityId: entityId,
                displayName: profile.displayName,
                accentColorHex: profile.accentColorHex,
                selectedPetPackId: selected,
                assignedPetPackId: resolved.assignedPetPackId,
                assignedSelectionId: resolved.assignedSelectionId,
                assignedPetName: resolved.assignedPetName,
                isProcedural: resolved.isProcedural,
                isActive: isActive,
                urgency: live?.urgency ?? .idle,
                activeSessionCount: live?.sessions.count ?? 0,
                isSelectedPackMissing: resolved.isSelectedPackMissing,
                source: profile.source
            )
        }
    }

    public func openSkinPicker(for harness: HarnessID) {
        let discovered = dependencies.petResolver.availableSkinOptions(for: harness).map { pack in
            SettingsSkinDescriptor(
                id: pack.selectionId,
                displayName: pack.manifest.displayName,
                isPreinstalled: pack.isPreinstalled,
                preinstalledHarness: pack.preinstalledHarness,
                modelAssetId: pack.modelAssetId
            )
        }
        dispatch(.openSkinPicker(harness: harness, options: discovered))
    }

    /// Opens the skin picker sheet for an Orca named bot directly backed by `availableOrcaBotSkinOptions(for:)`.
    public func openSkinPicker(for bot: OrcaBotRosterItem) {
        let options = availableOrcaBotSkinOptions(for: bot.botId)
        dispatch(
            .openOrcaBotSkinPicker(
                botId: bot.botId,
                displayName: bot.displayName,
                selectedPackId: bot.selectedPetPackId,
                options: options
            )
        )
    }

    /// Renders a row thumbnail for an Orca bot by delegating to `skinOptionThumbnail(for:orcaBotId:)`.
    public func botRowThumbnail(for bot: OrcaBotRosterItem) -> NSImage? {
        let option: SkinOptionItem
        if bot.isProcedural {
            option = SkinOptionItem(
                id: "procedural",
                kind: .procedural,
                displayName: SettingsStrings.builtInPixelLabel(state.language),
                packIdForIntent: PetResolver.proceduralPackToken,
                isSelected: false
            )
        } else {
            option = SkinOptionItem(
                id: "pack:\(bot.assignedSelectionId.lowercased())",
                kind: .userPack,
                displayName: bot.assignedPetName,
                packIdForIntent: bot.assignedSelectionId,
                isSelected: false
            )
        }
        return skinOptionThumbnail(for: option, orcaBotId: bot.botId)
    }

    public func requestUninstallAllConfirmation() {
        let affected = latestStatuses.values
            .filter { $0.configInstalled || $0.hookEntries > 0 || $0.connection.state != .notConnected }
            .map { $0.configPathDisplay }
            .sorted()
        dispatch(.requestUninstallAll(affectedPaths: affected))
    }

    // MARK: - Managed User Skin Packs (Safe Deletion & Reveal)

    public func managedPackThumbnail(for row: ManagedPetPackRow) -> NSImage? {
        let key = "managed|\(row.stableID)|\(row.selectionId.lowercased())"
        if let cached = thumbnailCache[key] {
            return cached
        }
        guard let pack = exactUserPack(for: row) else {
            return nil
        }
        let image = Self.makeNearestNeighborThumbnail(from: pack, targetSize: 36)
        cacheThumbnail(image, forKey: key)
        return image
    }

    public func revealPetPackInFinder(row: ManagedPetPackRow) {
        let path = row.managedIdentity?.canonicalPath ?? row.bundlePath
        guard !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            let msg = state.language == .zh ? "找不到这个皮肤包目录。" : "Could not find this skin pack folder."
            dispatch(.setActionError(msg))
            return
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func activeSettingsPreviewPackPath() -> String? {
        guard let session = state.skinPicker else { return nil }
        let previewConfig = StagePreviewCoordinator.previewConfig(
            base: latestConfig,
            target: session.target,
            petPackId: session.draftPackId
        )
        let previewPack: LoadedPetPack
        switch session.target {
        case .harness(let harness):
            previewPack = dependencies.petResolver.resolveHarness(
                for: harness,
                config: previewConfig,
                orcaBotRegistry: dependencies.botRegistry
            ).pack
        case .orcaBot(let rawSlug):
            let entityId = StagePreviewCoordinator.canonicalEntityId(for: .orcaBot(botId: rawSlug))
            let profile = dependencies.botRegistry.profile(for: entityId, config: previewConfig)
            previewPack = dependencies.petResolver.resolvePack(for: profile, config: previewConfig)
        }
        return PetPackBindingResolver.userCanonicalPath(for: previewPack)
    }

    private func occupiedManagedPackPaths() -> Set<String> {
        var occupied = Set<String>()
        if let providerPaths = dependencies.occupiedManagedPackPathsProvider?() {
            for path in providerPaths {
                let canonical = Self.canonicalPath(path)
                if !canonical.isEmpty {
                    occupied.insert(canonical)
                }
            }
        }
        if let previewPath = activeSettingsPreviewPackPath() {
            occupied.insert(previewPath)
        }
        return occupied
    }

    private func isManagedPackOccupied(_ row: ManagedPetPackRow) -> Bool {
        let targetPath = row.managedIdentity?.canonicalPath ?? Self.canonicalPath(row.bundlePath)
        guard !targetPath.isEmpty else { return false }
        return occupiedManagedPackPaths().contains(targetPath)
    }

    private func occupiedPetPackMessage(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "该皮肤包正在预览或舞台使用中，请先结束预览并让占用它的宠物退出后再试。"
            : "This pack is being previewed or used on stage. End the preview and let its pets exit first."
    }

    public func requestDeletePetPack(_ row: ManagedPetPackRow) {
        guard !isManagedPackOccupied(row) else {
            dispatch(.setActionError(occupiedPetPackMessage(state.language)))
            return
        }
        dispatch(.requestDeletePetPack(stableID: row.stableID))
    }

    public func cancelDeletePetPack() {
        dispatch(.cancelDeletePetPack)
    }

    public func confirmAndDeletePendingPetPack() {
        guard let pending = state.pendingDeletePack else { return }
        confirmAndDeletePetPack(pending)
    }

    /// Moves the explicitly confirmed whole pack directory to the injectable system Trash, clears only
    /// the exact bindings that truly resolve to it under a revision-checked config snapshot, and restores
    /// the pack from Trash if the config write fails. Stable identity is the exact canonical directory,
    /// device/inode and manifest digest — never a redacted path or manifest-id alias fallback.
    public func confirmAndDeletePetPack(_ packRow: ManagedPetPackRow) {
        guard !state.isDeletingPetPack else { return }
        let lang = state.language
        guard packRow.isDeletable else {
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: SettingsStrings.deletePetPackReadOnlyHint(lang)
            ))
            return
        }
        guard !packRow.hasAmbiguousBindings else {
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: SettingsStrings.deletePetPackAmbiguousHint(lang)
            ))
            return
        }

        // Revalidate the complete row identity before re-arming or prompting; stable IDs alone
        // must not let an old confirmation target a replacement pack at the same path.
        let matchingRows = state.managedPetPacks.filter { $0.stableID == packRow.stableID }
        guard matchingRows.count == 1, let currentRow = matchingRows.first, currentRow == packRow else {
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: lang == .zh ? "皮肤包已变化，请重新确认。" : "Pack changed. Review it again."
            ))
            refresh()
            return
        }
        guard !isManagedPackOccupied(currentRow) else {
            dispatch(.petPackDeleteFinished(
                stableID: currentRow.stableID,
                clearedEntityIds: [],
                errorMessage: occupiedPetPackMessage(lang)
            ))
            return
        }

        // Re-arm after SwiftUI's alert Binding.set(false), then require the same stable selection.
        if state.pendingDeletePack == nil {
            dispatch(.requestDeletePetPack(stableID: currentRow.stableID))
        }
        guard state.pendingDeletePack == currentRow else {
            dispatch(.petPackDeleteFinished(
                stableID: currentRow.stableID,
                clearedEntityIds: [],
                errorMessage: lang == .zh ? "选择已变化，请重新确认。" : "Selection changed. Review it again."
            ))
            return
        }

        let load = dependencies.configStore.loadResult()
        guard load.revision == state.currentConfigRevision else {
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: lang == .zh
                    ? "配置已变化，请重新审阅受影响绑定。"
                    : "Config changed. Review the affected bindings again."
            ))
            refresh()
            return
        }

        let resolutions = PetPackBindingResolver.resolve(
            resolver: dependencies.petResolver,
            config: load.config,
            botRegistry: dependencies.botRegistry
        )
        let targetPath = currentRow.managedIdentity?.canonicalPath ?? Self.canonicalPath(currentRow.bundlePath)
        let ambiguous = resolutions.contains { resolution in
            resolution.isAmbiguous
                && (resolution.resolvedCanonicalPath == targetPath
                    || resolution.candidateUserCanonicalPaths.contains(targetPath))
        }
        guard !ambiguous else {
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: SettingsStrings.deletePetPackAmbiguousHint(lang)
            ))
            refresh()
            return
        }
        let freshBindings = resolutions
            .filter { !$0.isAmbiguous && $0.resolvedCanonicalPath == targetPath }
            .map { $0.binding() }
            .sorted { $0.rawKey < $1.rawKey }
        let expectedBindings = currentRow.bindings
            .sorted { $0.rawKey < $1.rawKey }
        guard expectedBindings == freshBindings else {
            dispatch(.petPackDeleteFinished(
                stableID: currentRow.stableID,
                clearedEntityIds: [],
                errorMessage: lang == .zh
                    ? "受影响绑定已变化，请重新审阅后再移走。"
                    : "Affected bindings changed. Review them again before moving the pack."
            ))
            refresh()
            return
        }

        guard !isManagedPackOccupied(currentRow) else {
            dispatch(.petPackDeleteFinished(
                stableID: currentRow.stableID,
                clearedEntityIds: [],
                errorMessage: occupiedPetPackMessage(lang)
            ))
            return
        }

        let plan: ManagedPetPackDeletionPlan
        do {
            var mutablePlan = try PetAssetLoader.makeManagedPackDeletionPlan(
                row: currentRow,
                managedRootURL: dependencies.managedPetsDirectory
            )
            mutablePlan = ManagedPetPackDeletionPlan(
                identity: mutablePlan.identity,
                bindings: freshBindings,
                matchingPackIds: mutablePlan.matchingPackIds
            )
            plan = mutablePlan
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            dispatch(.petPackDeleteFinished(
                stableID: packRow.stableID,
                clearedEntityIds: [],
                errorMessage: lang == .zh ? "没有移走皮肤包：\(detail)" : "Pack was not moved: \(detail)"
            ))
            refresh()
            return
        }

        dispatch(.confirmDeletePetPack)

        let expectedConfig = load.config
        let expectedRevision = load.revision
        let previousCommand = load.config.ttsSpeakCommand
        let wasTrusted = dependencies.trustStore.isTrusted(
            command: previousCommand,
            configRevision: expectedRevision
        )
        let configStore = dependencies.configStore
        let resolver = dependencies.petResolver
        let managedRoot = dependencies.managedPetsDirectory
        let configuredTrashDirectoryProvider = dependencies.trashDirectoryProvider
        let legacyTrashHook = dependencies.trashItem

        packDeletionQueue.async { [weak self] in
            let service: ManagedPetPackDeletionService
            if let configuredTrashDirectoryProvider {
                service = ManagedPetPackDeletionService(
                    configStore: configStore,
                    managedRootURL: managedRoot,
                    trashDirectoryProvider: configuredTrashDirectoryProvider
                )
            } else if let legacyTrashHook {
                service = ManagedPetPackDeletionService(
                    configStore: configStore,
                    managedRootURL: managedRoot,
                    trashItem: legacyTrashHook
                )
            } else {
                service = ManagedPetPackDeletionService(
                    configStore: configStore,
                    managedRootURL: managedRoot,
                    trashDirectoryProvider: { sourceURL in
                        PetAssetLoader.systemTrashDirectory(for: sourceURL)
                    }
                )
            }
            let outcome = service.execute(
                plan: plan,
                expectedConfig: expectedConfig,
                expectedRevision: expectedRevision
            )

            var nextDiscovery: PetDiscoveryResult?
            let requiresRecoveryDiscovery: Bool = {
                switch outcome.status {
                case .recoveryRequired, .recoveryLocationUnconfirmed: return true
                default: return false
                }
            }()
            if outcome.deleteResult != nil || requiresRecoveryDiscovery {
                let configForDiscovery = outcome.configWriteResult?.config ?? expectedConfig
                let generation = resolver.beginDiscoveryGeneration()
                let discovered = PetAssetLoader.discoverForStage(
                    config: configForDiscovery,
                    bundle: .main
                )
                if resolver.publishDiscovery(discovered, generation: generation) {
                    nextDiscovery = discovered
                }
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.finishPackDeletion(
                    outcome: outcome,
                    nextDiscovery: nextDiscovery,
                    plan: plan,
                    previousRevision: expectedRevision,
                    previousCommand: previousCommand,
                    wasTrusted: wasTrusted
                )
            }
        }
    }

    private func finishPackDeletion(
        outcome: ManagedPetPackDeletionOutcome,
        nextDiscovery: PetDiscoveryResult?,
        plan: ManagedPetPackDeletionPlan,
        previousRevision: FileRevision?,
        previousCommand: String?,
        wasTrusted: Bool
    ) {
        let lang = state.language
        var errorMessage: String?
        switch outcome.status {
        case .movedToTrash(let clearedEntityIds, _):
            if let write = outcome.configWriteResult {
                latestConfig = write.config
                latestConfigRevision = write.revision
                if wasTrusted,
                   let previousRevision,
                   write.config.ttsSpeakCommand == previousCommand,
                   let previousCommand {
                    dependencies.trustStore.rebindRevisionIfCommandUnchanged(
                        previousRevision: previousRevision,
                        newRevision: write.revision,
                        command: previousCommand,
                        nowMs: dependencies.nowMs()
                    )
                }
                dependencies.onConfigDidChange?(write.config, write.revision)
            }
            dispatch(.petPackDeleteFinished(
                stableID: plan.stableID,
                clearedEntityIds: clearedEntityIds,
                errorMessage: nil
            ))

        case .rolledBack(let reason, _):
            errorMessage = lang == .zh
                ? "保存配置失败，皮肤包已从废纸篓自动移回：\(reason)"
                : "Saving config failed. The pack was moved back from the Trash: \(reason)"
            dispatch(.petPackDeleteFinished(
                stableID: plan.stableID,
                clearedEntityIds: [],
                errorMessage: errorMessage
            ))

        case .recoveryRequired(let reason, let hint, let trashedPath):
            let originalDisplay = SettingsDiffRedactor.redactPath(plan.identity.canonicalPath)
            let recoveryDisplay: String
            if let trashedPath, !trashedPath.isEmpty {
                recoveryDisplay = SettingsDiffRedactor.redactPath(trashedPath)
            } else {
                recoveryDisplay = lang == .zh
                    ? "系统未返回位置（请检查废纸篓或 staging 目录）"
                    : "location not returned (check the Trash or staging folder)"
            }
            errorMessage = lang == .zh
                ? "自动恢复未完成，皮肤包保留在可找回位置：\(recoveryDisplay)。原位置：\(originalDisplay)。原因：\(reason)；\(hint)"
                : "Automatic recovery did not complete. The pack remains at recoverable location: \(recoveryDisplay). Original location: \(originalDisplay). Reason: \(reason); \(hint)"
            dispatch(.petPackDeleteFinished(
                stableID: plan.stableID,
                clearedEntityIds: [],
                errorMessage: errorMessage
            ))

        case .recoveryLocationUnconfirmed(let reason):
            errorMessage = lang == .zh
                ? "自动恢复未完成，无法确认原件位置。原件可能已被外部移动或替换；已保留现有绑定并重新扫描列表。原因：\(reason)"
                : "Automatic recovery did not complete and the original pack location is unconfirmed. The original may have been moved or replaced externally; existing bindings were preserved and the list will be rescanned. Reason: \(reason)"
            dispatch(.petPackDeleteFinished(
                stableID: plan.stableID,
                clearedEntityIds: [],
                errorMessage: errorMessage
            ))

        case .rejected(let reason):
            let localizedReason: String
            switch reason {
            case "configuration_changed":
                localizedReason = lang == .zh
                    ? "配置已变化，请重新审阅后再试。"
                    : "Config changed. Review it again."
            case "bindings_changed":
                localizedReason = lang == .zh
                    ? "绑定已变化，请重新审阅后再试。"
                    : "Bindings changed. Review them again."
            default:
                localizedReason = reason
            }
            errorMessage = lang == .zh
                ? "没有移走皮肤包：\(localizedReason)"
                : "Pack was not moved: \(localizedReason)"
            dispatch(.petPackDeleteFinished(
                stableID: plan.stableID,
                clearedEntityIds: [],
                errorMessage: errorMessage
            ))
        }

        invalidateThumbnailCacheIfNeeded()
        refresh()
        let requiresRecoveryStageRefresh: Bool = {
            switch outcome.status {
            case .recoveryRequired, .recoveryLocationUnconfirmed: return true
            default: return false
            }
        }()
        if nextDiscovery != nil || outcome.deleteResult != nil || requiresRecoveryStageRefresh {
            dependencies.onPetDiscoveryDidChange?()
        }
    }

    private func exactUserPack(for row: ManagedPetPackRow) -> LoadedPetPack? {
        let targetPath = Self.canonicalPath(row.managedIdentity?.canonicalPath ?? row.bundlePath)
        guard !targetPath.isEmpty else { return nil }
        return dependencies.petResolver.discovery.userPacks.first { pack in
            guard pack.id == row.id,
                  pack.selectionId == row.selectionId,
                  let packPath = PetPackBindingResolver.userCanonicalPath(for: pack) else {
                return false
            }
            return packPath == targetPath
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return PetAssetLoader.canonicalFilesystemPath(path) ?? ""
    }

    private func buildManagedPetPacks(
        orcaRoster: [OrcaBotRosterItem],
        bindingResolutions: [PetPackBindingResolution]
    ) -> [ManagedPetPackRow] {
        _ = orcaRoster // Full roster is already represented by resolved botPets (including offline bots).
        let managedRoot = dependencies.managedPetsDirectory
        let resolver = dependencies.petResolver
        let discoveryVersion = resolver.discoveryVersion
        if packDisplayCacheDiscoveryVersion != discoveryVersion {
            packDisplayCache.removeAll(keepingCapacity: true)
            packDisplayCacheDiscoveryVersion = discoveryVersion
        }

        var bindingsByPath: [String: [ManagedPetPackBinding]] = [:]
        var ambiguousPaths = Set<String>()
        for resolution in bindingResolutions {
            if resolution.isAmbiguous {
                if let path = resolution.resolvedCanonicalPath {
                    ambiguousPaths.insert(path)
                }
                for path in resolution.candidateUserCanonicalPaths {
                    ambiguousPaths.insert(path)
                }
                continue
            }
            guard let path = resolution.resolvedCanonicalPath else { continue }
            bindingsByPath[path, default: []].append(resolution.binding())
        }

        var seen = Set<String>()
        var rows: [ManagedPetPackRow] = []
        rows.reserveCapacity(resolver.discovery.userPacks.count)

        for pack in resolver.discovery.userPacks {
            // Cache/dedup keys are exact-case. Only the canonical on-disk path may collapse two
            // spellings of the same directory (case-insensitive filesystems); distinct case-sensitive
            // directories must remain two separate rows with distinct identities.
            let cacheKey = "\(pack.bundlePath)\u{1F}\(pack.selectionId)\u{1F}\(pack.id)"
            let display: PackDisplaySnapshot
            if let cached = packDisplayCache[cacheKey] {
                display = cached
            } else {
                let canonicalPath = PetPackBindingResolver.userCanonicalPath(for: pack) ?? pack.bundlePath
                let origin = pack.originKind(managedPetsDir: managedRoot)
                var identity: ManagedPetPackIdentity?
                if origin == .managedUserImported {
                    identity = try? PetAssetLoader.makeManagedPetPackIdentity(
                        pack: pack,
                        managedRootURL: managedRoot
                    )
                }
                let snapshot = PackDisplaySnapshot(
                    id: pack.id,
                    selectionId: pack.selectionId,
                    displayName: pack.manifest.displayName,
                    directoryName: pack.directoryName,
                    bundlePath: pack.bundlePath,
                    canonicalPath: canonicalPath,
                    bundlePathDisplay: SettingsDiffRedactor.redactPath(pack.bundlePath),
                    originKind: origin,
                    isDeletable: origin.isDeletable,
                    stableID: identity?.stableID
                        ?? "\(origin.rawValue)|\(pack.directoryName)|\(canonicalPath)",
                    managedIdentity: identity
                )
                packDisplayCache[cacheKey] = snapshot
                display = snapshot
            }

            let dedupKey = "\(display.canonicalPath)\u{1F}\(display.selectionId)\u{1F}\(display.id)"
            guard seen.insert(dedupKey).inserted else { continue }

            let targetBindings = (bindingsByPath[display.canonicalPath] ?? []).sorted {
                if $0.displayName != $1.displayName {
                    return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                }
                return $0.rawKey < $1.rawKey
            }
            let boundNames = targetBindings.map { $0.displayName }
            let hasAmbiguous = ambiguousPaths.contains(display.canonicalPath)

            rows.append(
                ManagedPetPackRow(
                    id: display.id,
                    selectionId: display.selectionId,
                    displayName: display.displayName,
                    directoryName: display.directoryName,
                    bundlePathDisplay: display.bundlePathDisplay,
                    originKind: display.originKind,
                    isDeletable: display.isDeletable,
                    boundBotNames: boundNames,
                    stableID: display.stableID,
                    managedIdentity: display.managedIdentity,
                    bindings: targetBindings,
                    hasAmbiguousBindings: hasAmbiguous,
                    bundlePath: display.bundlePath
                )
            )
        }

        return rows.sorted { lhs, rhs in
            if lhs.isDeletable != rhs.isDeletable {
                return lhs.isDeletable && !rhs.isDeletable
            }
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.directoryName.localizedCaseInsensitiveCompare(rhs.directoryName) == .orderedAscending
        }
    }

    // MARK: - Action Dispatch

    public func dispatch(_ action: SettingsUIAction) {
        let effects = SettingsReducer.reduce(state: &state, action: action)
        for effect in effects {
            execute(effect)
        }
    }

    private func execute(_ effect: SettingsSideEffect) {
        switch effect {
        case .intent(let intent):
            dependencies.onIntentObserver?(intent)
            handleIntent(intent)

        case .resumeStage:
            if let handler = dependencies.onResumeStage {
                handler()
            } else {
                writeConfigUpdate { cfg in
                    cfg = cfg.resumed()
                }
            }
            refresh()

        case .focusHost(let target, let binding):
            dependencies.onFocusHost?(target, binding)

        case .loadIntegrationPreview(let harness, let operation):
            loadIntegrationPreview(harness: harness, operation: operation)

        case .applyIntegrationPlan(let plan):
            applyIntegrationPlan(plan)

        case .saveCustomVoiceURL(let url):
            writeConfigUpdate { cfg in
                cfg = cfg.settingVoiceMode(.custom)
                cfg.ttsSpeakUrl = url.absoluteString
                cfg.ttsSpeakCommand = nil
                cfg.ttsCommandConfirmedHash = nil
                cfg.ttsCommandPendingConfirmation = false
            }
            try? dependencies.trustStore.clearRecord()
            pushSync(configLoad: nil, rescanStatuses: false)

        case .savePendingCustomVoiceCommand(let command, let expectedRevision):
            let expectation: RevisionExpectation = expectedRevision.map { .matches($0) } ?? .missing
            let succeeded = writeConfigUpdate(expectation: expectation, allowRebindTrust: false) { cfg in
                cfg = cfg.settingVoiceMode(.custom)
                cfg.ttsSpeakUrl = nil
                cfg.ttsSpeakCommand = command
                cfg.ttsCommandConfirmedHash = nil
                cfg.ttsCommandPendingConfirmation = true
            }
            if succeeded {
                try? dependencies.trustStore.clearRecord()
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .confirmPendingTTSCommand(let command, let expectedRevision):
            confirmPendingTTSCommandOnDisk(command: command, expectedRevision: expectedRevision)

        case .removePendingTTSCommand:
            writeConfigUpdate(allowRebindTrust: false) { cfg in
                cfg.ttsSpeakCommand = nil
                cfg.ttsCommandConfirmedHash = nil
                cfg.ttsCommandPendingConfirmation = false
                if cfg.ttsSpeakUrl == nil {
                    cfg = cfg.settingVoiceMode(.off)
                }
            }
            try? dependencies.trustStore.clearRecord()
            pushSync(configLoad: nil, rescanStatuses: false)

        case .performCopyDiagnostics:
            let report = formattedDiagnostics()
            let ok: Bool
            if let copier = dependencies.onCopyToClipboard {
                ok = copier(report)
            } else {
                let pb = NSPasteboard.general
                pb.clearContents()
                ok = pb.setString(report, forType: .string)
            }
            if ok {
                dispatch(.diagnosticsCopied)
            } else {
                let msg = state.language == .zh ? "复制诊断信息失败。" : "Failed to copy diagnostics."
                dispatch(.setActionError(msg))
            }

        case .performUninstallAll:
            let batch = dependencies.hookInstaller.uninstallAll()
            dependencies.onUninstallAllCompleted?(batch)
            if batch.succeeded {
                dispatch(.uninstallAllFinished(errorMessage: nil))
            } else {
                let err = batch.errorMessage ?? (state.language == .zh ? "部分 Hook 卸载失败，请查看诊断信息。" : "Some hooks could not be uninstalled. Check diagnostics.")
                dispatch(.uninstallAllFinished(errorMessage: err))
            }
            refresh()

        case .performResetAllState:
            if let resetter = dependencies.onResetAllState {
                switch resetter() {
                case .success:
                    dispatch(.resetAllStateFinished(errorMessage: nil))
                    refresh()
                case .failure(let error):
                    dispatch(.resetAllStateFinished(errorMessage: error.localizedDescription))
                }
            } else {
                dispatch(.resetAllStateFinished(errorMessage: nil))
                refresh()
            }

        case .setPixelParticlesEnabled(let enabled):
            _ = setPixelParticlesEnabled(enabled)

        case .setAnimationActivity(let level):
            _ = setAnimationActivity(level)

        case .previewSkin(let target, let packId):
            dependencies.onPreviewSkin?(target, packId)

        case .cancelSkinPreview(let target, let restorePackId):
            dependencies.onCancelSkinPreview?(target, restorePackId)

        case .commitSkin(let target, let packId):
            switch target {
            case .orcaBot(let botId):
                if setOrcaBotSkin(for: botId, to: packId) {
                    dispatch(.skinSaveSucceeded(target: target, packId: packId))
                } else {
                    let msg = state.actionErrorMessage
                        ?? (state.language == .zh ? "保存形象失败。" : "Failed to save skin.")
                    dispatch(.skinSaveFailed(message: msg))
                }
            case .harness(let harness):
                dependencies.onIntentObserver?(.selectSkin(harness: harness, packId: packId))
                let ok = writeConfigUpdate { cfg in
                    cfg = cfg.settingHarnessPet(for: harness, to: packId)
                }
                if ok {
                    dispatch(.skinSaveSucceeded(target: target, packId: packId))
                    pushSync(configLoad: nil, rescanStatuses: false)
                } else {
                    let msg = state.actionErrorMessage
                        ?? (state.language == .zh ? "保存形象失败。" : "Failed to save skin.")
                    dispatch(.skinSaveFailed(message: msg))
                }
            }
        }
    }

    private func handleIntent(_ intent: SettingsIntent) {
        switch intent {
        case .selectSkin(let harness, let packId):
            writeConfigUpdate { cfg in
                cfg = cfg.settingHarnessPet(for: harness, to: packId)
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .setProxyBot(let harness, let botId):
            writeConfigUpdate { cfg in
                cfg = cfg.settingProxyBot(for: harness, to: botId)
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .setPinnedAlwaysVisible(let harness, let pinned):
            writeConfigUpdate { cfg in
                cfg = cfg.pinning(botId: harness.rawValue, pinned: pinned)
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .setOrcaSplitNamedBots(let split):
            dependencies.onSetOrcaSplitNamedBots?(split)

        case .setFollowHostApps(let follow):
            writeConfigUpdate { cfg in
                let mode: DisplayMode = follow ? .follow : .desktop
                cfg.displayMode = mode
                cfg.hostMode = mode.defaultHostMode
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .setAlerts(let asking, let done):
            writeConfigUpdate { cfg in
                cfg.askingSoundEnabled = asking
                cfg.doneSoundEnabled = done
            }
            pushSync(configLoad: nil, rescanStatuses: false)

        case .setVoice(let selection):
            switch selection {
            case .off:
                writeConfigUpdate { cfg in
                    cfg = cfg.settingVoiceMode(.off)
                }
                pushSync(configLoad: nil, rescanStatuses: false)
            case .system:
                writeConfigUpdate { cfg in
                    cfg = cfg.settingVoiceMode(.system)
                }
                pushSync(configLoad: nil, rescanStatuses: false)
            case .custom:
                // Handled by validated `.saveCustomVoiceURL` / `.savePendingCustomVoiceCommand` effects.
                break
            }

        case .setLaunchAtLogin(let enabled):
            guard dependencies.launchAtLogin.currentState.canToggle else {
                dispatch(.launchAtLoginUpdated(state: .managedByLaunchAgent, errorMessage: nil))
                return
            }
            let res = dependencies.launchAtLogin.setEnabled(enabled)
            dispatch(.launchAtLoginUpdated(state: res.state, errorMessage: res.errorMessage))

        case .openConfigFile:
            let ok = openURL(dependencies.configStore.fileURL)
            if !ok {
                let msg = state.language == .zh ? "无法打开配置文件。" : "Could not open config.json."
                dispatch(.setActionError(msg))
            }

        case .openPetsDirectory:
            let raw = latestConfig.petsDirs.first ?? "~/.config/orca-pet-stage/pets"
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            let ok = openURL(url)
            if !ok {
                let msg = state.language == .zh ? "无法打开素材目录。" : "Could not open pet assets folder."
                dispatch(.setActionError(msg))
            }

        case .previewIntegration, .applyIntegration, .uninstallIntegration,
             .copyDiagnostics, .uninstallAllIntegrations, .resetAllState:
            // Handled via dedicated side effects above to keep single execution path.
            break
        }
    }

    // MARK: - Integration Preview / Apply

    private func loadIntegrationPreview(harness: HarnessID, operation: IntegrationOperation) {
        let installer = dependencies.hookInstaller
        do {
            let plan: IntegrationPlan
            switch operation {
            case .install:
                plan = try installer.previewInstall(for: harness)
            case .uninstall:
                plan = try installer.previewUninstall(for: harness)
            }
            let bridgeDetected = (harness == .deepseekHarness) ? installer.detectStatus(for: harness).bridgeDetected : nil
            dispatch(.integrationPreviewLoaded(plan: plan, bridgeDetected: bridgeDetected))
        } catch {
            dispatch(.integrationPreviewFailed(harness: harness, message: "\(error)"))
        }
    }

    private func applyIntegrationPlan(_ plan: IntegrationPlan) {
        do {
            let result = try dependencies.hookInstaller.apply(planId: plan.planId)
            dependencies.onIntegrationDidChange?(result)
            dispatch(.integrationApplyFinished(result: result))
            refresh()
        } catch {
            let failed = IntegrationApplyResult(
                planId: plan.planId,
                harness: plan.harness,
                operation: plan.operation,
                applied: false,
                connectionState: .error,
                errorMessage: "\(error)"
            )
            dispatch(.integrationApplyFinished(result: failed))
            refresh()
        }
    }

    // MARK: - Config Writes & Revision-Bound TTS Trust Confirmation

    @discardableResult
    private func writeConfigUpdate(
        expectation: RevisionExpectation = .any,
        allowRebindTrust: Bool = true,
        _ transform: (inout StageConfig) -> Void
    ) -> Bool {
        let previousLoad = dependencies.configStore.loadResult()
        let previousRev = previousLoad.revision
        let previousCmd = previousLoad.config.ttsSpeakCommand
        let wasTrusted = dependencies.trustStore.isTrusted(command: previousCmd, configRevision: previousRev)

        do {
            let result = try dependencies.configStore.update(expectation: expectation, transform)
            latestConfig = result.config
            latestConfigRevision = result.revision
            if allowRebindTrust, wasTrusted, result.config.ttsSpeakCommand == previousCmd {
                dependencies.trustStore.rebindRevisionIfCommandUnchanged(
                    previousRevision: previousRev,
                    newRevision: result.revision,
                    command: previousCmd,
                    nowMs: dependencies.nowMs()
                )
            }
            dependencies.onConfigDidChange?(result.config, result.revision)
            dispatch(.setActionError(nil))
            return true
        } catch {
            let msg = state.language == .zh
                ? "保存配置失败：\(error)"
                : "Failed to save config: \(error)"
            dispatch(.setActionError(msg))
            return false
        }
    }

    private func confirmPendingTTSCommandOnDisk(command: String, expectedRevision: FileRevision) {
        guard case .success(let validated) = TTSCommandValidator.validateCommand(command) else {
            let msg = state.language == .zh ? "命令未通过安全校验。" : "Command failed security validation."
            dispatch(.setActionError(msg))
            refresh()
            return
        }

        do {
            // Re-verify exact displayed revision inside the file lock before marking confirmed.
            let writeResult = try dependencies.configStore.update(expectation: .matches(expectedRevision)) { cfg in
                guard cfg.ttsSpeakCommand == command else {
                    return
                }
                cfg = cfg.confirmingTTSCommand()
            }
            guard writeResult.config.ttsSpeakCommand == command else {
                let msg = state.language == .zh
                    ? "配置文件中的命令已变化，请重新审阅。"
                    : "The command in config.json changed. Review it again before confirming."
                dispatch(.setActionError(msg))
                refresh()
                return
            }

            let record = TTSCommandTrustRecord(
                commandSHA256: validated.sha256,
                configRevision: writeResult.revision,
                confirmedAtMs: dependencies.nowMs()
            )
            try dependencies.trustStore.saveRecord(record)
            latestConfig = writeResult.config
            latestConfigRevision = writeResult.revision
            dependencies.onConfigDidChange?(writeResult.config, writeResult.revision)
            dispatch(.setActionError(nil))
            refresh()
        } catch {
            let msg = state.language == .zh
                ? "确认失败（文件可能已变更）：\(error)"
                : "Confirmation rejected (file may have changed): \(error)"
            dispatch(.setActionError(msg))
            refresh()
        }
    }

    // MARK: - Sync Helpers

    private func pushSync(configLoad: ConfigLoadResult?, rescanStatuses: Bool) {
        if rescanStatuses {
            var map: [HarnessID: HookToolStatus] = [:]
            for status in dependencies.hookInstaller.detectAllStatuses() {
                map[status.harness] = status
            }
            latestStatuses = map
        }

        var skinInfo: [HarnessID: SettingsHarnessSkinInfo] = [:]
        for harness in HarnessID.sevenTools {
            let resolved = dependencies.petResolver.resolveHarness(
                for: harness,
                config: latestConfig,
                orcaBotRegistry: dependencies.botRegistry
            )
            let autoResolved: HarnessPetResolution
            if latestConfig.selectedHarnessPet(for: harness) == nil {
                autoResolved = resolved
            } else {
                let autoConfig = latestConfig.settingHarnessPet(for: harness, to: nil)
                autoResolved = dependencies.petResolver.resolveHarness(
                    for: harness,
                    config: autoConfig,
                    orcaBotRegistry: dependencies.botRegistry
                )
            }
            skinInfo[harness] = SettingsHarnessSkinInfo(
                assignedPackId: resolved.assignedPetPackId,
                assignedSelectionId: resolved.assignedSelectionId,
                assignedPetName: resolved.assignedPetName,
                autoResolvedPetName: autoResolved.assignedPetName,
                isProcedural: resolved.isProcedural,
                accentColorHex: resolved.accentColorHex
            )
        }

        let orcaRoster = buildOrcaBotRoster()
        let bindingResolutions = PetPackBindingResolver.resolve(
            resolver: dependencies.petResolver,
            config: latestConfig,
            botRegistry: dependencies.botRegistry
        )
        let managedPacks = buildManagedPetPacks(
            orcaRoster: orcaRoster,
            bindingResolutions: bindingResolutions
        )
        let proxyBots = orcaRoster.map {
            ProxyBotOption(id: $0.entityId, displayName: $0.displayName)
        }
        let trusted = dependencies.trustStore.isTrusted(
            command: latestConfig.ttsSpeakCommand,
            configRevision: latestConfigRevision
        )
        let configErr = configLoad?.error.map { "\($0)" }

        let orcaAppInstalled = dependencies.orcaAppInstalledProvider?()
            ?? dependencies.appIconProvider.resolveDescriptor(for: .orca).isNativeApp

        hasPendingSnapshotSync = false

        let effects = SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: latestSnapshot,
                config: latestConfig,
                configRevision: latestConfigRevision,
                configError: configErr,
                statuses: latestStatuses,
                skinInfoByHarness: skinInfo,
                proxyBots: proxyBots,
                ttsCommandTrusted: trusted,
                launchAtLoginState: dependencies.launchAtLogin.currentState,
                nowMs: dependencies.nowMs(),
                orcaAppInstalled: orcaAppInstalled,
                orcaBotRoster: orcaRoster,
                managedPetPacks: managedPacks
            )
        )
        for effect in effects {
            execute(effect)
        }
    }

    private func openURL(_ url: URL) -> Bool {
        if let opener = dependencies.onOpenFile {
            return opener(url)
        }
        return NSWorkspace.shared.open(url)
    }

    private func invalidateThumbnailCacheIfNeeded() {
        let version = dependencies.petResolver.discoveryVersion
        guard version != lastPackSignatureDiscoveryVersion else { return }
        lastPackSignatureDiscoveryVersion = version
        let packs = dependencies.petResolver.discovery.packs
        let signature = packs.map {
            "\($0.source)|\($0.id)|\($0.selectionId)|\($0.bundlePath)"
        }.sorted().joined(separator: "|")
        if signature != lastPackSignature {
            lastPackSignature = signature
            thumbnailCache.removeAll()
            thumbnailOrder.removeAll()
        }
    }

    private func cacheThumbnail(_ image: NSImage?, forKey key: String) {
        guard let image else { return }
        if thumbnailCache[key] == nil {
            if thumbnailOrder.count >= Self.maxThumbnailCacheEntries {
                let evicted = thumbnailOrder.removeFirst()
                thumbnailCache.removeValue(forKey: evicted)
            }
            thumbnailOrder.append(key)
        }
        thumbnailCache[key] = image
    }

    private static func makeNearestNeighborThumbnail(from pack: LoadedPetPack, targetSize: CGFloat = 44) -> NSImage? {
        guard let frame = pack.frame(for: .idle, index: 0) else { return nil }
        let w = Int(targetSize)
        let h = Int(targetSize)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(cgImage: frame, size: NSSize(width: targetSize, height: targetSize))
        }
        ctx.interpolationQuality = .none
        let srcW = CGFloat(frame.width)
        let srcH = CGFloat(frame.height)
        let scale = min(targetSize / max(1, srcW), targetSize / max(1, srcH))
        let drawW = (srcW * scale).rounded()
        let drawH = (srcH * scale).rounded()
        let drawX = ((targetSize - drawW) / 2.0).rounded()
        let drawY = ((targetSize - drawH) / 2.0).rounded()
        ctx.draw(frame, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
        guard let cg = ctx.makeImage() else {
            return NSImage(cgImage: frame, size: NSSize(width: targetSize, height: targetSize))
        }
        return NSImage(cgImage: cg, size: NSSize(width: targetSize, height: targetSize))
    }

    private func makeFallbackSnapshot() -> Snapshot {
        Snapshot(
            generatedAtMs: dependencies.nowMs(),
            runtimeState: state.runtimeState,
            pausedUntilMs: state.pausedUntilMs,
            visible: true,
            visibilityReason: "settings",
            language: state.language,
            harnesses: [],
            orcaSplitNamedBots: state.orcaSplitNamedBots,
            diagnostics: DiagnosticsSummary(
                tokenHealth: state.tokenHealth,
                uptimeSec: 0,
                configPathDisplay: state.configPathDisplay,
                petAssetsCount: dependencies.petResolver.discoveredPackIds.count,
                usingProceduralFallback: dependencies.petResolver.discoveredPackIds.isEmpty,
                lastConfigError: state.configErrorMessage
            )
        )
    }
}
