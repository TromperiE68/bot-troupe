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

// MARK: - Injectable Dependencies

public struct SettingsDependencies {
    public let configStore: ConfigStore
    public let hookInstaller: HookInstaller
    public let trustStore: TTSCommandTrustStoring
    public let petResolver: PetResolver
    public let botRegistry: BotRegistry
    public let launchAtLogin: LaunchAtLoginControlling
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

    public init(
        configStore: ConfigStore,
        hookInstaller: HookInstaller,
        trustStore: TTSCommandTrustStoring = LocalTTSCommandTrustStore(),
        petResolver: PetResolver,
        botRegistry: BotRegistry,
        launchAtLogin: LaunchAtLoginControlling = SMAppServiceLaunchAtLoginController(),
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
        onIntentObserver: ((SettingsIntent) -> Void)? = nil
    ) {
        self.configStore = configStore
        self.hookInstaller = hookInstaller
        self.trustStore = trustStore
        self.petResolver = petResolver
        self.botRegistry = botRegistry
        self.launchAtLogin = launchAtLogin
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

    @Published public private(set) var state = SettingsViewState()

    public let dependencies: SettingsDependencies
    private var latestStatuses: [HarnessID: HookToolStatus] = [:]
    private var latestConfig: StageConfig = .default
    private var latestConfigRevision: FileRevision?
    private var latestSnapshot: Snapshot?
    private var thumbnailCache: [String: NSImage] = [:]
    private var thumbnailOrder: [String] = []
    private var lastPackSignature: String = ""

    public init(dependencies: SettingsDependencies) {
        self.dependencies = dependencies
        self.latestSnapshot = dependencies.snapshotProvider()
        refresh()
    }

    // MARK: - Public Integration API (for Slice 13 StageController)

    public func openWindowState(tab: SettingsTab = .pets, focusHarness: HarnessID? = nil) {
        dispatch(.openWindow(tab: tab, focusHarness: focusHarness))
        refresh()
    }

    public func updateSnapshot(_ snapshot: Snapshot) {
        latestSnapshot = snapshot
        pushSync(configLoad: nil, rescanStatuses: false)
    }

    public func refresh(snapshot: Snapshot? = nil) {
        if let snapshot {
            latestSnapshot = snapshot
        } else if let provided = dependencies.snapshotProvider() {
            latestSnapshot = provided
        }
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
            launchAtLoginState: dependencies.launchAtLogin.currentState
        )
    }

    // MARK: - Thumbnail Rendering (Crisp Nearest-Neighbor, Dynamically Cached)

    public func currentThumbnail(for harness: HarnessID) -> NSImage? {
        let key = "current|\(harness.rawValue)|\(latestConfig.selectedHarnessPet(for: harness) ?? "auto")|\(latestConfig.selectedHarnessColor(for: harness) ?? "")|\(latestConfig.proxyBot(for: harness) ?? "none")"
        if let cached = thumbnailCache[key] {
            return cached
        }
        let res = dependencies.petResolver.resolveHarness(
            for: harness,
            config: latestConfig,
            orcaBotRegistry: dependencies.botRegistry
        )
        let image = Self.makeNearestNeighborThumbnail(from: res.pack)
        cacheThumbnail(image, forKey: key)
        return image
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

    public func requestUninstallAllConfirmation() {
        let affected = latestStatuses.values
            .filter { $0.configInstalled || $0.hookEntries > 0 || $0.connection.state != .notConnected }
            .map { $0.configPathDisplay }
            .sorted()
        dispatch(.requestUninstallAll(affectedPaths: affected))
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
            let autoConfig = latestConfig.settingHarnessPet(for: harness, to: nil)
            let autoResolved = dependencies.petResolver.resolveHarness(
                for: harness,
                config: autoConfig,
                orcaBotRegistry: dependencies.botRegistry
            )
            skinInfo[harness] = SettingsHarnessSkinInfo(
                assignedPackId: resolved.assignedPetPackId,
                assignedSelectionId: resolved.assignedSelectionId,
                assignedPetName: resolved.assignedPetName,
                autoResolvedPetName: autoResolved.assignedPetName,
                isProcedural: resolved.isProcedural,
                accentColorHex: resolved.accentColorHex
            )
        }

        let proxyBots = dependencies.botRegistry.orcaNamedBotProfiles(config: latestConfig).map {
            ProxyBotOption(id: $0.id, displayName: $0.displayName)
        }
        let trusted = dependencies.trustStore.isTrusted(
            command: latestConfig.ttsSpeakCommand,
            configRevision: latestConfigRevision
        )
        let configErr = configLoad?.error.map { "\($0)" }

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
                nowMs: dependencies.nowMs()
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
        let ids = dependencies.petResolver.discoveredPackIds.sorted().joined(separator: "|")
        if ids != lastPackSignature {
            lastPackSignature = ids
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
