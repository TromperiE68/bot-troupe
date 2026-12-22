import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

/// Thin adapter delegating Settings' `LaunchAtLoginControlling` to `AppDelegate.loginController`
/// so the app has exactly one runtime `SMAppService.mainApp` control source.
private final class AppDelegateLoginControllerAdapter: LaunchAtLoginControlling {
    private weak var loginController: LoginController?
    private let languageProvider: () -> StageLanguage

    init(loginController: LoginController, languageProvider: @escaping () -> StageLanguage) {
        self.loginController = loginController
        self.languageProvider = languageProvider
    }

    var currentState: LaunchAtLoginState {
        guard let loginController else { return .error }
        return Self.map(snapshot: loginController.refresh())
    }

    func setEnabled(_ enabled: Bool) -> (state: LaunchAtLoginState, errorMessage: String?) {
        guard let loginController else { return (.error, nil) }
        let result = loginController.setEnabled(enabled)
        let mapped = Self.map(snapshot: result.snapshot)
        if mapped == .managedByLaunchAgent {
            return (.managedByLaunchAgent, nil)
        }
        let errorText = result.snapshot.lastError?.localizedMessage(language: languageProvider())
        return (mapped, errorText)
    }

    private static func map(snapshot: LoginItemSnapshot) -> LaunchAtLoginState {
        // Keep `.enabled` interactive when LaunchAgent + SMAppService are both active so the user can disable the duplicate login item.
        if (snapshot.isManagedByLaunchAgent || snapshot.lastError == .managedByLaunchAgent) && !snapshot.canToggle {
            return .managedByLaunchAgent
        }
        switch snapshot.status {
        case .enabled: return .enabled
        case .notRegistered: return .disabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        case .unknown: return .error
        }
    }
}

private final class WeakStageControllerRef: @unchecked Sendable {
    weak var value: StageController?

    init(_ value: StageController) {
        self.value = value
    }
}

final class StageController: PetSpriteViewDelegate {
    static let versionString = "1.1.0"
    private static let orcaSplitStorageKey = "orca_split_named_bots"

    let startedAt: Double = Date().timeIntervalSince1970
    let port: UInt16

    private let isIsolatedMode: Bool
    private let configStore: ConfigStore
    private let stateStore: PetStateStore
    private let authTokenManager: AuthTokenManager
    private let hookInstaller: HookInstaller
    private let trustStore: LocalTTSCommandTrustStore
    private let liveTrustValidator: @Sendable (String) -> Bool
    private let botRegistry: BotRegistry
    private let petResolver: PetResolver
    private let sessionStore: SessionStore
    private let stateMachine: StageStateMachine
    private let windowTracker: OrcaWindowTracker
    private let ttsClient: TTSClient
    private let ttsSpeaker: TTSSpeaker
    private let alertSoundPlayer: AlertSoundPlayer
    private let interactionOverlay: InteractionOverlayPanel
    private let httpServer: LocalHTTPServer
    private var routeDispatcher: StageRouteDispatcher?
    private let structuredWorkerReader: OrcaStructuredWorkerReader?
    private let structuredWorkerDataDirOverridden: Bool
    private let structuredWorkerQueue = DispatchQueue(label: "orca-pet-stage.structured-worker-poll", qos: .utility)
    private var structuredWorkerTimer: DispatchSourceTimer?
    private let structuredWorkerPollGate = OrcaStructuredWorkerPollGate()
    private let interactionAuditBuffer = InteractionAuditBuffer()
    private let adapterRegistry: AdapterRegistry
    private var orcaInboxAdapter: OrcaInboxAdapter?
    private let orcaInboxQueue = DispatchQueue(label: "orca-pet-stage.inbox-poll", qos: .utility)
    private var orcaInboxTimer: DispatchSourceTimer?

    private var statusMenu: StatusMenuController?
    private var ownsStatusMenu: Bool = false
    private var settingsModel: SettingsModel?
    private var settingsWindowController: SettingsWindowController?
    private var hookObserverToken: UUID?
    private var wakeObserver: NSObjectProtocol?

    private var persistedStateMirror: PersistedStageState
    private var latestSnapshot: Snapshot
    private var latestDisplayDecision: StageDisplayDecision?
    private var detectedHarnesses: Set<HarnessID> = []
    private var detectedUnconnectedHarnesses: [HarnessID] = []
    private let orcaAppInstalledProvider: () -> Bool = {
        HarnessAppIconCatalog.isAppInstalled(for: .orca, locator: WorkspaceHarnessAppLocator())
    }
    private var lastConfigError: String?
    private var lastTokenHealth: TokenHealth
    private var orcaSplitNamedBots: Bool
    private var isRefreshingProjection: Bool = false
    private var snapshotRefreshScheduled: Bool = false
    private var isStarted: Bool = false

    private var petWindows: [String: PetWindowPair] = [:]
    private let previewCoordinator = StagePreviewCoordinator()
    private var previewWindowPair: PetWindowPair?
    private var previewWindowEntityId: String?
    private var previewExpiryTimer: DispatchSourceTimer?
    private var previewAnimationTimer: DispatchSourceTimer?
    private var previewFrameIndex: Int = 0
    private var previewFrameElapsed: Double = 0.0
    private var previewLastTickTime: Double = 0.0
    private var renderTimer: DispatchSourceTimer?
    private var pauseExpiryTimer: DispatchSourceTimer?
    private var optionPassthroughTimer: DispatchSourceTimer?
    private var crosspetTimer: DispatchSourceTimer?
    private var currentRenderIntervalMs: Int = 110
    private var lastTickTime: Double = Date().timeIntervalSince1970
    private var isStageVisible: Bool = false
    private var isFullscreenHidden: Bool = false
    private var isOptionPassthroughActive: Bool = false
    private var lastOrcaAppKitFrame: CGRect = CGRect(x: 100, y: 100, width: 1280, height: 760)
    private var lastScreenFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    private var draggingBotId: String?
    private var frozenStationaryPositionsDuringDrag: [String: CGPoint] = [:]
    private var lastResolvedPositionsByBot: [String: CGPoint] = [:]
    private var isMenuOpen: Bool = false
    private var smoothedPeekOffsetByBot: [String: Double] = [:]
    private var lastCrosspetSignatureByBot: [String: String] = [:]
    private var transientFocusNotices: [String: (text: String, expiresAt: Double)] = [:]
    private let assetReloadQueue = DispatchQueue(label: "com.local.orca-pet-stage.asset-reload", qos: .userInitiated)
    private var lastOverlayHadLinks: Bool = false

    init() {
        let env = ProcessInfo.processInfo.environment
        self.isIsolatedMode = (env["ORCA_PET_STAGE_ISOLATED"] == "1")
        let envPort = env["ORCA_PET_STAGE_PORT"].flatMap { UInt16($0) }
        self.port = envPort ?? StageProtocol.defaultPort

        if !isIsolatedMode {
            let logURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/orca-pet-stage.log")
            FilePermissions.hardenExistingFile(logURL)
        }

        // First-launch resource deployment & helper health verification (never toggles runtime login items).
        do {
            let resourceCfg = try ResourceInstallerConfig.fromEnvironment(env, bundle: .main)
            let resourceInstaller = ResourceInstaller(config: resourceCfg)
            let report = try resourceInstaller.ensureResourcesAndReport(
                migrateLegacyAgent: true,
                enableLoginItem: nil
            )
            fputs("[OrcaPetStage] Resource deployment outcome: \(report.outcome.rawValue)\n", stderr)
            let health = resourceInstaller.verifyCoLocatedHelperHealth()
            if !health.ok {
                fputs("[OrcaPetStage] Helper health warnings: \(health.issues.joined(separator: "; "))\n", stderr)
            }
        } catch {
            fputs("[OrcaPetStage] Resource installer skipped: \(error)\n", stderr)
        }

        // Dual-store v1 -> v2 migration before constructing SessionStore or StageStateMachine.
        self.configStore = ConfigStore()
        self.stateStore = PetStateStore()
        let configMigration = configStore.loadAndMigrateIfNeeded()
        let stateMigration = stateStore.loadAndMigrateIfNeeded()
        let initialConfig = configMigration.config
        self.persistedStateMirror = EntityKeyBridge.sanitizePersistedState(stateMigration.state)
        self.lastConfigError = Self.statusErrorMessage(configMigration.status)
            ?? Self.statusErrorMessage(stateMigration.status)

        self.orcaSplitNamedBots = Self.extractOrcaSplitNamedBots(from: initialConfig)

        self.authTokenManager = AuthTokenManager()
        let authToken = authTokenManager.loadOrCreateToken()
        self.lastTokenHealth = authTokenManager.tokenHealth()

        let installer = HookInstaller(config: HookInstallerConfig())
        self.hookInstaller = installer
        self.adapterRegistry = AdapterRegistry(
            standaloneHookStatusProvider: { [weak installer] provider in
                installer?.standaloneHookInstallState(forProvider: provider) ?? .unknown
            }
        )
        self.trustStore = LocalTTSCommandTrustStore()
        self.liveTrustValidator = TTSCommandAuthorization.makeLiveTrustValidator(
            configStore: configStore,
            trustStore: trustStore
        )

        self.botRegistry = BotRegistry()
        let discovery = PetAssetLoader.discoverForStage(config: initialConfig, bundle: .main)
        self.petResolver = PetResolver(discovery: discovery)

        let discoveredBotsCount = botRegistry.discoveredProfiles(config: initialConfig).count
        fputs("[OrcaPetStage] Discovered \(discoveredBotsCount) bot(s) and \(discovery.loadedCount) pet pack(s)\n", stderr)
        if !discovery.errors.isEmpty {
            fputs("[OrcaPetStage] Pet load warnings: \(discovery.errors)\n", stderr)
        }

        let initialNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let placeholderDiagnostics = DiagnosticsSummary(
            port: port,
            tokenHealth: lastTokenHealth,
            uptimeSec: 0.0,
            configPathDisplay: PathRedactor.redact(configStore.fileURL.path),
            petAssetsCount: discovery.loadedCount,
            usingProceduralFallback: discovery.loadedCount == 0,
            lastConfigError: lastConfigError
        )
        let initialNow = Date().timeIntervalSince1970
        let initialRuntime = Self.runtimeState(for: initialConfig, now: initialNow)
        let initialVisibilityReason: String = {
            switch initialRuntime {
            case .paused: return "paused"
            case .disabled: return "disabled"
            case .running: return "starting"
            }
        }()
        self.latestSnapshot = Snapshot(
            generatedAtMs: initialNowMs,
            runtimeState: initialRuntime,
            pausedUntilMs: Self.pausedUntilMs(for: initialConfig),
            visible: false,
            visibilityReason: initialVisibilityReason,
            language: initialConfig.language,
            harnesses: [],
            orcaSplitNamedBots: orcaSplitNamedBots,
            diagnostics: placeholderDiagnostics
        )

        self.sessionStore = SessionStore(
            initialOrcaSplitNamedBots: orcaSplitNamedBots,
            callbackQueue: .main
        )
        self.stateMachine = StageStateMachine(
            config: initialConfig,
            stageWidth: 1280.0,
            registry: botRegistry,
            stateStore: stateStore
        )

        self.windowTracker = OrcaWindowTracker()
        self.ttsClient = TTSClient(
            statusURLString: initialConfig.effectiveTTSStatusURL(),
            allowNonLoopback: initialConfig.allowNonLoopbackTts
        )
        // Always bind TTSSpeaker to dynamic revision-bound trustValidator; never rely on static booleans.
        self.ttsSpeaker = TTSSpeaker(
            speakURLString: initialConfig.effectiveTTSSpeakURL(),
            speakCommand: initialConfig.ttsSpeakCommand,
            allowNonLoopback: initialConfig.allowNonLoopbackTts,
            voiceMode: initialConfig.effectiveVoiceMode,
            commandConfirmedByUser: false,
            trustValidator: liveTrustValidator
        )
        self.alertSoundPlayer = AlertSoundPlayer()
        self.interactionOverlay = InteractionOverlayPanel()
        self.httpServer = LocalHTTPServer(port: port, authToken: authToken)

        let explicitOrcaDataDir = env["ORCA_PET_STAGE_ORCA_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitBotsDir = env["ORCA_PET_STAGE_ORCA_BOTS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBotsDir: URL = {
            if let explicitBotsDir, !explicitBotsDir.isEmpty {
                return URL(fileURLWithPath: explicitBotsDir, isDirectory: true)
            }
            return OrcaStructuredWorkerReader.defaultBotsDir()
        }()
        if let explicitOrcaDataDir, !explicitOrcaDataDir.isEmpty {
            self.structuredWorkerDataDirOverridden = true
            self.structuredWorkerReader = OrcaStructuredWorkerReader(
                orcaDataDir: URL(fileURLWithPath: explicitOrcaDataDir, isDirectory: true),
                botsDir: resolvedBotsDir
            )
        } else if isIsolatedMode {
            self.structuredWorkerDataDirOverridden = false
            self.structuredWorkerReader = nil
        } else {
            self.structuredWorkerDataDirOverridden = false
            self.structuredWorkerReader = OrcaStructuredWorkerReader(
                orcaDataDir: OrcaStructuredWorkerReader.defaultOrcaDataDir(),
                botsDir: resolvedBotsDir
            )
        }

        let explicitOrcaCLI = env["ORCA_PET_STAGE_ORCA_CLI"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isIsolatedMode || (explicitOrcaCLI?.isEmpty == false) {
            let cursorURL: URL? = isIsolatedMode ? nil : OrcaInboxCursorStore.defaultURL()
            self.orcaInboxAdapter = OrcaInboxAdapter(
                cliRunner: SystemOrcaCLIRunner(environment: env),
                cursorStore: OrcaInboxCursorStore(fileURL: cursorURL),
                auditBuffer: self.interactionAuditBuffer,
                deliver: { [weak self] event in
                    DispatchQueue.main.sync { self?.handleInboxInteraction(event) ?? false }
                }
            )
        } else {
            self.orcaInboxAdapter = nil
        }

        let smRef = stateMachine
        let registryRef = botRegistry
        let resolverRef = petResolver
        self.stateMachine.setFrameDurationsProvider { [weak smRef] botId, anim in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            let extKey = smRef?.preferredExtendedKey(for: botId)
            return pack.durations(for: anim, preferredExtendedKey: extKey)
        }
        self.stateMachine.setExtendedFrameDurationsProvider { [weak smRef] botId, extKey in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            guard let normalized = PetAssetLoader.normalizeExtendedAnimationKey(extKey),
                  let durs = pack.extendedDurationsByAnimation[normalized],
                  !durs.isEmpty else {
                return nil
            }
            return durs
        }
        self.stateMachine.setShouldLoopProvider { [weak smRef] botId, anim, extKey in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            return pack.shouldLoop(for: anim, preferredExtendedKey: extKey)
        }
        self.stateMachine.setHasExtendedAnimationProvider { [weak smRef] botId, extKey in
            guard let extKey else { return false }
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            return pack.hasExtendedAnimation(extKey)
        }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        let now = Date().timeIntervalSince1970

        // 1. Register HookInstaller observer and recover connection generations in SessionStore BEFORE opening HTTP.
        let weakControllerRef = WeakStageControllerRef(self)
        hookObserverToken = hookInstaller.addConnectionObserver { event in
            if Thread.isMainThread {
                weakControllerRef.value?.handleHookConnectionEvent(event)
            } else {
                DispatchQueue.main.async {
                    weakControllerRef.value?.handleHookConnectionEvent(event)
                }
            }
        }
        recoverExistingHookConnections()
        registerOrcaBridgeIfNeeded(now: now)

        // 2. Wire shared pure HTTP route dispatcher (zero legacy /config write, /simulate, /reload, or /pet/action).
        let dispatcher = StageRouteDispatcher(
            port: port,
            authToken: authTokenManager.loadValidToken() ?? httpServer.authToken,
            version: Self.versionString,
            sessionStore: sessionStore,
            snapshotContextProvider: { [weak self] in
                guard let self else { return .default }
                return self.buildSnapshotContext(now: Date().timeIntervalSince1970)
            },
            onVerifiedHandshake: { [weak self] harness, connectionId, occurredAtMs in
                guard let self else { return }
                _ = self.hookInstaller.recordVerifiedHandshake(
                    harness: harness,
                    connectionId: connectionId,
                    eventOccurredAtMs: occurredAtMs
                )
            },
            onOpenSettings: { [weak self] in
                guard let self else { return false }
                if let appDelegate = NSApp?.delegate as? AppDelegate {
                    appDelegate.lifecycle.handleOpenSettings(tab: .pets, focusHarness: nil)
                } else {
                    self.presentSettingsWindow(tab: .pets, focusHarness: nil)
                }
                return true
            },
            onSetOrcaPresentation: { [weak self] split in
                guard let self else {
                    return .failure(HTTPErrorDetail(statusCode: 503, statusText: "Service Unavailable", code: "shutting_down"))
                }
                return self.applyOrcaPresentation(split: split, now: Date().timeIntervalSince1970)
            },
            onSnapshotUpdated: { [weak self] _, eventNow in
                self?.syncFromSessionStore(emitSoundAlerts: true, now: eventNow)
            },
            nowProvider: { Date().timeIntervalSince1970 },
            allowInteractionsProvider: { [weak self] in
                self?.stateMachine.config.interactionEffectsEnabled ?? true
            },
            interactionAuditBuffer: interactionAuditBuffer,
            adapterRegistry: adapterRegistry
        )
        self.routeDispatcher = dispatcher

        httpServer.requestHandler = { [weak dispatcher] req, reply in
            guard let dispatcher else {
                reply(.error("shutting_down", statusCode: 503, statusText: "Service Unavailable"))
                return
            }
            reply(.from(dispatcher.handle(req)))
        }

        // 3. Wire window tracker & system wake observer.
        windowTracker.onDisplayDecision = { [weak self] decision, screenFrames in
            self?.applyDisplayDecision(decision, screenFrames: screenFrames)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWake()
        }

        // 4. Wire TTS status polling (overlay only; never overrides asking or runs commands).
        ttsClient.onStatus = { [weak self] payload in
            guard let self else { return }
            let t = Date().timeIntervalSince1970
            if let payload {
                self.stateMachine.handleTTSStatus(payload, now: t)
            } else {
                self.stateMachine.handleTTSOffline(now: t)
            }
            self.syncRuntimeState(now: t)
            if self.isStageVisible {
                self.syncAllPetWindows(now: t)
            }
        }

        // 5. Wire native Settings window & single SMAppService controller from AppDelegate.
        initializeSettingsUI()

        // 6. Start hot file watchers (debounced, excludes self-writes, never overwrites corrupt/future versions).
        startFileWatchers()

        // 7. Initial snapshot projection & periodic 1 Hz SessionStore sweep (with lease-expiry sweep outside store lock).
        sessionStore.setLeaseExpirySweeper { [weak self] in
            guard let self else { return false }
            return !self.sweepExpiredAdapterLeases(now: Date().timeIntervalSince1970).isEmpty
        }
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        sessionStore.startPeriodicSweep(intervalSec: 1.0) { [weak self] in
            self?.buildSnapshotContext(now: Date().timeIntervalSince1970) ?? .default
        }

        // 8. Open loopback HTTP server only AFTER pending handshakes are registered.
        do {
            try httpServer.start()
        } catch {
            fputs("[OrcaPetStage] Failed to start HTTP server on 127.0.0.1:\(port): \(error)\n", stderr)
        }

        // 9. Start trackers & optional pollers.
        windowTracker.updateSnapshot(
            latestSnapshot,
            displayMode: stateMachine.config.displayMode,
            enabled: stateMachine.config.enabled || stateMachine.config.paused,
            customHostApps: stateMachine.config.customHostApps,
            hideInFullscreen: stateMachine.config.hideInFullscreen
        )
        windowTracker.start()
        ttsClient.start()
        syncStructuredWorkerPollingState(now: now)
        syncCrossPetTimer()
        syncPauseExpiryTimer(now: now)
        syncRuntimeState(now: now)

        // 10. Attach cleanly to AppDelegate's single StatusMenuController right after launch completes.
        DispatchQueue.main.async { [weak self] in
            self?.attachToStatusMenu()
        }
    }

    func stop() {
        isStarted = false
        clearPreviewOverlay()
        stopRenderTimer()
        stopPauseExpiryTimer()
        stopOptionPassthroughTimer()
        stopCrossPetTimer()
        stopStructuredWorkerPolling(now: Date().timeIntervalSince1970)
        stopOrcaInboxPolling()
        sessionStore.stopPeriodicSweep()
        sessionStore.setLeaseExpirySweeper(nil)
        configStore.stopWatching()
        stateStore.stopWatching()

        if let token = hookObserverToken {
            hookInstaller.removeConnectionObserver(token)
            hookObserverToken = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        httpServer.stop()
        routeDispatcher = nil
        ttsClient.stop()
        ttsSpeaker.stop()
        alertSoundPlayer.stop()
        windowTracker.stop()

        runOnMainActor {
            settingsWindowController?.hide()
            settingsWindowController = nil
            settingsModel = nil
        }

        if ownsStatusMenu {
            statusMenu?.uninstall()
        }
        statusMenu = nil
        ownsStatusMenu = false

        interactionOverlay.orderOut(nil)
        interactionOverlay.close()
        for pair in petWindows.values {
            pair.close()
        }
        petWindows.removeAll()
    }

    // MARK: - Settings UI & Status Menu Integration

    private func runOnMainActor<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated(body)
        }
    }

    private func initializeSettingsUI() {
        let appDelegate = NSApp?.delegate as? AppDelegate
        let loginAdapter: LaunchAtLoginControlling
        if let delegate = appDelegate {
            loginAdapter = AppDelegateLoginControllerAdapter(
                loginController: delegate.loginController,
                languageProvider: { [weak self] in self?.stateMachine.config.language ?? .en }
            )
        } else {
            loginAdapter = NoOpLaunchAtLoginController()
        }

        appDelegate?.settingsPresenter = { [weak self] tab, focusHarness in
            self?.presentSettingsWindow(tab: tab, focusHarness: focusHarness)
        }
        appDelegate?.settingsHider = { [weak self] in
            self?.hideSettingsWindow()
        }

        runOnMainActor {
            let deps = SettingsDependencies(
                configStore: configStore,
                hookInstaller: hookInstaller,
                trustStore: trustStore,
                petResolver: petResolver,
                botRegistry: botRegistry,
                launchAtLogin: loginAdapter,
                orcaAppInstalledProvider: orcaAppInstalledProvider,
                snapshotProvider: { [weak self] in self?.latestSnapshot },
                onConfigDidChange: { [weak self] updatedConfig, _ in
                    self?.applyUpdatedConfigFromSettings(updatedConfig)
                },
                onIntegrationDidChange: { [weak self] _ in
                    self?.refreshHookStatuses()
                    self?.syncFromSessionStore(emitSoundAlerts: false, now: Date().timeIntervalSince1970)
                },
                onUninstallAllCompleted: { [weak self] _ in
                    self?.refreshHookStatuses()
                    self?.syncFromSessionStore(emitSoundAlerts: false, now: Date().timeIntervalSince1970)
                },
                onResumeStage: { [weak self] in
                    self?.handleStageAction(.resume)
                },
                onSetOrcaSplitNamedBots: { [weak self] split in
                    self?.handleStageAction(.setOrcaSplitNamedBots(split: split))
                },
                onFocusHost: { [weak self] target, _ in
                    guard let self else { return }
                    self.handleStageAction(.focusHost(target: target, binding: nil))
                },
                onResetAllState: { [weak self] in
                    guard let self else { return .success(()) }
                    return self.resetAllStageState()
                },
                onPreviewSkin: { [weak self] target, packId in
                    self?.previewPetAppearance(target: target, petPackId: packId)
                },
                onCancelSkinPreview: { [weak self] target, _ in
                    self?.restorePetAppearanceAfterPreview(target: target)
                },
                onPetDiscoveryDidChange: { [weak self] in
                    self?.refreshStageAfterPublishedDiscovery()
                },
                occupiedManagedPackPathsProvider: { [weak self] in
                    self?.occupiedManagedPackPaths() ?? []
                }
            )
            let model = SettingsModel(dependencies: deps)
            let windowController = SettingsWindowController(model: model)
            windowController.onShouldClose = { [weak appDelegate] in
                appDelegate?.lifecycle.handleSettingsWindowShouldClose() ?? true
            }
            self.settingsModel = model
            self.settingsWindowController = windowController
        }
    }

    private func attachToStatusMenu() {
        guard isStarted else { return }
        if let appDelegate = NSApp?.delegate as? AppDelegate, let existing = appDelegate.statusMenu {
            self.statusMenu = existing
            self.ownsStatusMenu = false
            existing.onAction = { [weak self] action in
                self?.handleStageAction(action)
            }
            existing.update(snapshot: latestSnapshot, options: buildMenuOptions(now: Date().timeIntervalSince1970))
            return
        }
        guard statusMenu == nil else { return }
        let menu = StatusMenuController()
        menu.onAction = { [weak self] action in
            self?.handleStageAction(action)
        }
        menu.install(initialSnapshot: latestSnapshot, options: buildMenuOptions(now: Date().timeIntervalSince1970))
        self.statusMenu = menu
        self.ownsStatusMenu = true
    }

    private func presentSettingsWindow(tab: SettingsTab, focusHarness: HarnessID?) {
        botRegistry.reloadFromDisk()
        runOnMainActor {
            settingsModel?.updateSnapshot(latestSnapshot)
            settingsWindowController?.show(tab: tab, focusHarness: focusHarness)
        }
    }

    private func hideSettingsWindow() {
        runOnMainActor {
            settingsWindowController?.hide()
        }
    }

    private func refreshMenuAndSettings(now: Double) {
        let options = buildMenuOptions(now: now)
        statusMenu?.update(snapshot: latestSnapshot, options: options)
        let snap = latestSnapshot
        runOnMainActor {
            settingsModel?.updateSnapshot(snap)
        }
    }

    // MARK: - Hook Recovery & Generation Lifecycle

    private func recoverExistingHookConnections() {
        let statuses = hookInstaller.detectAllStatuses()
        updateDetectedSets(from: statuses)
        for status in statuses {
            switch status.connection.state {
            case .pendingHandshake, .connected:
                if let connId = status.connection.connectionId, !connId.isEmpty {
                    _ = sessionStore.beginPendingHandshake(
                        harness: status.harness,
                        connectionId: connId,
                        hookWrittenAtMs: status.connection.hookWrittenAtMs,
                        note: status.connection.note,
                        clearPreviousGenerationSessions: false
                    )
                }
            case .error:
                sessionStore.markConnectionError(
                    harness: status.harness,
                    errorCode: status.connection.errorCode ?? "hook_error",
                    note: status.connection.note
                )
            case .notConnected:
                break
            }
        }
    }

    private func registerOrcaBridgeIfNeeded(now: Double) {
        guard orcaAppInstalledProvider() else { return }
        // Never auto-register or bypass an explicit user disconnect or hook uninstall (including via resetAllStageState).
        guard !sessionStore.isOrcaExplicitlyDisconnected else { return }
        let existing = sessionStore.connectionSnapshot(for: .orca)
        if existing.state == .connected && existing.isHandshakeVerified && !(existing.connectionId ?? "").isEmpty {
            return
        }
        if existing.state == .pendingHandshake && !(existing.connectionId ?? "").isEmpty {
            return
        }
        _ = sessionStore.beginPendingHandshake(
            harness: .orca,
            connectionId: "orca-\(UUID().uuidString.lowercased())",
            hookWrittenAtMs: Int64((now * 1000.0).rounded())
        )
    }

    private func refreshHookStatuses() {
        let statuses = hookInstaller.detectAllStatuses()
        updateDetectedSets(from: statuses)
    }

    private func updateDetectedSets(from statuses: [HookToolStatus]) {
        var detected: Set<HarnessID> = []
        var unconnected: [HarnessID] = []
        for status in statuses where status.detected {
            detected.insert(status.harness)
            let conn = sessionStore.connectionSnapshot(for: status.harness)
            if !conn.isHandshakeVerified {
                unconnected.append(status.harness)
            }
        }
        // Keep HookInstaller and HarnessID.sevenTools strictly for the 7 hook tools;
        // detect Orca desktop app presence independently without marking it as an unconnected hook tool.
        if orcaAppInstalledProvider() {
            detected.insert(.orca)
        }
        self.detectedHarnesses = detected
        self.detectedUnconnectedHarnesses = unconnected
    }

    private func handleHookConnectionEvent(_ event: HookConnectionChangeEvent) {
        let now = Date().timeIntervalSince1970
        switch event.reason {
        case .installedPendingHandshake:
            if let connId = event.current.connectionId, !connId.isEmpty {
                _ = sessionStore.beginPendingHandshake(
                    harness: event.harness,
                    connectionId: connId,
                    hookWrittenAtMs: event.current.hookWrittenAtMs,
                    note: event.current.note,
                    clearPreviousGenerationSessions: false
                )
            }
        case .reconnectedPendingHandshake:
            if let connId = event.current.connectionId, !connId.isEmpty {
                _ = sessionStore.beginPendingHandshake(
                    harness: event.harness,
                    connectionId: connId,
                    hookWrittenAtMs: event.current.hookWrittenAtMs,
                    note: event.current.note,
                    clearPreviousGenerationSessions: true
                )
            }
        case .disconnected:
            _ = sessionStore.disconnect(
                harness: event.harness,
                clearSessions: true,
                reason: .userDisconnected,
                context: buildSnapshotContext(now: now)
            )
        case .uninstalled:
            _ = sessionStore.disconnect(
                harness: event.harness,
                clearSessions: true,
                reason: .hookUninstalled,
                context: buildSnapshotContext(now: now)
            )
        case .restored:
            if event.current.state == .pendingHandshake,
               let connId = event.current.connectionId,
               !connId.isEmpty {
                _ = sessionStore.beginPendingHandshake(
                    harness: event.harness,
                    connectionId: connId,
                    hookWrittenAtMs: event.current.hookWrittenAtMs,
                    note: event.current.note,
                    clearPreviousGenerationSessions: true
                )
            } else {
                _ = sessionStore.disconnect(
                    harness: event.harness,
                    clearSessions: true,
                    reason: .reset,
                    context: buildSnapshotContext(now: now)
                )
            }
        case .error:
            sessionStore.markConnectionError(
                harness: event.harness,
                errorCode: event.current.errorCode ?? "hook_error",
                note: event.current.note
            )
        case .idempotentUnchanged, .handshakeVerified:
            break
        }
        refreshHookStatuses()
        syncStructuredWorkerPollingState(now: now)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
    }

    // MARK: - Hot Watchers & Config / Persistence Helpers

    private func startFileWatchers() {
        _ = configStore.startWatching(debounceInterval: 0.15, queue: .main) { [weak self] event in
            self?.handleConfigFileChange(event)
        }
        _ = stateStore.startWatching(debounceInterval: 0.15, queue: .main) { [weak self] event in
            self?.handleStateFileChange(event)
        }
    }

    private func handleConfigFileChange(_ event: ConfigChangeEvent) {
        let now = Date().timeIntervalSince1970
        if let errMsg = Self.statusErrorMessage(event.loadResult.status) {
            // Never overwrite corrupt / future-version / insecure config; retain last valid in-memory state.
            lastConfigError = errMsg
            fputs("[OrcaPetStage] Config watch warning: \(errMsg)\n", stderr)
            syncFromSessionStore(emitSoundAlerts: false, now: now)
            return
        }

        lastConfigError = nil
        let nextConfig = event.loadResult.config
        let prevPetsDirs = stateMachine.config.petsDirs
        let nextSplit = Self.extractOrcaSplitNamedBots(from: nextConfig)
        let splitChanged = (nextSplit != orcaSplitNamedBots)
        orcaSplitNamedBots = nextSplit
        if splitChanged {
            _ = sessionStore.setOrcaSplitNamedBots(nextSplit, context: buildSnapshotContext(now: now))
        }

        stateMachine.updateConfig(nextConfig, now: now)
        syncTTSClients(config: nextConfig)
        if nextConfig.petsDirs != prevPetsDirs {
            reloadAssetsAndBots(config: nextConfig, now: now)
        }
        syncPauseExpiryTimer(now: now)
        syncStructuredWorkerPollingState(now: now)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        runOnMainActor {
            settingsModel?.reloadOrcaBotRoster()
        }
    }

    private func handleStateFileChange(_ event: StateChangeEvent) {
        let now = Date().timeIntervalSince1970
        if let errMsg = Self.statusErrorMessage(event.loadResult.status) {
            // Never overwrite corrupt / future-version / insecure state; retain last valid in-memory state.
            lastConfigError = errMsg
            fputs("[OrcaPetStage] State watch warning: \(errMsg)\n", stderr)
            syncFromSessionStore(emitSoundAlerts: false, now: now)
            return
        }
        persistedStateMirror = EntityKeyBridge.sanitizePersistedState(event.loadResult.state)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
    }

    private func applyUpdatedConfigFromSettings(_ updated: StageConfig) {
        let now = Date().timeIntervalSince1970
        let prevPetsDirs = stateMachine.config.petsDirs
        lastConfigError = nil
        clearPreviewOverlay()
        let nextSplit = Self.extractOrcaSplitNamedBots(from: updated)
        if nextSplit != orcaSplitNamedBots {
            orcaSplitNamedBots = nextSplit
            _ = sessionStore.setOrcaSplitNamedBots(nextSplit, context: buildSnapshotContext(now: now))
        }
        stateMachine.updateConfig(updated, now: now)
        syncTTSClients(config: updated)
        if updated.petsDirs != prevPetsDirs {
            reloadAssetsAndBots(config: updated, now: now)
        }
        syncPauseExpiryTimer(now: now)
        syncStructuredWorkerPollingState(now: now)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
    }

    private func syncTTSClients(config: StageConfig) {
        ttsClient.updateStatusURL(config.effectiveTTSStatusURL(), allowNonLoopback: config.allowNonLoopbackTts)
        ttsSpeaker.update(
            speakURLString: config.effectiveTTSSpeakURL(),
            speakCommand: config.ttsSpeakCommand,
            allowNonLoopback: config.allowNonLoopbackTts,
            voiceMode: config.effectiveVoiceMode,
            commandConfirmedByUser: false,
            trustValidator: liveTrustValidator
        )
    }

    @discardableResult
    private func persistConfig(_ config: StageConfig) -> Result<ConfigWriteResult, Error> {
        let previousLoad = configStore.loadResult()
        let previousRev = previousLoad.revision
        let previousCmd = previousLoad.config.ttsSpeakCommand
        let wasTrusted = trustStore.isTrusted(command: previousCmd, configRevision: previousRev)

        do {
            let writeResult = try configStore.write(config, expectation: .any)
            if wasTrusted, writeResult.config.ttsSpeakCommand == previousCmd {
                trustStore.rebindRevisionIfCommandUnchanged(
                    previousRevision: previousRev,
                    newRevision: writeResult.revision,
                    command: previousCmd,
                    nowMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
                )
            }
            lastConfigError = nil
            return .success(writeResult)
        } catch {
            lastConfigError = "Failed to save config: \(error)"
            fputs("[OrcaPetStage] \(lastConfigError!)\n", stderr)
            return .failure(error)
        }
    }

    @discardableResult
    private func persistStageState(_ state: PersistedStageState) -> Result<Void, Error> {
        let sanitized = EntityKeyBridge.sanitizePersistedState(state)
        persistedStateMirror = sanitized
        do {
            _ = try stateStore.write(sanitized, expectation: .any)
            return .success(())
        } catch {
            lastConfigError = "Failed to save state: \(error)"
            fputs("[OrcaPetStage] \(lastConfigError!)\n", stderr)
            return .failure(error)
        }
    }

    private func currentPersistedStateFromStateMachine() -> PersistedStageState {
        EntityKeyBridge.sanitizePersistedState(PersistedStageState(
            schemaVersion: PersistedStageState.currentSchemaVersion,
            placements: stateMachine.placements,
            hiddenBots: Array(stateMachine.hiddenBots).sorted(),
            peekEdges: stateMachine.persistedPeekEdges,
            unknownFields: persistedStateMirror.unknownFields
        ))
    }

    private func applyOrcaPresentation(split: Bool, now: Double) -> Result<Bool, HTTPErrorDetail> {
        var nextConfig = stateMachine.config
        nextConfig.unknownFields[Self.orcaSplitStorageKey] = .bool(split)
        if case .failure = persistConfig(nextConfig) {
            return .failure(HTTPErrorDetail(statusCode: 500, statusText: "Internal Server Error", code: "config_write_failed"))
        }
        orcaSplitNamedBots = split
        stateMachine.updateConfig(nextConfig, now: now)
        _ = sessionStore.setOrcaSplitNamedBots(split, context: buildSnapshotContext(now: now))
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        return .success(split)
    }

    private func resetAllStageState() -> Result<Void, Error> {
        let now = Date().timeIntervalSince1970
        let resetConfig = StageConfig.default
        if case .failure(let err) = persistConfig(resetConfig) {
            return .failure(err)
        }
        if case .failure(let err) = persistStageState(.empty) {
            return .failure(err)
        }
        try? trustStore.clearRecord()
        clearPreviewOverlay()
        orcaSplitNamedBots = true
        stateMachine.updateConfig(resetConfig, now: now)
        stateMachine.resetAllProjectionState(now: now)
        _ = sessionStore.resetAll(context: buildSnapshotContext(now: now))
        _ = sessionStore.setOrcaSplitNamedBots(true, context: buildSnapshotContext(now: now))
        recoverExistingHookConnections()
        registerOrcaBridgeIfNeeded(now: now)
        syncTTSClients(config: resetConfig)
        syncPauseExpiryTimer(now: now)
        syncStructuredWorkerPollingState(now: now, forceReset: true)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        return .success(())
    }

    // MARK: - Unified StageAction Dispatch

    private func handleStageAction(_ action: StageAction) {
        let now = Date().timeIntervalSince1970
        switch action {
        case .focusHost(let target, _):
            let outcome = OrcaWindowTracker.focusTarget(
                target,
                in: latestSnapshot,
                customHostApps: stateMachine.config.customHostApps
            )
            if !outcome.focused {
                showFocusFailureNotice(for: target.identifier, outcome: outcome, now: now)
            }

        case .focusSession(let key):
            let outcome = OrcaWindowTracker.focusSession(
                key,
                in: latestSnapshot,
                customHostApps: stateMachine.config.customHostApps
            )
            if !outcome.focused {
                let entityId: String
                if key.harness.isOrca && orcaSplitNamedBots, let slug = key.botNamespace {
                    entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
                } else {
                    entityId = key.harness.rawValue
                }
                showFocusFailureNotice(for: entityId, outcome: outcome, now: now)
            }

        case .openSettings(let tab, let focusHarness):
            if let appDelegate = NSApp?.delegate as? AppDelegate {
                appDelegate.lifecycle.handleOpenSettings(tab: tab, focusHarness: focusHarness)
            } else {
                presentSettingsWindow(tab: tab, focusHarness: focusHarness)
            }

        case .connectHarness(let harness):
            if let appDelegate = NSApp?.delegate as? AppDelegate {
                appDelegate.lifecycle.handleOpenSettings(tab: .pets, focusHarness: harness)
            } else {
                presentSettingsWindow(tab: .pets, focusHarness: harness)
            }

        case .disconnectHarness(let harness):
            if let appDelegate = NSApp?.delegate as? AppDelegate {
                appDelegate.lifecycle.handleOpenSettings(tab: .pets, focusHarness: harness)
            } else {
                presentSettingsWindow(tab: .pets, focusHarness: harness)
            }
            runOnMainActor {
                settingsModel?.dispatch(.requestIntegrationPreview(harness: harness, operation: .uninstall))
            }

        case .selectSkin(let target, let packId):
            applySelectSkin(target: target, packId: packId, now: now)

        case .setProxyBot(let harness, let botId):
            let nextConfig = stateMachine.config.settingProxyBot(for: harness, to: botId)
            persistConfig(nextConfig)
            stateMachine.updateConfig(nextConfig, now: now)
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .setPinnedAlwaysVisible(let target, let pinned):
            stateMachine.setPinned(target: target, pinned: pinned, now: now)
            persistConfig(stateMachine.config)
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .setHidden(let target, let hidden):
            stateMachine.setHidden(target: target, hidden: hidden, now: now)
            persistStageState(currentPersistedStateFromStateMachine())
            if hidden {
                petWindows[target.identifier]?.close()
                petWindows.removeValue(forKey: target.identifier)
            }
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .unpeek(let target):
            stateMachine.unpeek(target: target, now: now)
            smoothedPeekOffsetByBot.removeValue(forKey: target.identifier)
            persistStageState(currentPersistedStateFromStateMachine())
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .freeRoam(let target):
            stateMachine.unpeek(target: target, now: now)
            stateMachine.freeRoam(target: target, now: now)
            smoothedPeekOffsetByBot.removeValue(forKey: target.identifier)
            persistStageState(currentPersistedStateFromStateMachine())
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .recallAllPets:
            performRecallAllPets(now: now)

        case .pause(let durationSec):
            stateMachine.pause(durationSec: durationSec, now: now)
            persistConfig(stateMachine.config)
            syncPauseExpiryTimer(now: now)
            syncStructuredWorkerPollingState(now: now)
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .resume:
            stateMachine.resume(now: now)
            persistConfig(stateMachine.config)
            syncPauseExpiryTimer(now: now)
            syncStructuredWorkerPollingState(now: now)
            syncFromSessionStore(emitSoundAlerts: false, now: now)

        case .setOrcaSplitNamedBots(let split):
            _ = applyOrcaPresentation(split: split, now: now)

        case .quit:
            if let appDelegate = NSApp?.delegate as? AppDelegate {
                appDelegate.requestQuit()
            } else {
                NSApp.terminate(nil)
            }
        }
    }

    private func applySelectSkin(target: PetTarget, packId: String?, now: Double) {
        var nextConfig = stateMachine.config
        switch target {
        case .harness(let harness):
            nextConfig = nextConfig.settingHarnessPet(for: harness, to: packId)
        case .orcaBot(let botId):
            nextConfig = nextConfig.settingOrcaBotPet(for: botId, to: packId)
        }
        persistConfig(nextConfig)
        if previewCoordinator.cancelPreview(target: target, generation: nil) != nil {
            stopPreviewTimers()
            closePreviewWindowOnly()
        }
        stateMachine.updateConfig(nextConfig, now: now)
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        runOnMainActor {
            settingsModel?.reloadOrcaBotRoster()
        }
    }

    /// Strict call order mandated by docs/stage.md:
    /// recallAllPets -> persist config -> persist cleared state (never stage-guide) -> rebuild SnapshotContext ->
    /// snapshot -> evaluateDisplay -> applySnapshot(emitSoundAlerts: false) -> refresh menu & settings.
    private func performRecallAllPets(now: Double) {
        _ = stateMachine.recallAllPets(now: now)
        persistConfig(stateMachine.config)
        let clearedState = PersistedStageState(
            schemaVersion: PersistedStageState.currentSchemaVersion,
            placements: [:],
            hiddenBots: [],
            peekEdges: [:],
            unknownFields: persistedStateMirror.unknownFields
        )
        persistStageState(clearedState)
        smoothedPeekOffsetByBot.removeAll()
        syncPauseExpiryTimer(now: now)

        let ctx = buildSnapshotContext(
            now: now,
            runtimeStateOverride: .running,
            pausedUntilMsOverride: .some(nil),
            hiddenTargetsOverride: [],
            anchoredTargetsOverride: [],
            peekEdgesOverride: [:]
        )
        let refreshedSnap = sessionStore.snapshot(context: ctx)
        let refreshedDecision = windowTracker.evaluateDisplay(
            snapshot: refreshedSnap,
            displayMode: stateMachine.config.displayMode,
            customHostApps: stateMachine.config.customHostApps,
            behaviorPolicy: stateMachine.behaviorPolicy
        )
        latestSnapshot = refreshedSnap
        latestDisplayDecision = refreshedDecision
        if let orcaFrame = refreshedDecision.windowDecision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateOrcaFrame(orcaFrame)
        }
        _ = stateMachine.applySnapshot(
            refreshedSnap,
            displayDecision: refreshedDecision,
            emitSoundAlerts: false,
            now: now
        )
        isStageVisible = stateMachine.isStageVisible
        syncRuntimeState(now: now)
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
        }
        refreshMenuAndSettings(now: now)
    }

    // MARK: - SnapshotContext & MenuBuildOptions (Single PersistedEntityKey Path)

    private func buildSnapshotContext(
        now: Double,
        runtimeStateOverride: StageRuntimeState? = nil,
        pausedUntilMsOverride: Int64?? = nil,
        hiddenTargetsOverride: Set<PetTarget>? = nil,
        anchoredTargetsOverride: Set<PetTarget>? = nil,
        peekEdgesOverride: [PetTarget: PeekEdge]? = nil
    ) -> SnapshotContext {
        let cfg = stateMachine.config
        let effectiveRuntime = runtimeStateOverride ?? Self.runtimeState(for: cfg, now: now)
        let effectivePausedUntilMs: Int64? = {
            if let override = pausedUntilMsOverride { return override }
            return Self.pausedUntilMs(for: cfg)
        }()

        let pinnedHarnesses = EntityKeyBridge.pinnedHarnesses(from: cfg.pinnedBots)
        let hiddenTargets = hiddenTargetsOverride ?? EntityKeyBridge.hiddenTargets(from: Array(stateMachine.hiddenBots))
        let anchoredTargets = anchoredTargetsOverride ?? EntityKeyBridge.anchoredTargets(fromKeys: stateMachine.placements.keys)
        let peekEdges = peekEdgesOverride ?? EntityKeyBridge.peekEdges(from: stateMachine.persistedPeekEdges)

        var selectedPacks: [HarnessID: String] = [:]
        var assignedPacks: [HarnessID: PetPackAssignment] = [:]
        var proxyBots: [HarnessID: String] = [:]

        for harness in HarnessID.allCases where harness.isFirstClass {
            if let selected = cfg.selectedHarnessPet(for: harness) {
                selectedPacks[harness] = selected
            }
            if let proxy = cfg.proxyBot(for: harness) {
                proxyBots[harness] = proxy
            }
            let res = petResolver.resolveHarness(for: harness, config: cfg, orcaBotRegistry: botRegistry)
            assignedPacks[harness] = PetPackAssignment(
                packId: res.assignedPetPackId,
                displayName: res.assignedPetName,
                isProcedural: res.isProcedural
            )
        }

        // Update `orcaDisplayNames`, `orcaAccentColors`, and `orcaAssignedPacks` with bare `<slug>` keys
        // because `SessionStore` indexes `SnapshotContext.orcaBot*` by `rec.key.botNamespace` (not `"orca:<slug>"`).
        var orcaDisplayNames: [String: String] = [:]
        var orcaAccentColors: [String: String] = [:]
        var orcaAssignedPacks: [String: PetPackAssignment] = [:]
        for profile in botRegistry.orcaNamedBotProfiles(config: cfg) {
            let slug = StagePreviewCoordinator.orcaSnapshotContextKey(forProfileId: profile.id)
            orcaDisplayNames[slug] = profile.displayName
            orcaAccentColors[slug] = profile.accentColorHex
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            orcaAssignedPacks[slug] = PetPackAssignment(
                packId: pack.selectionId,
                displayName: pack.manifest.displayName,
                isProcedural: pack.isProcedural
            )
        }

        lastTokenHealth = authTokenManager.tokenHealth()
        let diagnostics = DiagnosticsSummary(
            port: port,
            tokenHealth: lastTokenHealth,
            uptimeSec: max(0.0, now - startedAt),
            configPathDisplay: PathRedactor.redact(configStore.fileURL.path),
            petAssetsCount: petResolver.discovery.loadedCount,
            usingProceduralFallback: petResolver.discovery.loadedCount == 0,
            lastConfigError: lastConfigError
        )

        let visReason: String = {
            if effectiveRuntime == .paused {
                return "paused"
            }
            if effectiveRuntime == .disabled {
                return "disabled"
            }
            return latestDisplayDecision?.reason ?? "active"
        }()
        var effectiveDetected = detectedHarnesses
        if adapterRegistry.hasLiveLease(for: .paseo, nowMs: Int64((now * 1000.0).rounded())) {
            effectiveDetected.insert(.paseo)
        }
        return SnapshotContext(
            runtimeState: effectiveRuntime,
            pausedUntilMs: effectivePausedUntilMs,
            visible: isStageVisible,
            visibilityReason: visReason,
            language: cfg.language,
            detectedHarnesses: effectiveDetected,
            selectedPetPackIds: selectedPacks,
            assignedPetPacks: assignedPacks,
            proxyBotIds: proxyBots,
            pinnedHarnesses: pinnedHarnesses,
            hiddenTargets: hiddenTargets,
            anchoredTargets: anchoredTargets,
            peekEdges: peekEdges,
            orcaBotDisplayNames: orcaDisplayNames,
            orcaBotAccentColors: orcaAccentColors,
            orcaBotAssignedPacks: orcaAssignedPacks,
            diagnostics: diagnostics
        )
    }

    private func buildMenuOptions(now: Double) -> MenuBuildOptions {
        let cfg = stateMachine.config
        var skinsByTarget: [PetTarget: [MenuSkinChoice]] = [:]

        for harness in HarnessID.allCases where harness.isFirstClass {
            let selected = cfg.selectedHarnessPet(for: harness)?.lowercased()
            let choices = petResolver.availableSkinOptions(for: harness).map { pack in
                MenuSkinChoice(
                    id: pack.selectionId,
                    title: pack.manifest.displayName,
                    isSelected: selected != nil && (selected == pack.selectionId.lowercased() || selected == pack.id.lowercased()),
                    isPreinstalled: pack.isPreinstalled,
                    isProcedural: pack.isProcedural
                )
            }
            skinsByTarget[.harness(harness)] = choices
        }

        if let orca = latestSnapshot.harnesses.first(where: { $0.harness.isOrca }) {
            let allPacks = petResolver.availableSkinOptions(for: nil)
            for bot in orca.namedBots {
                let target = PetTarget.orcaBot(botId: bot.botId)
                let selected = cfg.selectedOrcaBotPet(for: bot.botId)?.lowercased()
                skinsByTarget[target] = allPacks.map { pack in
                    MenuSkinChoice(
                        id: pack.selectionId,
                        title: pack.manifest.displayName,
                        isSelected: selected != nil && (selected == pack.selectionId.lowercased() || selected == pack.id.lowercased()),
                        isPreinstalled: pack.isPreinstalled,
                        isProcedural: pack.isProcedural
                    )
                }
            }
        }

        // Always pass a non-nil set containing only "orca:<slug>" and unambiguous non-harness legacy flat keys.
        let pinnedOrca = EntityKeyBridge.pinnedOrcaBots(from: cfg.pinnedBots)
        let nowMs = Int64((now * 1000.0).rounded())
        return MenuBuildOptions(
            maxSessionsPerSubmenu: SessionAggregationPolicy.menuBarMaxVisibleSessions,
            pauseDurationSec: UnifiedMenuModel.defaultPauseDurationSec,
            skinsByTarget: skinsByTarget,
            pinnedOrcaBots: pinnedOrca,
            detectedUnconnectedHarnesses: detectedUnconnectedHarnesses,
            nowMs: nowMs
        )
    }

    // MARK: - Projection, Wake & Single-Channel Sound Alerts

    private func syncFromSessionStore(emitSoundAlerts: Bool, now: Double) {
        guard !isRefreshingProjection else {
            if !snapshotRefreshScheduled {
                snapshotRefreshScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.snapshotRefreshScheduled = false
                    self.syncFromSessionStore(emitSoundAlerts: emitSoundAlerts, now: Date().timeIntervalSince1970)
                }
            }
            return
        }
        isRefreshingProjection = true
        defer { isRefreshingProjection = false }

        checkTimedPauseExpiry(now: now)
        let ctx = buildSnapshotContext(now: now)
        let snap = sessionStore.snapshot(context: ctx)
        let decision = windowTracker.evaluateDisplay(
            snapshot: snap,
            displayMode: stateMachine.config.displayMode,
            customHostApps: stateMachine.config.customHostApps,
            behaviorPolicy: stateMachine.behaviorPolicy
        )
        latestSnapshot = snap
        latestDisplayDecision = decision
        if let orcaFrame = decision.windowDecision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateOrcaFrame(orcaFrame)
        }
        let report = stateMachine.applySnapshot(
            snap,
            displayDecision: decision,
            emitSoundAlerts: emitSoundAlerts,
            now: now
        )
        if emitSoundAlerts {
            playSoundAlerts(report.soundAlerts, now: now)
        }

        isStageVisible = report.visible
        syncRuntimeState(now: now, pollWindowTracker: false)
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
        refreshMenuAndSettings(now: now)
    }

    @discardableResult
    private func sweepExpiredAdapterLeases(now: Double) -> [String] {
        let nowMs = Int64((now * 1000.0).rounded())
        return adapterRegistry.sweepExpiredLeases(nowMs: nowMs) { [weak self] expiredIds in
            guard let self else { return }
            _ = self.sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, notify: false)
        }
    }

    private func handleSystemWake() {
        let now = Date().timeIntervalSince1970
        checkTimedPauseExpiry(now: now)
        _ = sweepExpiredAdapterLeases(now: now)
        let ctx = buildSnapshotContext(now: now)
        let wakeSnap = sessionStore.wake(context: ctx).snapshot
        let wakeDecision = windowTracker.evaluateDisplay(
            snapshot: wakeSnap,
            displayMode: stateMachine.config.displayMode,
            customHostApps: stateMachine.config.customHostApps,
            behaviorPolicy: stateMachine.behaviorPolicy
        )
        latestSnapshot = wakeSnap
        latestDisplayDecision = wakeDecision
        if let orcaFrame = wakeDecision.windowDecision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateOrcaFrame(orcaFrame)
        }
        let report = stateMachine.wake(snapshot: wakeSnap, displayDecision: wakeDecision, now: now)
        playSoundAlerts(report.soundAlerts, now: now)
        isStageVisible = report.visible
        syncPauseExpiryTimer(now: now)
        syncRuntimeState(now: now, pollWindowTracker: false)
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
        refreshMenuAndSettings(now: now)
    }

    /// Consumes a single alert channel (`report.soundAlerts`) per cycle; never also calls `drainSoundAlerts()`.
    private func playSoundAlerts(_ alerts: [SoundAlertEvent], now: Double) {
        guard !alerts.isEmpty else { return }
        let cfg = stateMachine.config
        guard cfg.enabled, !cfg.isPaused(at: now), !isFullscreenHidden, !OrcaWindowTracker.isScreenLocked() else {
            return
        }
        for alert in alerts {
            let allow: Bool
            switch alert.kind {
            case .asking: allow = cfg.askingSoundEnabled
            case .done: allow = cfg.doneSoundEnabled
            }
            guard allow else { continue }
            let cue: AlertSoundKind = (alert.kind == .asking) ? .asking : .done
            _ = alertSoundPlayer.play(kind: cue, dedupeKey: alert.dedupeKey, now: alert.timestamp)
        }
    }

    private func checkTimedPauseExpiry(now: Double) {
        guard let resumed = stateMachine.config.resumingIfPauseExpired(at: now) else { return }
        stateMachine.resume(now: now)
        persistConfig(stateMachine.config)
        _ = resumed
        syncPauseExpiryTimer(now: now)
        syncStructuredWorkerPollingState(now: now)
    }

    private func syncPauseExpiryTimer(now: Double) {
        stopPauseExpiryTimer()
        guard stateMachine.config.paused,
              let until = stateMachine.config.pauseUntil,
              until.isFinite else {
            return
        }
        let delay = max(0.05, until - now)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let t = Date().timeIntervalSince1970
            let before = (self.stateMachine.config.paused, self.stateMachine.config.pauseUntil)
            _ = self.stateMachine.tick(dt: 0.001, now: t)
            let after = (self.stateMachine.config.paused, self.stateMachine.config.pauseUntil)
            if before != after {
                self.persistConfig(self.stateMachine.config)
                self.syncStructuredWorkerPollingState(now: t)
                self.syncFromSessionStore(emitSoundAlerts: false, now: t)
            } else {
                self.syncPauseExpiryTimer(now: t)
            }
        }
        timer.resume()
        self.pauseExpiryTimer = timer
    }

    private func stopPauseExpiryTimer() {
        pauseExpiryTimer?.cancel()
        pauseExpiryTimer = nil
    }

    // MARK: - Window & Adaptive Render Loop

    private var shouldReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var isLowPowerMode: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private func desiredRenderIntervalMs(now: Double) -> Int {
        if stateMachine.needsHighRefreshRate(now: now) {
            return (shouldReduceMotion || isLowPowerMode) ? 33 : 16
        }
        return isLowPowerMode ? 140 : 110
    }

    private func applyDisplayDecision(_ displayDecision: StageDisplayDecision, screenFrames: [CGRect]) {
        let now = Date().timeIntervalSince1970
        if !screenFrames.isEmpty {
            lastScreenFrames = screenFrames
            stateMachine.updateScreenFrames(screenFrames)
        }
        let windowDecision = displayDecision.windowDecision
        if let orcaFrame = windowDecision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateOrcaFrame(orcaFrame)
        }
        stateMachine.updateActiveHost(windowDecision.activeHost)
        latestDisplayDecision = displayDecision

        let report = stateMachine.applySnapshot(
            latestSnapshot,
            displayDecision: displayDecision,
            emitSoundAlerts: false,
            now: now
        )
        let becameVisible = report.visible && !isStageVisible
        isStageVisible = report.visible

        var anyVisibleUnoccluded = false
        for pair in petWindows.values {
            let suppressed = stateMachine.config.hideInFullscreen && windowTracker.isFullscreen(on: pair.petPanel.screen)
            pair.setSuppressedForFullscreen(suppressed)
            if !suppressed { anyVisibleUnoccluded = true }
        }
        let nextFullscreenHidden = stateMachine.config.hideInFullscreen && (
            petWindows.isEmpty ? windowTracker.isFullscreenHidden : !anyVisibleUnoccluded
        )
        if nextFullscreenHidden != isFullscreenHidden {
            isFullscreenHidden = nextFullscreenHidden
            if isFullscreenHidden && isOptionPassthroughActive {
                setOptionPassthroughActive(false)
            }
        }

        if isStageVisible {
            if becameVisible {
                let beforePause = (stateMachine.config.paused, stateMachine.config.pauseUntil)
                _ = stateMachine.tick(dt: 0.016, now: now)
                let afterPause = (stateMachine.config.paused, stateMachine.config.pauseUntil)
                if beforePause != afterPause {
                    persistConfig(stateMachine.config)
                    syncPauseExpiryTimer(now: now)
                    syncStructuredWorkerPollingState(now: now)
                    refreshMenuAndSettings(now: now)
                }
            }
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
        syncOptionPassthroughTimer()
    }

    private func syncRuntimeState(now: Double, pollWindowTracker: Bool = true) {
        let active = !stateMachine.orderedVisibleBots.isEmpty || !stateMachine.isIdle
        windowTracker.updateSnapshot(
            latestSnapshot,
            displayMode: stateMachine.config.displayMode,
            enabled: stateMachine.config.enabled || stateMachine.config.paused,
            customHostApps: stateMachine.config.customHostApps,
            hideInFullscreen: stateMachine.config.hideInFullscreen,
            behaviorPolicy: stateMachine.behaviorPolicy,
            pollImmediately: pollWindowTracker
        )
        ttsClient.setActivePlayback(stateMachine.ttsMatcher.isPlayingAny)
        if active && isStageVisible {
            ensureRenderTimerRunning(now: now)
        } else if !active || !isStageVisible {
            stopRenderTimer()
            if !active {
                pruneStaleWindows(keeping: [])
                interactionOverlay.update(links: [], screenFrame: .zero, darkMode: PixelBubbleRenderer.isSystemDarkMode())
            }
        }
        syncOptionPassthroughTimer()
        syncCrossPetTimer()
    }

    // MARK: - Option-Key Temporary Click-Through Timer

    private func syncOptionPassthroughTimer() {
        let shouldRun = isStageVisible
            && !isFullscreenHidden
            && !petWindows.isEmpty
            && stateMachine.config.optionPassthroughEnabled
        if shouldRun {
            guard optionPassthroughTimer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in
                self?.pollOptionPassthrough()
            }
            t.resume()
            optionPassthroughTimer = t
        } else {
            stopOptionPassthroughTimer()
        }
    }

    private func stopOptionPassthroughTimer() {
        optionPassthroughTimer?.cancel()
        optionPassthroughTimer = nil
        if isOptionPassthroughActive {
            setOptionPassthroughActive(false)
        }
    }

    private func pollOptionPassthrough() {
        guard isStageVisible, !isFullscreenHidden, stateMachine.config.optionPassthroughEnabled else {
            stopOptionPassthroughTimer()
            return
        }
        let now = Date().timeIntervalSince1970
        let mods = NSEvent.modifierFlags.intersection([.option, .command, .control, .shift])
        let optionOnly = (mods == .option)
        let mouse = NSEvent.mouseLocation
        let over = petWindows.values.contains { $0.containsScreenPoint(mouse) }

        var peekChanged = false
        for (botId, pair) in petWindows {
            guard let bot = stateMachine.bots[botId], bot.peekEdge != .none else { continue }
            let insideUnion = pair.containsPeekHoverPoint(mouse)
            if insideUnion && bot.peekHoverStartedAt == nil && !bot.peekRevealed {
                stateMachine.setPeekHovered(botId: botId, hovered: true, now: now)
                peekChanged = true
            } else if !insideUnion && (bot.peekRevealed || bot.peekHoverStartedAt != nil) && bot.peekHoverEndedAt == nil {
                stateMachine.setPeekHovered(botId: botId, hovered: false, now: now)
                peekChanged = true
            }
        }
        if peekChanged {
            ensureRenderTimerRunning(now: now)
        }

        let next = OptionPassthroughGate.nextState(
            yielding: isOptionPassthroughActive,
            over: over,
            optionOnly: optionOnly,
            dragging: draggingBotId != nil
        )
        if next != isOptionPassthroughActive {
            setOptionPassthroughActive(next)
        }
    }

    private func setOptionPassthroughActive(_ active: Bool) {
        isOptionPassthroughActive = active
        for pair in petWindows.values {
            pair.setOptionPassthrough(active)
        }
    }

    // MARK: - Optional Read-Only CrossPet Bridge Timer (default off)

    private func syncCrossPetTimer() {
        guard stateMachine.config.crosspetBridgeEnabled else {
            stopCrossPetTimer()
            return
        }
        guard crosspetTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + .milliseconds(800), repeating: .milliseconds(800), leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            self?.pollCrossPetBridge()
        }
        t.resume()
        crosspetTimer = t
    }

    private func stopCrossPetTimer() {
        crosspetTimer?.cancel()
        crosspetTimer = nil
        lastCrosspetSignatureByBot.removeAll()
    }

    // MARK: - Local Orca Structured Worker Observer (Read-Only)

    private func syncStructuredWorkerPollingState(now: Double, forceReset: Bool = false) {
        let cfg = stateMachine.config
        let update: OrcaStructuredWorkerPollGate.EligibilityUpdate
        if forceReset {
            structuredWorkerTimer?.cancel()
            structuredWorkerTimer = nil
            update = structuredWorkerPollGate.resetAndSyncEligibility(
                isStarted: isStarted,
                enabled: cfg.enabled,
                paused: cfg.isPaused(at: now),
                orcaExplicitlyDisconnected: sessionStore.isOrcaExplicitlyDisconnected
            )
        } else {
            update = structuredWorkerPollGate.updateEligibility(
                isStarted: isStarted,
                enabled: cfg.enabled,
                paused: cfg.isPaused(at: now),
                orcaExplicitlyDisconnected: sessionStore.isOrcaExplicitlyDisconnected
            )
        }

        if !update.allowed {
            structuredWorkerTimer?.cancel()
            structuredWorkerTimer = nil
            stopOrcaInboxPolling()
            if update.shouldClearDerived {
                let res = sessionStore.clearStructuredOrcaWorkers(context: buildSnapshotContext(now: now))
                if res.changed && isStarted {
                    syncFromSessionStore(emitSoundAlerts: false, now: now)
                }
            }
            return
        }

        startStructuredWorkerPolling(immediate: update.transitionedToAllowed)
        syncOrcaInboxPollingState(now: now)
    }

    // MARK: - Official Orca Inbox JSON Cursor Adapter

    private func syncOrcaInboxPollingState(now: Double) {
        let cfg = stateMachine.config
        let allowed = isStarted && cfg.enabled && !cfg.isPaused(at: now) && cfg.interactionEffectsEnabled
            && !sessionStore.isOrcaExplicitlyDisconnected && orcaInboxAdapter != nil
        guard allowed else { stopOrcaInboxPolling(); return }
        guard orcaInboxTimer == nil, let adapter = orcaInboxAdapter else { return }
        let intervalMs = max(500, Int((adapter.pollIntervalSec * 1000.0).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: orcaInboxQueue)
        timer.schedule(deadline: .now() + .milliseconds(400), repeating: .milliseconds(intervalMs), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.orcaInboxAdapter?.pollOnce() }
        timer.resume()
        orcaInboxTimer = timer
    }

    private func stopOrcaInboxPolling() {
        orcaInboxTimer?.cancel()
        orcaInboxTimer = nil
    }

    private func handleInboxInteraction(_ event: InteractionEvent) -> Bool {
        let now = Date().timeIntervalSince1970
        let cfg = stateMachine.config
        guard isStarted, cfg.enabled, !cfg.isPaused(at: now), cfg.interactionEffectsEnabled,
              !sessionStore.isOrcaExplicitlyDisconnected else { return false }
        let scopedID = event.source + ":" + event.eventId
        let snapshot = sessionStore.applyHandoff(
            id: scopedID,
            fromBot: event.fromBot,
            toBot: event.toBot,
            kind: event.kind,
            summary: event.summary,
            durationSec: event.durationSec,
            source: event.source,
            occurredAtMs: event.occurredAtMs,
            context: buildSnapshotContext(now: now)
        )
        guard snapshot.activeInteractions.contains(where: { $0.id == scopedID }) else { return false }
        syncFromSessionStore(emitSoundAlerts: false, now: now)
        return true
    }

    private func startStructuredWorkerPolling(immediate: Bool = false) {
        guard structuredWorkerReader != nil, structuredWorkerTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: structuredWorkerQueue)
        let initialDelay: DispatchTimeInterval = immediate ? .milliseconds(250) : .milliseconds(600)
        timer.schedule(deadline: .now() + initialDelay, repeating: .milliseconds(2000), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.pollStructuredWorkersOnce()
        }
        timer.resume()
        structuredWorkerTimer = timer
    }

    private func stopStructuredWorkerPolling(now: Double) {
        let update = structuredWorkerPollGate.updateEligibility(
            isStarted: false,
            enabled: false,
            paused: false,
            orcaExplicitlyDisconnected: sessionStore.isOrcaExplicitlyDisconnected
        )
        structuredWorkerTimer?.cancel()
        structuredWorkerTimer = nil
        if update.shouldClearDerived {
            _ = sessionStore.clearStructuredOrcaWorkers(context: buildSnapshotContext(now: now))
        }
    }

    private func pollStructuredWorkersOnce() {
        guard let reader = structuredWorkerReader,
              let ticket = structuredWorkerPollGate.beginBackgroundPoll() else {
            return
        }

        let runningOrca = NSRunningApplication
            .runningApplications(withBundleIdentifier: WindowTrackerCore.orcaBundleID)
            .first(where: { !$0.isTerminated })

        if !structuredWorkerDataDirOverridden && runningOrca == nil {
            guard let cancelled = structuredWorkerPollGate.handleOrcaNotRunning(capturedEpoch: ticket.epoch) else {
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.isStarted,
                      self.structuredWorkerPollGate.shouldApplyOnMainThread(capturedEpoch: ticket.epoch) else {
                    return
                }
                let now = Date().timeIntervalSince1970
                let ctx = self.buildSnapshotContext(now: now)
                let res = self.sessionStore.reconcileStructuredOrcaWorkers(
                    activeWorkers: [],
                    terminalOutcomesByDispatchId: cancelled,
                    hostBinding: nil,
                    context: ctx
                )
                if res.changed {
                    self.syncFromSessionStore(emitSoundAlerts: false, now: now)
                }
            }
            return
        }

        let nowWallMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let pollResult = reader.poll(previouslyTrackedDispatchIds: ticket.previousDispatchIds, nowWallMs: nowWallMs)

        // Fence stale in-flight results & coalesce unchanged polls (avoids redundant main-thread rebuilds).
        guard structuredWorkerPollGate.commitBackgroundPoll(
            capturedEpoch: ticket.epoch,
            result: pollResult,
            nowWallMs: nowWallMs
        ) else {
            return
        }

        let hostBinding: HostBinding = {
            if let orca = runningOrca,
               orca.processIdentifier > 0,
               let launchDate = orca.launchDate {
                let startMs = Int64((launchDate.timeIntervalSince1970 * 1000.0).rounded())
                if startMs > 0 {
                    return HostBinding(
                        bundleId: WindowTrackerCore.orcaBundleID,
                        pid: orca.processIdentifier,
                        startedAtMs: startMs,
                        confidence: .exactPID,
                        verified: true
                    )
                }
            }
            return HostBinding(
                bundleId: WindowTrackerCore.orcaBundleID,
                pid: nil,
                startedAtMs: nil,
                confidence: .bundleOnly,
                verified: true
            )
        }()

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isStarted,
                  self.structuredWorkerPollGate.shouldApplyOnMainThread(capturedEpoch: ticket.epoch) else {
                return
            }
            let now = Date().timeIntervalSince1970
            let ctx = self.buildSnapshotContext(now: now)
            let res = self.sessionStore.reconcileStructuredOrcaWorkers(
                activeWorkers: pollResult.activeWorkers,
                terminalOutcomesByDispatchId: pollResult.terminalOutcomesByDispatchId,
                hostBinding: hostBinding,
                context: ctx
            )
            if res.changed {
                self.syncFromSessionStore(emitSoundAlerts: false, now: now)
            }
        }
    }

    private func pollCrossPetBridge() {
        guard stateMachine.config.crosspetBridgeEnabled else {
            stopCrossPetTimer()
            return
        }
        let now = Date().timeIntervalSince1970
        let events = CrossPetBridgeCore.scanDirectory(at: stateMachine.config.crosspetStateDir, now: now)
        guard !events.isEmpty else { return }

        var mutated = false
        for ev in events {
            let sig = "\(ev.timestamp)|\(ev.state.rawValue)|\(ev.activity?.rawValue ?? "")|\(ev.toolName ?? "")|\(ev.asyncAskTs ?? -1.0)"
            if lastCrosspetSignatureByBot[ev.botId] == sig {
                continue
            }
            lastCrosspetSignatureByBot[ev.botId] = sig
            // Never execute local TTS commands or verify handshakes from CrossPet bridge events.
            let event = Event(
                type: .agentStatus,
                source: .hook,
                harness: HarnessIdNormalizer.normalizeOrExternal(ev.botId),
                eventId: "crosspet_\(ev.botId)_\(Int64((ev.timestamp * 1000.0).rounded()))",
                occurredAtMs: Int64((ev.timestamp * 1000.0).rounded()),
                state: ev.state,
                activity: ev.activity
            )
            _ = sessionStore.ingest(
                event: event,
                provenance: EventProvenance(isAuthenticated: false, transport: .manualCLI, isReplay: false),
                context: buildSnapshotContext(now: now)
            )
            mutated = true
        }
        if mutated {
            syncFromSessionStore(emitSoundAlerts: false, now: now)
        }
    }

    private func ensureRenderTimerRunning(now: Double) {
        let desiredMs = desiredRenderIntervalMs(now: now)
        if renderTimer != nil && currentRenderIntervalMs == desiredMs {
            return
        }
        stopRenderTimer()
        currentRenderIntervalMs = desiredMs
        lastTickTime = now
        let t = DispatchSource.makeTimerSource(queue: .main)
        let leewayMs = desiredMs <= 16 ? 2 : 18
        t.schedule(
            deadline: .now() + .milliseconds(desiredMs),
            repeating: .milliseconds(desiredMs),
            leeway: .milliseconds(leewayMs)
        )
        t.setEventHandler { [weak self] in
            self?.renderTick()
        }
        t.resume()
        renderTimer = t
    }

    private func stopRenderTimer() {
        renderTimer?.cancel()
        renderTimer = nil
    }

    private func renderTick() {
        let now = Date().timeIntervalSince1970
        let dt = max(0.001, min(0.18, now - lastTickTime))
        lastTickTime = now

        let beforePause = (stateMachine.config.paused, stateMachine.config.pauseUntil)
        let stillActive = stateMachine.tick(dt: dt, now: now)
        let afterPause = (stateMachine.config.paused, stateMachine.config.pauseUntil)
        if beforePause != afterPause {
            persistConfig(stateMachine.config)
            syncPauseExpiryTimer(now: now)
            syncStructuredWorkerPollingState(now: now)
            syncFromSessionStore(emitSoundAlerts: false, now: now)
            return
        }

        if isStageVisible {
            syncAllPetWindows(now: now)
            if stillActive {
                let desiredMs = desiredRenderIntervalMs(now: now)
                if desiredMs != currentRenderIntervalMs {
                    ensureRenderTimerRunning(now: now)
                }
            }
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
        if !stillActive {
            syncRuntimeState(now: now)
        }
    }

    private func syncAllPetWindows(now: Double, syncPreview: Bool = true) {
        let cfg = stateMachine.config
        let bots = stateMachine.orderedVisibleBots
        let activeIds = Set(bots.map { $0.botId })
        if let activeDragId = draggingBotId,
           bots.first(where: { $0.botId == activeDragId })?.isDragging != true {
            draggingBotId = nil
            frozenStationaryPositionsDuringDrag.removeAll()
            updateInteractionGuard()
        }
        pruneStaleWindows(keeping: activeIds)

        let spriteSize = CGSize(width: stateMachine.spriteWidth, height: stateMachine.spriteHeight)
        let defaultBaselineY = currentDefaultBaselineY(config: cfg)
        let bubbleBias = SlotAllocator.bubbleBias(for: stateMachine.resolvedDockMode)
        let isDark = PixelBubbleRenderer.isSystemDarkMode()
        let reduceMotion = shouldReduceMotion
        let badgeFrame = Int(now * 4.0)

        var plannedBubbles: [String: PlannedBubblePlacement] = [:]
        var displayBotsById: [String: StageBotState] = [:]

        transientFocusNotices = transientFocusNotices.filter { $0.value.expiresAt > now }

        let petWindowWidth = spriteSize.width + 2.0 * PetSpriteView.paddingX(for: spriteSize)
        let petWindowHeight = spriteSize.height
            + PetSpriteView.paddingTop(for: spriteSize)
            + PetSpriteView.paddingBottom(for: spriteSize)
        let placementCandidates: [SlotAllocator.ScreenPlacementCandidate] = bots.map { bot in
            let rawPos = screenPosition(for: bot, defaultBaselineY: defaultBaselineY)
            let priorityRank: Int = {
                var rank = 0
                if bot.urgency == .asking { rank += 1000 }
                if stateMachine.behaviorPolicy.effectiveKeepVisibleWhileWorking(for: bot.botId),
                   (bot.urgency == .working || bot.urgency == .asking) {
                    rank += 500
                }
                if bot.isPinned { rank += 250 }
                if bot.isAnchored { rank += 100 }
                return rank
            }()
            return SlotAllocator.ScreenPlacementCandidate(
                botId: bot.botId,
                position: rawPos,
                isDragging: bot.isDragging,
                isPeeking: cfg.edgePeekEnabled && bot.peekEdge != .none,
                priorityRank: priorityRank
            )
        }
        let resolvedScreenPositions: [String: CGPoint] = {
            if draggingBotId != nil {
                let stationaryOrFrozenCandidates = placementCandidates.map { cand -> SlotAllocator.ScreenPlacementCandidate in
                    if !cand.isDragging, let frozen = frozenStationaryPositionsDuringDrag[cand.botId] {
                        return SlotAllocator.ScreenPlacementCandidate(
                            botId: cand.botId,
                            position: frozen,
                            isDragging: false,
                            isPeeking: true,
                            priorityRank: cand.priorityRank
                        )
                    }
                    return cand
                }
                var resolved = SlotAllocator.resolveNonOverlappingScreenPositions(
                    candidates: stationaryOrFrozenCandidates,
                    windowWidth: petWindowWidth,
                    windowHeight: petWindowHeight,
                    minHorizontalGap: 6.0,
                    screenFrames: lastScreenFrames
                )
                for (botId, frozenPos) in frozenStationaryPositionsDuringDrag where activeIds.contains(botId) {
                    resolved[botId] = frozenPos
                }
                return resolved
            } else {
                let resolved = SlotAllocator.resolveNonOverlappingScreenPositions(
                    candidates: placementCandidates,
                    windowWidth: petWindowWidth,
                    windowHeight: petWindowHeight,
                    minHorizontalGap: 6.0,
                    screenFrames: lastScreenFrames
                )
                lastResolvedPositionsByBot = resolved
                return resolved
            }
        }()

        for bot in bots {
            let displayBot: StageBotState = {
                guard let notice = transientFocusNotices[bot.botId] else { return bot }
                var copy = bot
                if let existing = bot.bubble, existing.kind == .asking || bot.urgency == .asking {
                    copy.bubble = PetBubble(
                        text: "\(existing.text) · \(notice.text)",
                        kind: existing.kind,
                        isFromTTS: existing.isFromTTS,
                        wasStreamingTTS: existing.wasStreamingTTS,
                        source: existing.source,
                        ttsDedupKey: existing.ttsDedupKey,
                        createdAt: existing.createdAt,
                        expiresAt: existing.expiresAt,
                        hardExpiresAt: existing.hardExpiresAt,
                        alpha: 1.0,
                        cwdBasename: existing.cwdBasename,
                        badgeLabel: existing.badgeLabel
                    )
                } else {
                    copy.bubble = PetBubble(
                        text: notice.text,
                        kind: .chat,
                        isFromTTS: false,
                        source: "host-focus",
                        createdAt: now,
                        expiresAt: notice.expiresAt,
                        hardExpiresAt: notice.expiresAt,
                        alpha: 1.0,
                        cwdBasename: bot.cwdBasename,
                        badgeLabel: bot.badgeSpec?.label
                    )
                }
                return copy
            }()
            displayBotsById[bot.botId] = displayBot
            let pack: LoadedPetPack
            let previewOverride = previewCoordinator.overridePetPackId(for: bot.botId, now: now)
            if previewOverride.hasOverride, let target = EntityKeyBridge.petTarget(from: bot.botId) {
                pack = resolvePreviewPack(target: target, petPackId: previewOverride.petPackId, config: cfg)
            } else if bot.isEphemeralGuide {
                let guide = BotRegistry.onboardingGuideProfile(language: cfg.language, config: cfg)
                pack = petResolver.proceduralPack(for: guide)
            } else if let harness = bot.harness, bot.target == .harness(harness) {
                pack = petResolver.resolveHarness(for: harness, config: cfg, orcaBotRegistry: botRegistry).pack
            } else {
                let profile = botRegistry.profile(for: bot.botId, config: cfg)
                pack = petResolver.resolvePack(for: profile, config: cfg)
            }
            let pos = resolvedScreenPositions[bot.botId]
                ?? screenPosition(for: bot, defaultBaselineY: defaultBaselineY)

            let pair: PetWindowPair
            if let existing = petWindows[bot.botId] {
                pair = existing
            } else {
                let created = PetWindowPair(botId: bot.botId, initialSize: spriteSize, delegate: self)
                let screenForPos = NSScreen.screens.first(where: { $0.frame.contains(pos) }) ?? NSScreen.main
                created.setSuppressedForFullscreen(cfg.hideInFullscreen && windowTracker.isFullscreen(on: screenForPos))
                created.setOptionPassthrough(isOptionPassthroughActive)
                petWindows[bot.botId] = created
                pair = created
            }

            let petScreen = NSScreen.screens.first(where: { $0.frame.contains(pos) }) ?? pair.petPanel.screen
            pair.setSuppressedForFullscreen(cfg.hideInFullscreen && windowTracker.isFullscreen(on: petScreen))

            let targetPeekOffset = cfg.edgePeekEnabled
                ? SlotAllocator.peekOffsetX(edge: bot.peekEdge, spriteWidth: stateMachine.spriteWidth, revealed: bot.peekRevealed)
                : 0.0
            let currentPeekOffset: Double = {
                if reduceMotion { return targetPeekOffset }
                let prev = smoothedPeekOffsetByBot[bot.botId] ?? targetPeekOffset
                let diff = targetPeekOffset - prev
                return abs(diff) <= 0.75 ? targetPeekOffset : (prev + diff * 0.28)
            }()
            smoothedPeekOffsetByBot[bot.botId] = currentPeekOffset

            if cfg.edgePeekEnabled && bot.peekEdge != .none {
                let tuckedOffset = SlotAllocator.peekOffsetX(edge: bot.peekEdge, spriteWidth: stateMachine.spriteWidth, revealed: false)
                let revealedRect = CGRect(
                    x: Double(pos.x) - stateMachine.spriteWidth * 0.5,
                    y: Double(pos.y),
                    width: stateMachine.spriteWidth,
                    height: stateMachine.spriteHeight
                )
                let tuckedRect = revealedRect.offsetBy(dx: tuckedOffset, dy: 0.0)
                pair.peekUnionScreenRect = revealedRect.union(tuckedRect)
            } else {
                pair.peekUnionScreenRect = nil
            }

            let preferredExtKey = stateMachine.preferredExtendedKey(for: bot.botId)
            let loops = pack.shouldLoop(for: bot.animation, preferredExtendedKey: preferredExtKey)
            let frameIdx: Int = {
                if cfg.animationActivity.isStaticOff { return 0 }
                if loops { return bot.frameIndex }
                let count = max(1, pack.durations(for: bot.animation, preferredExtendedKey: preferredExtKey).count)
                return min(max(0, bot.frameIndex), count - 1)
            }()
            let resolvedFrame = pack.frame(
                for: bot.animation,
                preferredExtendedKey: preferredExtKey,
                index: frameIdx
            )
            let displayAct = stateMachine.displayActivity(for: bot.botId, now: now)
            let badgeImage: CGImage?
            let badgeKey: String
            if let act = displayAct,
               ActivityBadgePolicy.shouldShowBadge(activity: act, usedExtended: resolvedFrame.usedExtended),
               let badgeKind = ActivityBadgeKind(rawValue: act.rawValue) {
                badgeImage = ActivityBadgeRenderer.renderBadge(kind: badgeKind, frameIndex: badgeFrame, darkMode: isDark)
                badgeKey = "\(act.rawValue)|\(badgeFrame % badgeKind.frameCount)|\(isDark)"
            } else {
                badgeImage = nil
                badgeKey = ""
            }

            let countBadgeImage: CGImage?
            let countBadgeKey: String
            if let spec = bot.badgeSpec,
               let rendered = ActivityBadgeRenderer.renderSessionCountBadge(
                   count: spec.count,
                   hasAsking: spec.isAmber,
                   darkMode: isDark
               ) {
                countBadgeImage = rendered
                countBadgeKey = "\(spec.label)|\(spec.isAmber)|\(isDark)"
            } else {
                countBadgeImage = nil
                countBadgeKey = ""
            }

            let baseFacesLeft = (bot.animation == .runningLeft)
            let facingMirrored: Bool = {
                guard !bot.isMoving, let wantRight = bot.facingOverride else { return false }
                return wantRight ? baseFacesLeft : !baseFacesLeft
            }()
            let facingLeft: Bool = {
                if bot.animation == .runningLeft { return true }
                if bot.animation == .runningRight { return false }
                if let wantRight = bot.facingOverride { return !wantRight }
                return false
            }()

            let secondaryMotion = stateMachine.secondaryMotionProfile(
                for: bot.botId,
                reduceMotion: reduceMotion || cfg.animationActivity.isStaticOff,
                now: now
            )

            let hopOffset = pair.updateSprite(
                bot: bot,
                pack: pack,
                spriteSize: spriteSize,
                screenCenterX: Double(pos.x),
                screenBottomY: Double(pos.y),
                visible: isStageVisible,
                reduceMotion: reduceMotion,
                now: now,
                peekOffsetX: currentPeekOffset,
                badgeImage: badgeImage,
                badgeKey: badgeKey,
                preferredExtendedKey: preferredExtKey,
                facingMirrored: facingMirrored,
                facingLeft: facingLeft,
                sessionCountBadgeImage: countBadgeImage,
                sessionCountBadgeKey: countBadgeKey,
                secondaryMotion: secondaryMotion,
                preResolvedFrame: resolvedFrame,
                pixelParticlesEnabled: cfg.pixelParticlesEnabled,
                animationActivity: cfg.animationActivity
            )

            if isStageVisible,
               let plan = pair.planBubblePlacement(
                   bot: displayBot,
                   spriteSize: spriteSize,
                   screenCenterX: Double(pos.x) + currentPeekOffset,
                   screenBottomY: Double(pos.y),
                   hopOffset: hopOffset,
                   language: cfg.language,
                   horizontalBias: bot.isAnchored ? .centered : bubbleBias,
                   screenFrames: lastScreenFrames,
                   isDark: isDark,
                   reduceMotion: reduceMotion,
                   now: now,
                   cwdBasename: displayBot.cwdBasename,
                   bubbleStyle: cfg.bubbleStyle
               ) {
                plannedBubbles[bot.botId] = plan
            }
        }

        resolveBubbleCollisions(&plannedBubbles)

        for bot in bots {
            guard let pair = petWindows[bot.botId] else { continue }
            let displayBot = displayBotsById[bot.botId] ?? bot
            pair.applyBubblePlacement(
                plannedBubbles[bot.botId],
                bot: displayBot,
                language: cfg.language,
                isDark: isDark,
                cwdBasename: displayBot.cwdBasename,
                bubbleStyle: cfg.bubbleStyle
            )
        }

        syncInteractionOverlay(now: now, isDark: isDark)
        if !petWindows.isEmpty {
            isFullscreenHidden = cfg.hideInFullscreen && petWindows.values.allSatisfy { $0.isFullscreenSuppressed }
        }
        if syncPreview {
            syncPreviewOverlay(now: now)
        }
    }

    // MARK: - Ephemeral Desktop Pet Preview / Try-On (Zero Config Mutation)

    /// Briefly previews an installed pet appearance on desktop for `target` without mutating config,
    /// persisted state, or live sessions. Safe when the bot has no active session and under rapid switching.
    @discardableResult
    func previewPetAppearance(
        target: PetTarget,
        petPackId: String?,
        displayName: String? = nil,
        durationSec: Double = StagePreviewCoordinator.defaultDurationSec
    ) -> UInt64 {
        let request = StagePetPreviewRequest(
            target: target,
            petPackId: petPackId,
            displayName: displayName,
            durationSec: durationSec
        )
        let now = Date().timeIntervalSince1970
        let hasLiveVisible = isStageVisible && stateMachine.orderedVisibleBots.contains(where: { $0.botId == request.entityId })
        let result = previewCoordinator.beginPreview(
            request: request,
            hasLiveStageBot: hasLiveVisible,
            now: now
        )
        if result.replaced?.entityId != result.state.entityId {
            closePreviewWindowOnly()
        }
        previewFrameIndex = 0
        previewFrameElapsed = 0.0
        previewLastTickTime = now
        schedulePreviewExpiryTimer(for: result.state, now: now)
        if isStageVisible {
            syncAllPetWindows(now: now)
        } else {
            syncPreviewOverlay(now: now)
        }
        ensurePreviewAnimationTimerIfNeeded(now: now)
        return result.state.generation
    }

    /// Convenience overload accepting canonical `"orca:<slug>"`, bare Orca slug, or harness ID/alias.
    @discardableResult
    func previewPetAppearance(
        botId: String,
        petPackId: String?,
        displayName: String? = nil,
        durationSec: Double = StagePreviewCoordinator.defaultDurationSec
    ) -> UInt64? {
        guard let target = StagePreviewCoordinator.resolveTarget(from: botId) else {
            return nil
        }
        return previewPetAppearance(
            target: target,
            petPackId: petPackId,
            displayName: displayName,
            durationSec: durationSec
        )
    }

    /// Cancels an active preview and immediately restores the bot's saved appearance (or removes
    /// the ephemeral preview window if there is no live session on stage).
    func cancelPetPreview(target: PetTarget? = nil, generation: UInt64? = nil) {
        guard previewCoordinator.cancelPreview(target: target, generation: generation) != nil else {
            return
        }
        stopPreviewTimers()
        closePreviewWindowOnly()
        if isStageVisible {
            syncAllPetWindows(now: Date().timeIntervalSince1970)
        }
    }

    func cancelPetPreview(botId: String, generation: UInt64? = nil) {
        guard let target = StagePreviewCoordinator.resolveTarget(from: botId) else {
            return
        }
        cancelPetPreview(target: target, generation: generation)
    }

    /// Explicit restore alias for Settings Cancel/Close handlers. Never writes config or state.
    func restorePetAppearanceAfterPreview(target: PetTarget? = nil) {
        cancelPetPreview(target: target, generation: nil)
    }

    private func resolvePreviewPack(target: PetTarget, petPackId: String?, config: StageConfig) -> LoadedPetPack {
        let previewConfig = StagePreviewCoordinator.previewConfig(
            base: config,
            target: target,
            petPackId: petPackId
        )
        switch target {
        case .harness(let harness):
            return petResolver.resolveHarness(for: harness, config: previewConfig, orcaBotRegistry: botRegistry).pack
        case .orcaBot(let rawSlug):
            let entityId = StagePreviewCoordinator.canonicalEntityId(for: .orcaBot(botId: rawSlug))
            let profile = botRegistry.profile(for: entityId, config: previewConfig)
            return petResolver.resolvePack(for: profile, config: previewConfig)
        }
    }

    /// Canonical managed-pack paths currently held by an active desktop try-on or a visible
    /// live stage pet. SettingsModel rechecks this before confirmation and again before staging.
    private func occupiedManagedPackPaths() -> Set<String> {
        var paths = Set<String>()
        let now = Date().timeIntervalSince1970
        let config = stateMachine.config

        if let preview = previewCoordinator.activePreview(at: now) {
            let previewPack = resolvePreviewPack(
                target: preview.target,
                petPackId: preview.petPackId,
                config: config
            )
            if let path = PetPackBindingResolver.userCanonicalPath(for: previewPack) {
                paths.insert(path)
            }
        }

        for bot in stateMachine.orderedVisibleBots {
            if bot.isEphemeralGuide { continue }
            let pack: LoadedPetPack
            if let harness = bot.harness, bot.target == .harness(harness) {
                pack = petResolver.resolveHarness(
                    for: harness,
                    config: config,
                    orcaBotRegistry: botRegistry
                ).pack
            } else {
                let profile = botRegistry.profile(for: bot.botId, config: config)
                pack = petResolver.resolvePack(for: profile, config: config)
            }
            if let path = PetPackBindingResolver.userCanonicalPath(for: pack) {
                paths.insert(path)
            }
        }
        return paths
    }

    private func syncPreviewOverlay(now: Double) {
        if let expired = previewCoordinator.expireIfNeeded(now: now) {
            stopPreviewTimers()
            closePreviewWindowOnly()
            if isStageVisible && stateMachine.orderedVisibleBots.contains(where: { $0.botId == expired.entityId }) {
                syncAllPetWindows(now: now, syncPreview: false)
            }
            return
        }
        guard let preview = previewCoordinator.activePreview(at: now) else {
            closePreviewWindowOnly()
            return
        }
        // If this bot is actively visible inside `petWindows`, its live window renders the overridden pack in-place.
        if isStageVisible,
           stateMachine.orderedVisibleBots.contains(where: { $0.botId == preview.entityId }),
           petWindows[preview.entityId] != nil {
            closePreviewWindowOnly()
            return
        }
        // Never leak a preview window over a locked screen.
        if OrcaWindowTracker.isScreenLocked() {
            closePreviewWindowOnly()
            return
        }

        let cfg = stateMachine.config
        let spriteSize = CGSize(width: stateMachine.spriteWidth, height: stateMachine.spriteHeight)
        let pack = resolvePreviewPack(target: preview.target, petPackId: preview.petPackId, config: cfg)
        let activeFrame = NSScreen.main?.visibleFrame
            ?? lastScreenFrames.first
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let pos: CGPoint = {
            if let raw = stateMachine.rawPlacement(for: preview.entityId) {
                let resolved = raw.resolvedPoint(orcaFrame: lastOrcaAppKitFrame)
                let clamped = PetGeometry.clampAnchor(
                    centerX: resolved.x,
                    bottomY: resolved.y,
                    spriteWidth: Double(spriteSize.width),
                    spriteHeight: Double(spriteSize.height),
                    screenFrames: lastScreenFrames.isEmpty ? [activeFrame] : lastScreenFrames
                )
                return CGPoint(x: clamped.x, y: clamped.y)
            }
            let effectiveEdge = SlotAllocator.effectiveDockEdge(for: cfg.displayMode, configured: cfg.dockEdge)
            var occupiedScreenCenters: [String: Double] = [:]
            if isStageVisible {
                let defaultBaselineY: Double = {
                    if cfg.displayMode == .desktop, let visibleFrame = lastScreenFrames.first {
                        return SlotAllocator.desktopBaselineY(
                            visibleFrame: visibleFrame,
                            inset: StagePreviewCoordinator.desktopBottomInsetPt
                        )
                    }
                    return SlotAllocator.freeRoamBaselineY(
                        orcaAppKitFrame: lastOrcaAppKitFrame,
                        spriteHeight: stateMachine.spriteHeight,
                        dockEdge: effectiveEdge,
                        bottomSafeInset: cfg.bottomSafeInset
                    )
                }()
                for liveBot in stateMachine.orderedVisibleBots where liveBot.botId != preview.entityId {
                    let livePos = screenPosition(for: liveBot, defaultBaselineY: defaultBaselineY)
                    occupiedScreenCenters[liveBot.botId] = Double(livePos.x)
                }
            }
            let slotX = StagePreviewCoordinator.resolvePreviewSlotX(
                entityId: preview.entityId,
                occupiedScreenCenters: occupiedScreenCenters,
                stageMinX: Double(activeFrame.minX),
                stageWidth: Double(activeFrame.width),
                spriteWidth: Double(spriteSize.width),
                dockEdge: effectiveEdge
            )
            let baselineY = SlotAllocator.desktopBaselineY(
                visibleFrame: activeFrame,
                inset: StagePreviewCoordinator.desktopBottomInsetPt
            )
            return CGPoint(x: Double(activeFrame.minX) + slotX, y: baselineY)
        }()

        let pair: PetWindowPair
        if let existing = previewWindowPair, previewWindowEntityId == preview.entityId {
            pair = existing
        } else {
            closePreviewWindowOnly()
            let created = PetWindowPair(botId: preview.entityId, initialSize: spriteSize, delegate: self)
            created.isPreviewClickThrough = true
            previewWindowPair = created
            previewWindowEntityId = preview.entityId
            pair = created
        }

        let screenForPos = NSScreen.screens.first(where: { $0.frame.contains(pos) }) ?? NSScreen.main
        pair.setSuppressedForFullscreen(cfg.hideInFullscreen && windowTracker.isFullscreen(on: screenForPos))
        pair.setOptionPassthrough(false)

        let profile = botRegistry.profile(for: preview.entityId, config: cfg)
        let label = preview.displayName ?? profile.displayName
        let dummyState = StageBotState.ephemeralPreview(
            botId: preview.entityId,
            displayName: label,
            accentColorHex: profile.accentColorHex,
            screenCenterX: Double(pos.x),
            screenBottomY: Double(pos.y),
            frameIndex: previewFrameIndex,
            now: now
        )
        _ = pair.updateSprite(
            bot: dummyState,
            pack: pack,
            spriteSize: spriteSize,
            screenCenterX: Double(pos.x),
            screenBottomY: Double(pos.y),
            visible: true,
            reduceMotion: shouldReduceMotion,
            now: now
        )
        pair.hideBubble()
        ensurePreviewAnimationTimerIfNeeded(now: now)
    }

    private func schedulePreviewExpiryTimer(for state: StagePetPreviewState, now: Double) {
        previewExpiryTimer?.cancel()
        let delay = max(0.05, state.expiresAt - now)
        let gen = state.generation
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            self?.cancelPetPreview(target: nil, generation: gen)
        }
        timer.resume()
        previewExpiryTimer = timer
    }

    private func ensurePreviewAnimationTimerIfNeeded(now: Double) {
        guard previewWindowPair != nil else {
            previewAnimationTimer?.cancel()
            previewAnimationTimer = nil
            return
        }
        guard previewAnimationTimer == nil else { return }
        previewLastTickTime = now
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + .milliseconds(140), repeating: .milliseconds(140), leeway: .milliseconds(25))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let tNow = Date().timeIntervalSince1970
            guard let preview = self.previewCoordinator.activePreview(at: tNow) else {
                self.stopPreviewTimers()
                self.closePreviewWindowOnly()
                return
            }
            let pack = self.resolvePreviewPack(
                target: preview.target,
                petPackId: preview.petPackId,
                config: self.stateMachine.config
            )
            let durs = pack.durations(for: .idle)
            let dt = max(0.001, min(0.5, tNow - self.previewLastTickTime))
            self.previewLastTickTime = tNow
            self.previewFrameElapsed += dt
            if !durs.isEmpty {
                let idx = self.previewFrameIndex % durs.count
                let frameDur = max(0.08, durs[idx])
                if self.previewFrameElapsed >= frameDur {
                    self.previewFrameElapsed -= frameDur
                    self.previewFrameIndex = (idx + 1) % durs.count
                }
            }
            self.syncPreviewOverlay(now: tNow)
        }
        t.resume()
        previewAnimationTimer = t
    }

    private func stopPreviewTimers() {
        previewExpiryTimer?.cancel()
        previewExpiryTimer = nil
        previewAnimationTimer?.cancel()
        previewAnimationTimer = nil
    }

    private func closePreviewWindowOnly() {
        previewWindowPair?.close()
        previewWindowPair = nil
        previewWindowEntityId = nil
    }

    private func clearPreviewOverlay() {
        _ = previewCoordinator.reset()
        stopPreviewTimers()
        closePreviewWindowOnly()
    }

    private func syncInteractionOverlay(now: Double, isDark: Bool) {
        let active = (stateMachine.config.interactionEffectsEnabled && !stateMachine.config.animationActivity.isStaticOff)
            ? stateMachine.activeInteractions(now: now)
            : []
        guard isStageVisible, !active.isEmpty else {
            if lastOverlayHadLinks {
                lastOverlayHadLinks = false
                interactionOverlay.update(links: [], screenFrame: .zero, darkMode: isDark)
            }
            return
        }

        let reduceMotion = shouldReduceMotion
        let particlesEnabled = stateMachine.config.pixelParticlesEnabled
        var links: [InteractionVisualLink] = []
        var unionRect: CGRect? = nil
        for ix in active {
            guard let fromPair = petWindows[ix.fromBot],
                  let toPair = petWindows[ix.toBot],
                  !fromPair.isFullscreenSuppressed,
                  !toPair.isFullscreenSuppressed else {
                continue
            }
            let fromPt = fromPair.spriteCenterScreenPoint()
            let toPt = toPair.spriteCenterScreenPoint()
            let duration = max(0.1, ix.expiresAt - ix.startedAt)
            let p = min(max((now - ix.startedAt) / duration, 0.0), 1.0)
            let timing = StardewInteractionTiming.evaluate(overallProgress: p)
            links.append(InteractionVisualLink(
                id: ix.id,
                fromPoint: fromPt,
                toPoint: toPt,
                kindRaw: ix.kind.rawValue,
                progress: CGFloat(p),
                summary: ix.summary.isEmpty ? nil : ix.summary,
                phaseProgress: CGFloat(timing.flightProgress),
                senderBurst: CGFloat(timing.senderBurst),
                receiverBurst: CGFloat(timing.receiverBurst),
                receiverBurstPhase: CGFloat(timing.receiverBurstPhase),
                reduceMotion: reduceMotion,
                particlesEnabled: particlesEnabled
            ))
            let pairBox = CGRect(
                x: min(fromPt.x, toPt.x) - 88.0,
                y: min(fromPt.y, toPt.y) - 64.0,
                width: abs(toPt.x - fromPt.x) + 176.0,
                height: abs(toPt.y - fromPt.y) + 196.0
            )
            unionRect = unionRect.map { $0.union(pairBox) } ?? pairBox
        }

        guard let frame = unionRect, !links.isEmpty else {
            if lastOverlayHadLinks {
                lastOverlayHadLinks = false
                interactionOverlay.update(links: [], screenFrame: .zero, darkMode: isDark)
            }
            return
        }
        lastOverlayHadLinks = true
        interactionOverlay.alphaValue = isFullscreenHidden ? 0.0 : 1.0
        interactionOverlay.update(links: links, screenFrame: frame.integral, darkMode: isDark)
    }

    private func resolveBubbleCollisions(_ plans: inout [String: PlannedBubblePlacement]) {
        guard plans.count > 1 else { return }
        let orderedIds = plans.keys.sorted { lhs, rhs in
            let a = plans[lhs]!.frame.minX
            let b = plans[rhs]!.frame.minX
            return a != b ? a < b : lhs < rhs
        }

        let padding: CGFloat = 6.0
        var placed: [CGRect] = []

        for id in orderedIds {
            guard var plan = plans[id] else { continue }
            let screen = plan.targetScreen
            let minX = screen.minX + 6.0
            let maxX = max(minX, screen.maxX - plan.frame.width - 6.0)

            var tries = 0
            while tries < 6 {
                guard let collider = placed.first(where: { $0.insetBy(dx: -padding * 0.5, dy: -padding * 0.5).intersects(plan.frame) }) else {
                    break
                }
                let shiftRightX = collider.maxX + padding
                let shiftLeftX = collider.minX - plan.frame.width - padding
                if shiftRightX <= maxX && abs(shiftRightX + plan.frame.width * 0.5 - plan.screenCenterX) <= plan.frame.width * 0.52 {
                    plan.frame.origin.x = shiftRightX.rounded()
                } else if shiftLeftX >= minX && abs(shiftLeftX + plan.frame.width * 0.5 - plan.screenCenterX) <= plan.frame.width * 0.52 {
                    plan.frame.origin.x = shiftLeftX.rounded()
                } else {
                    if plan.tailDirection == .down {
                        let liftedY = collider.maxY + padding
                        plan.frame.origin.y = min(liftedY, screen.maxY - plan.frame.height - 4.0).rounded()
                    } else {
                        let loweredY = collider.minY - plan.frame.height - padding
                        plan.frame.origin.y = max(loweredY, screen.minY + 4.0).rounded()
                    }
                }
                tries += 1
            }

            placed.append(plan.frame)
            plans[id] = plan
        }
    }

    private func hideAllPetWindows() {
        let animated = !shouldReduceMotion
        for pair in petWindows.values {
            pair.hideAll(animated: animated)
        }
        interactionOverlay.update(links: [], screenFrame: .zero, darkMode: PixelBubbleRenderer.isSystemDarkMode())
    }

    private func pruneStaleWindows(keeping activeIds: Set<String>) {
        for botId in Array(petWindows.keys) where !activeIds.contains(botId) {
            petWindows[botId]?.close()
            petWindows.removeValue(forKey: botId)
            smoothedPeekOffsetByBot.removeValue(forKey: botId)
        }
    }

    private func currentDefaultBaselineY(config cfg: StageConfig) -> Double {
        let effectiveEdge = SlotAllocator.effectiveDockEdge(for: cfg.displayMode, configured: cfg.dockEdge)
        if cfg.displayMode == .desktop, let visibleFrame = lastScreenFrames.first {
            return SlotAllocator.desktopBaselineY(
                visibleFrame: visibleFrame,
                inset: StagePreviewCoordinator.desktopBottomInsetPt
            )
        }
        return SlotAllocator.freeRoamBaselineY(
            orcaAppKitFrame: lastOrcaAppKitFrame,
            spriteHeight: stateMachine.spriteHeight,
            dockEdge: effectiveEdge,
            bottomSafeInset: cfg.bottomSafeInset
        )
    }

    private func screenPosition(for bot: StageBotState, defaultBaselineY: Double) -> CGPoint {
        if bot.isDragging || bot.isAnchored {
            return CGPoint(x: bot.anchoredX, y: bot.anchoredY)
        }
        return CGPoint(
            x: Double(lastOrcaAppKitFrame.minX) + bot.x,
            y: defaultBaselineY
        )
    }

    private func updateInteractionGuard() {
        windowTracker.setInteracting(draggingBotId != nil || isMenuOpen, graceSec: 0.15)
    }

    private func reloadAssetsAndBots(config: StageConfig, now: Double) {
        let generation = petResolver.beginDiscoveryGeneration()
        assetReloadQueue.async { [weak self] in
            guard let self else { return }
            let nextDiscovery = PetAssetLoader.discoverForStage(config: config, bundle: .main)
            DispatchQueue.main.async {
                guard self.petResolver.publishDiscovery(nextDiscovery, generation: generation) else {
                    return
                }
                self.botRegistry.reloadFromDisk()
                self.stateMachine.reloadResidents(now: now)
                self.settingsModel?.applyPublishedPetDiscoveryRefresh()
                self.syncRuntimeState(now: now)
                if self.isStageVisible {
                    self.syncAllPetWindows(now: now)
                }
            }
        }
    }

    /// Refreshes residents, selection and stage after `SettingsModel` published a newer discovery
    /// through the shared `PetResolver` (for example after moving a managed pack to the Trash).
    private func refreshStageAfterPublishedDiscovery() {
        let now = Date().timeIntervalSince1970
        botRegistry.reloadFromDisk()
        stateMachine.reloadResidents(now: now)
        syncRuntimeState(now: now)
        if isStageVisible {
            syncAllPetWindows(now: now)
        }
    }

    // MARK: - PetSpriteViewDelegate

    func petView(_ view: PetSpriteView, didChangeHover hovering: Bool) {
        let now = Date().timeIntervalSince1970
        stateMachine.setHovered(botId: view.botId, hovering: hovering, now: now)
        if !hovering,
           let pair = petWindows[view.botId],
           pair.peekUnionScreenRect != nil,
           pair.containsPeekHoverPoint(NSEvent.mouseLocation) {
            // Keep peek hovered while pointer remains inside the union of tucked + revealed frames.
        } else {
            stateMachine.setPeekHovered(botId: view.botId, hovered: hovering, now: now)
        }
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
    }

    func petView(_ view: PetSpriteView, didBeginDragAtScreenCenter center: CGPoint) {
        let now = Date().timeIntervalSince1970
        let baselineY = currentDefaultBaselineY(config: stateMachine.config)
        var frozen: [String: CGPoint] = [:]
        for bot in stateMachine.orderedVisibleBots where bot.botId != view.botId {
            frozen[bot.botId] = lastResolvedPositionsByBot[bot.botId]
                ?? screenPosition(for: bot, defaultBaselineY: baselineY)
        }
        frozenStationaryPositionsDuringDrag = frozen
        smoothedPeekOffsetByBot[view.botId] = 0.0
        draggingBotId = view.botId
        updateInteractionGuard()
        stateMachine.beginDrag(
            botId: view.botId,
            screenCenterX: Double(center.x),
            screenBottomY: Double(center.y),
            now: now
        )
        ensureRenderTimerRunning(now: now)
        syncAllPetWindows(now: now)
    }

    func petView(_ view: PetSpriteView, didDragToScreenCenter center: CGPoint) {
        stateMachine.updateDrag(
            botId: view.botId,
            screenCenterX: Double(center.x),
            screenBottomY: Double(center.y)
        )
        syncAllPetWindows(now: Date().timeIntervalSince1970)
    }

    func petView(_ view: PetSpriteView, didDropAtScreenCenter center: CGPoint) {
        let now = Date().timeIntervalSince1970
        let cfg = stateMachine.config
        let baselineY = currentDefaultBaselineY(config: cfg)
        let stationaryPositions: [CGPoint] = stateMachine.orderedVisibleBots.compactMap { bot in
            guard bot.botId != view.botId else { return nil }
            return frozenStationaryPositionsDuringDrag[bot.botId]
                ?? lastResolvedPositionsByBot[bot.botId]
                ?? screenPosition(for: bot, defaultBaselineY: baselineY)
        }
        let spriteSize = CGSize(width: stateMachine.spriteWidth, height: stateMachine.spriteHeight)
        let petWindowWidth = spriteSize.width + 2.0 * PetSpriteView.paddingX(for: spriteSize)
        let petWindowHeight = spriteSize.height
            + PetSpriteView.paddingTop(for: spriteSize)
            + PetSpriteView.paddingBottom(for: spriteSize)
        let shouldAttachToOrca: Bool = {
            guard let bot = stateMachine.bots[view.botId] else { return false }
            if let harness = bot.harness { return harness.isOrca }
            if let harness = HarnessIdNormalizer.normalize(bot.botId) { return harness.isOrca }
            return true
        }()
        let dropBoundingRect: CGRect? = {
            guard shouldAttachToOrca,
                  let orca = stateMachine.orcaAppKitFrame,
                  orca.width >= 320.0,
                  orca.height >= 200.0,
                  orca.insetBy(dx: -40.0, dy: -40.0).contains(center) else {
                return nil
            }
            return orca
        }()
        let resolvedDropCenter = SlotAllocator.resolveDropPosition(
            droppedPosition: center,
            stationaryPositions: stationaryPositions,
            windowWidth: petWindowWidth,
            windowHeight: petWindowHeight,
            minHorizontalGap: 6.0,
            screenFrames: lastScreenFrames,
            boundingRect: dropBoundingRect
        )

        frozenStationaryPositionsDuringDrag.removeAll()
        stateMachine.endDrag(
            botId: view.botId,
            screenCenterX: Double(resolvedDropCenter.x),
            screenBottomY: Double(resolvedDropCenter.y),
            now: now
        )
        let finalDropCenter: CGPoint = {
            if let placement = stateMachine.bots[view.botId]?.placement {
                return CGPoint(x: placement.anchorX, y: placement.anchorY)
            }
            return resolvedDropCenter
        }()
        if cfg.edgePeekEnabled {
            let spriteW = stateMachine.spriteWidth
            let spriteH = stateMachine.spriteHeight
            let petFrame = CGRect(
                x: finalDropCenter.x - spriteW * 0.5,
                y: finalDropCenter.y,
                width: spriteW,
                height: spriteH
            )
            let visibleFrames = lastScreenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : lastScreenFrames
            let fullFrames = windowTracker.lastFullScreenFrames.isEmpty ? visibleFrames : windowTracker.lastFullScreenFrames
            let targetVisible = PetGeometry.bestScreenFrame(for: finalDropCenter, frames: visibleFrames)
            let targetFull = PetGeometry.bestScreenFrame(for: finalDropCenter, frames: fullFrames)
            let detectedEdge = WindowTrackerCore.detectEdgePeek(
                petFrame: petFrame,
                visibleFrame: targetVisible,
                adjacentScreenFrames: fullFrames,
                currentScreenFrame: targetFull
            )
            stateMachine.setPeekEdge(botId: view.botId, edge: detectedEdge, now: now)
        } else {
            stateMachine.setPeekEdge(botId: view.botId, edge: .none, now: now)
        }
        persistStageState(currentPersistedStateFromStateMachine())
        draggingBotId = nil
        updateInteractionGuard()
        ensureRenderTimerRunning(now: now)
        syncAllPetWindows(now: now)
    }

    func petViewDidCancelDrag(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        frozenStationaryPositionsDuringDrag.removeAll()
        stateMachine.cancelDrag(botId: view.botId, now: now)
        draggingBotId = nil
        updateInteractionGuard()
        syncAllPetWindows(now: now)
    }

    func petViewDidClick(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        _ = triggerPetClick(botId: view.botId, invocationSource: .userClick, now: now)
    }

    func petViewDidDoubleClick(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        guard let target = EntityKeyBridge.petTarget(from: view.botId) else { return }
        let outcome = OrcaWindowTracker.focusTarget(
            target,
            in: latestSnapshot,
            customHostApps: stateMachine.config.customHostApps
        )
        if !outcome.focused {
            showFocusFailureNotice(for: target.identifier, outcome: outcome, now: now)
        }
    }

    func petViewContextMenu(_ view: PetSpriteView) -> NSMenu? {
        if statusMenu == nil {
            attachToStatusMenu()
        }
        guard let statusMenu else {
            return nil
        }
        let target = EntityKeyBridge.petTarget(from: view.botId)
            ?? .orcaBot(botId: BotRegistry.onboardingGuideProfileId)
        return statusMenu.buildContextMenu(
            for: target,
            snapshot: latestSnapshot,
            options: buildMenuOptions(now: Date().timeIntervalSince1970)
        )
    }

    func petViewMenuItems(_ view: PetSpriteView) -> [PetContextMenuItem] {
        // Legacy menu items are disabled; unified v0.5.0 context menus come strictly from petViewContextMenu(_:).
        return []
    }

    private func showFocusFailureNotice(for entityId: String, outcome: HostActivationOutcome, now: Double) {
        let lang = stateMachine.config.language
        let message = outcome.localizedMessage(language: lang)
            ?? WindowTrackerCore.unrecognizedTerminalHint(language: lang)
        let expiry = now + 3.0
        transientFocusNotices[entityId] = (text: message, expiresAt: expiry)
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.05) { [weak self] in
            guard let self else { return }
            let t = Date().timeIntervalSince1970
            if let current = self.transientFocusNotices[entityId], t >= current.expiresAt {
                self.transientFocusNotices.removeValue(forKey: entityId)
                if self.isStageVisible {
                    self.syncAllPetWindows(now: t)
                }
            }
        }
    }

    func petView(_ view: PetSpriteView, didChangeMenuOpen open: Bool) {
        isMenuOpen = open
        updateInteractionGuard()
    }

    func petView(_ view: PetSpriteView, didSelectMenuAction action: PetContextMenuAction) {
        // Resolve PetTarget strictly via PersistedEntityKey (never PetTarget.fromLegacyBotId on "orca:<slug>").
        switch action {
        case .freeRoam(let botId):
            if let target = EntityKeyBridge.petTarget(from: botId) {
                handleStageAction(.freeRoam(target: target))
            }
        case .unpeek(let botId):
            if let target = EntityKeyBridge.petTarget(from: botId) {
                handleStageAction(.unpeek(target: target))
            }
        case .hideBot(let botId):
            if let target = EntityKeyBridge.petTarget(from: botId) {
                handleStageAction(.setHidden(target: target, hidden: true))
            }
        case .resetPositions:
            handleStageAction(.recallAllPets)
        case .closeStage:
            handleStageAction(.pause(durationSec: nil))
        }
    }

    @discardableResult
    private func triggerPetClick(
        botId: String,
        invocationSource: TTSSpeechInvocationSource,
        now: Double
    ) -> (result: PetClickResult?, speechDispatched: Bool) {
        guard let result = stateMachine.handlePetClicked(botId: botId, now: now) else {
            return (nil, false)
        }
        syncRuntimeState(now: now)
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
        var dispatched = false
        if result.shouldSpeak {
            // Unwrap internal `"orca:<slug>"` namespace to bare `<slug>` so external TTS servers
            // and custom commands match the clicked Bot's real voice instead of falling back to `default_bot`.
            let ttsBotSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: result.botId) ?? result.botId
            dispatched = ttsSpeaker.speak(
                botId: ttsBotSlug,
                text: result.phrase,
                language: result.language,
                emotion: result.emotion,
                invocationSource: invocationSource
            )
            if dispatched && ttsClient.isConfigured {
                ttsClient.boostPolling(forSeconds: 8.0)
            }
        }
        return (result, dispatched)
    }

    // MARK: - Static Helpers

    private static func extractOrcaSplitNamedBots(from config: StageConfig) -> Bool {
        if case .bool(let value)? = config.unknownFields[orcaSplitStorageKey] {
            return value
        }
        return true
    }

    private static func runtimeState(for config: StageConfig, now: Double) -> StageRuntimeState {
        if config.paused {
            return config.isPaused(at: now) ? .paused : .running
        }
        return config.enabled ? .running : .disabled
    }

    private static func pausedUntilMs(for config: StageConfig) -> Int64? {
        guard config.paused, let until = config.pauseUntil, until.isFinite else {
            return nil
        }
        return Int64((until * 1000.0).rounded())
    }

    private static func statusErrorMessage(_ status: ConfigStoreStatus) -> String? {
        switch status {
        case .missing, .valid, .migrated:
            return nil
        case .corrupt(let err, _):
            return "Corrupt configuration retained last valid copy: \(err)"
        case .futureVersion(let found, let supported, _):
            return "Future configuration schema v\(found) exceeds supported v\(supported); opened read-only."
        case .insecure(let err):
            return "Insecure configuration permissions/symlink rejected: \(err)"
        }
    }
}
