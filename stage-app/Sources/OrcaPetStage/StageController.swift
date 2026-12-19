import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

final class StageController: PetSpriteViewDelegate {
    static let versionString = "0.4.0"

    let startedAt: Double = Date().timeIntervalSince1970
    let port: UInt16

    private let configStore: ConfigStore
    private let stateStore: PetStateStore
    private let authTokenManager: AuthTokenManager
    private let botRegistry: BotRegistry
    private let petResolver: PetResolver
    private let stateMachine: StageStateMachine
    private let windowTracker: OrcaWindowTracker
    private let ttsClient: TTSClient
    private let ttsSpeaker: TTSSpeaker
    private let alertSoundPlayer: AlertSoundPlayer
    private let interactionOverlay: InteractionOverlayPanel
    private let httpServer: LocalHTTPServer

    private var petWindows: [String: PetWindowPair] = [:]
    private var renderTimer: DispatchSourceTimer?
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
    private var isMenuOpen: Bool = false
    private var smoothedPeekOffsetByBot: [String: Double] = [:]
    private var lastCrosspetSignatureByBot: [String: String] = [:]

    init() {
        let envPort = ProcessInfo.processInfo.environment["ORCA_PET_STAGE_PORT"].flatMap { UInt16($0) }
        self.port = envPort ?? 19882

        // Harden log file permissions if already created by LaunchAgent
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/orca-pet-stage.log")
        FilePermissions.hardenExistingFile(logURL)

        self.configStore = ConfigStore()
        self.stateStore = PetStateStore()
        self.authTokenManager = AuthTokenManager()
        let authToken = authTokenManager.loadOrCreateToken()

        let initialConfig = configStore.load()

        self.botRegistry = BotRegistry()
        let searchDirs = PetAssetLoader.defaultSearchDirectories(config: initialConfig)
        let discovery = PetAssetLoader.discoverAll(in: searchDirs)
        self.petResolver = PetResolver(discovery: discovery)

        let discoveredBotsCount = botRegistry.discoveredProfiles(config: initialConfig).count
        fputs("[OrcaPetStage] Discovered \(discoveredBotsCount) bot(s) and \(discovery.loadedCount) .codex-pet pack(s)\n", stderr)
        if !discovery.errors.isEmpty {
            fputs("[OrcaPetStage] Pet load warnings: \(discovery.errors)\n", stderr)
        }

        let registryRef = botRegistry
        let resolverRef = petResolver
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
        self.ttsSpeaker = TTSSpeaker(
            speakURLString: initialConfig.effectiveTTSSpeakURL(),
            speakCommand: initialConfig.effectiveTTSSpeakCommand(),
            allowNonLoopback: initialConfig.allowNonLoopbackTts
        )
        self.alertSoundPlayer = AlertSoundPlayer()
        self.interactionOverlay = InteractionOverlayPanel()
        self.httpServer = LocalHTTPServer(port: port, authToken: authToken)

        let smRef = stateMachine
        self.stateMachine.setFrameDurationsProvider { [weak smRef] botId, anim in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            let extKey = smRef?.bots[botId]?.activity?.rawValue
            return pack.durations(for: anim, preferredExtendedKey: extKey)
        }
    }

    func start() {
        windowTracker.onDecision = { [weak self] decision, screenFrames in
            self?.applyWindowDecision(decision, screenFrames: screenFrames)
        }

        ttsClient.onStatus = { [weak self] payload in
            guard let self else { return }
            let now = Date().timeIntervalSince1970
            if let payload {
                self.stateMachine.handleTTSStatus(payload, now: now)
            } else {
                self.stateMachine.handleTTSOffline(now: now)
            }
            self.syncRuntimeState()
            if self.isStageVisible {
                self.syncAllPetWindows(now: now)
            }
        }

        httpServer.requestHandler = { [weak self] req, reply in
            guard let self else {
                reply(.error("shutting_down", statusCode: 503, statusText: "Service Unavailable"))
                return
            }
            reply(self.handleHTTPRequest(req))
        }

        do {
            try httpServer.start()
        } catch {
            fputs("[OrcaPetStage] Failed to start HTTP server on 127.0.0.1:\(port): \(error)\n", stderr)
        }

        windowTracker.updateInputs(
            enabled: stateMachine.config.enabled,
            hasActiveBots: !stateMachine.isIdle,
            hostMode: stateMachine.config.hostMode,
            customHostApps: stateMachine.config.customHostApps,
            hideInFullscreen: stateMachine.config.hideInFullscreen
        )
        windowTracker.start()
        ttsClient.start()
        syncCrossPetTimer()
        syncRuntimeState()
    }

    func stop() {
        stopRenderTimer()
        stopOptionPassthroughTimer()
        stopCrossPetTimer()
        httpServer.stop()
        ttsClient.stop()
        ttsSpeaker.stop()
        alertSoundPlayer.stop()
        windowTracker.stop()
        interactionOverlay.orderOut(nil)
        interactionOverlay.close()
        for pair in petWindows.values {
            pair.close()
        }
        petWindows.removeAll()
    }

    // MARK: - Window & Adaptive Render Loop (60fps active, low-power idle, 0% CPU when hidden/empty)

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

    private func applyWindowDecision(_ decision: WindowTrackDecision, screenFrames: [CGRect]) {
        let now = Date().timeIntervalSince1970
        if !screenFrames.isEmpty {
            lastScreenFrames = screenFrames
            stateMachine.updateScreenFrames(screenFrames)
        }
        if let orcaFrame = decision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateOrcaFrame(orcaFrame)
        }
        stateMachine.updateActiveHost(decision.activeHost)

        let becameVisible = decision.visible && !isStageVisible
        isStageVisible = decision.visible

        // Evaluate fullscreen occlusion independently per pet screen (never hide secondary-screen pets for primary fullscreen).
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

        if decision.visible {
            if becameVisible {
                stateMachine.tick(dt: 0.016, now: now)
            }
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
        syncOptionPassthroughTimer()
    }

    private func syncRuntimeState() {
        let now = Date().timeIntervalSince1970
        let active = !stateMachine.isIdle
        windowTracker.updateInputs(
            enabled: stateMachine.config.enabled,
            hasActiveBots: active,
            hostMode: stateMachine.config.hostMode,
            customHostApps: stateMachine.config.customHostApps,
            hideInFullscreen: stateMachine.config.hideInFullscreen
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

    // MARK: - Option-Key Temporary Click-Through Timer (runs only when visible pets exist)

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

        // Also keep edge-peek hover stable across the union of tucked + revealed frames (no edge oscillation).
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

    // MARK: - Optional Read-Only CrossPet Bridge Timer (default off, zero overhead)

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
            let sig = "\(ev.timestamp)|\(ev.state.rawValue)|\(ev.activity?.rawValue ?? "")|\(ev.toolName ?? "")|\(ev.message ?? "")|\(ev.asyncAskTs ?? -1.0)"
            if lastCrosspetSignatureByBot[ev.botId] == sig {
                continue
            }
            lastCrosspetSignatureByBot[ev.botId] = sig
            stateMachine.handleEvent(
                bot: ev.botId,
                displayName: ev.character.capitalized,
                state: ev.state,
                message: ev.message,
                origin: .external,
                sourceLabel: ev.sourceLabel,
                activity: ev.activity,
                toolName: ev.toolName,
                asyncAskTs: ev.asyncAskTs,
                hostApp: ev.client,
                now: now
            )
            mutated = true
        }
        if mutated {
            drainAndPlaySoundAlerts(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                ensureRenderTimerRunning(now: now)
                syncAllPetWindows(now: now)
            }
        }
    }

    // MARK: - Native Alert Sound Gating

    private func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private func drainAndPlaySoundAlerts(now: Double) {
        let alerts = stateMachine.drainSoundAlerts()
        guard !alerts.isEmpty else { return }
        guard stateMachine.config.enabled, !isFullscreenHidden, !isScreenLocked() else { return }
        for alert in alerts {
            let soundKind: AlertSoundKind = (alert.kind == .asking) ? .asking : .done
            _ = alertSoundPlayer.play(kind: soundKind, dedupeKey: alert.dedupeKey, now: alert.timestamp)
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

        let stillActive = stateMachine.tick(dt: dt, now: now)
        drainAndPlaySoundAlerts(now: now)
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
            syncRuntimeState()
        }
    }

    private func syncAllPetWindows(now: Double) {
        let cfg = stateMachine.config
        let bots = stateMachine.orderedBots
        let activeIds = Set(bots.map { $0.botId })
        pruneStaleWindows(keeping: activeIds)

        let spriteSize = CGSize(width: stateMachine.spriteWidth, height: stateMachine.spriteHeight)
        let defaultBaselineY = SlotAllocator.freeRoamBaselineY(
            orcaAppKitFrame: lastOrcaAppKitFrame,
            spriteHeight: stateMachine.spriteHeight,
            dockEdge: cfg.dockEdge,
            bottomSafeInset: cfg.bottomSafeInset
        )
        let bubbleBias = SlotAllocator.bubbleBias(for: stateMachine.resolvedDockMode)
        let isDark = PixelBubbleRenderer.isSystemDarkMode()
        let reduceMotion = shouldReduceMotion
        let badgeFrame = Int(now * 4.0)

        var plannedBubbles: [String: PlannedBubblePlacement] = [:]

        for bot in bots {
            let profile = botRegistry.profile(for: bot.botId, config: cfg)
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            let pos = screenPosition(for: bot, defaultBaselineY: defaultBaselineY)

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

            // Re-evaluate fullscreen occlusion per pet's actual screen.
            let petScreen = pair.petPanel.screen ?? NSScreen.screens.first(where: { $0.frame.contains(pos) })
            pair.setSuppressedForFullscreen(cfg.hideInFullscreen && windowTracker.isFullscreen(on: petScreen))

            // Smooth horizontal edge-peek slide (snap instantly when Reduce Motion is enabled).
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

            // Union of tucked and revealed sprite rects eliminates edge-peek hover flicker during sliding.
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

            // Resolve optional Phase-2 extended animation row; show activity badge overlay when base 9 rows are used
            // or always for `asking` / `proud` unless an extended row explicitly covers it.
            let preferredExtKey = bot.activity?.rawValue
            let usedExtended = pack.hasExtendedAnimation(preferredExtKey)
            let badgeImage: CGImage?
            let badgeKey: String
            if let act = bot.activity,
               !usedExtended,
               let badgeKind = ActivityBadgeKind(rawValue: act.rawValue) {
                badgeImage = ActivityBadgeRenderer.renderBadge(kind: badgeKind, frameIndex: badgeFrame, darkMode: isDark)
                badgeKey = "\(act.rawValue)|\(badgeFrame % badgeKind.frameCount)|\(isDark)"
            } else {
                badgeImage = nil
                badgeKey = ""
            }

            let baseFacesLeft = (bot.animation == .runningLeft)
            let facingMirrored: Bool = {
                guard let wantRight = bot.facingOverride else { return false }
                return wantRight ? baseFacesLeft : !baseFacesLeft
            }()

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
                preferredExtendedKey: usedExtended ? preferredExtKey : nil,
                facingMirrored: facingMirrored
            )

            if isStageVisible,
               let plan = pair.planBubblePlacement(
                   bot: bot,
                   spriteSize: spriteSize,
                   screenCenterX: Double(pos.x) + currentPeekOffset,
                   screenBottomY: Double(pos.y),
                   hopOffset: hopOffset,
                   language: cfg.language,
                   horizontalBias: bot.isAnchored ? .centered : bubbleBias,
                   screenFrames: lastScreenFrames,
                   isDark: isDark,
                   reduceMotion: reduceMotion,
                   now: now
               ) {
                plannedBubbles[bot.botId] = plan
            }
        }

        // Resolve multi-bubble overlaps horizontally first, then vertically lift/drop if still overlapping
        resolveBubbleCollisions(&plannedBubbles)

        for bot in bots {
            guard let pair = petWindows[bot.botId] else { continue }
            pair.applyBubblePlacement(plannedBubbles[bot.botId], bot: bot, language: cfg.language, isDark: isDark)
        }

        syncInteractionOverlay(now: now, isDark: isDark)
        if !petWindows.isEmpty {
            isFullscreenHidden = cfg.hideInFullscreen && petWindows.values.allSatisfy { $0.isFullscreenSuppressed }
        }
    }

    private func syncInteractionOverlay(now: Double, isDark: Bool) {
        let active = stateMachine.config.interactionEffectsEnabled ? stateMachine.activeInteractions(now: now) : []
        guard isStageVisible, !active.isEmpty else {
            interactionOverlay.update(links: [], screenFrame: .zero, darkMode: isDark)
            return
        }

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
            let progress = CGFloat(min(max((now - ix.startedAt) / duration, 0.0), 1.0))
            links.append(InteractionVisualLink(
                id: ix.id,
                fromPoint: fromPt,
                toPoint: toPt,
                kindRaw: ix.kind.rawValue,
                progress: progress,
                summary: ix.summary.isEmpty ? nil : ix.summary
            ))
            let pairBox = CGRect(
                x: min(fromPt.x, toPt.x) - 64.0,
                y: min(fromPt.y, toPt.y) - 48.0,
                width: abs(toPt.x - fromPt.x) + 128.0,
                height: abs(toPt.y - fromPt.y) + 170.0
            )
            unionRect = unionRect.map { $0.union(pairBox) } ?? pairBox
        }

        guard let frame = unionRect, !links.isEmpty else {
            interactionOverlay.update(links: [], screenFrame: .zero, darkMode: isDark)
            return
        }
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
                // Try gentle horizontal separation first
                let shiftRightX = collider.maxX + padding
                let shiftLeftX = collider.minX - plan.frame.width - padding
                if shiftRightX <= maxX && abs(shiftRightX + plan.frame.width * 0.5 - plan.screenCenterX) <= plan.frame.width * 0.52 {
                    plan.frame.origin.x = shiftRightX.rounded()
                } else if shiftLeftX >= minX && abs(shiftLeftX + plan.frame.width * 0.5 - plan.screenCenterX) <= plan.frame.width * 0.52 {
                    plan.frame.origin.x = shiftLeftX.rounded()
                } else {
                    // Lift upward (or lower if bubble is flipped below pet)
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
        botRegistry.reloadFromDisk()
        let dirs = PetAssetLoader.defaultSearchDirectories(config: config)
        let nextDiscovery = PetAssetLoader.discoverAll(in: dirs)
        petResolver.updateDiscovery(nextDiscovery)
        stateMachine.reloadResidents(now: now)
        syncRuntimeState()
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
        let now = Date().timeIntervalSince1970
        stateMachine.updateDrag(
            botId: view.botId,
            screenCenterX: Double(center.x),
            screenBottomY: Double(center.y)
        )
        syncAllPetWindows(now: now)
    }

    func petView(_ view: PetSpriteView, didDropAtScreenCenter center: CGPoint) {
        let now = Date().timeIntervalSince1970
        stateMachine.endDrag(
            botId: view.botId,
            screenCenterX: Double(center.x),
            screenBottomY: Double(center.y),
            now: now
        )
        if stateMachine.config.edgePeekEnabled {
            let spriteW = stateMachine.spriteWidth
            let spriteH = stateMachine.spriteHeight
            let petFrame = CGRect(
                x: center.x - spriteW * 0.5,
                y: center.y,
                width: spriteW,
                height: spriteH
            )
            let visibleFrames = lastScreenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : lastScreenFrames
            let fullFrames = windowTracker.lastFullScreenFrames.isEmpty ? visibleFrames : windowTracker.lastFullScreenFrames
            let targetVisible = PetGeometry.bestScreenFrame(for: center, frames: visibleFrames)
            let targetFull = PetGeometry.bestScreenFrame(for: center, frames: fullFrames)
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
        draggingBotId = nil
        updateInteractionGuard()
        ensureRenderTimerRunning(now: now)
        syncAllPetWindows(now: now)
    }

    func petViewDidCancelDrag(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        stateMachine.cancelDrag(botId: view.botId, now: now)
        draggingBotId = nil
        updateInteractionGuard()
        syncAllPetWindows(now: now)
    }

    func petViewDidClick(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        _ = triggerPetClick(botId: view.botId, allowSpeakOverride: nil, now: now)
    }

    func petViewDidDoubleClick(_ view: PetSpriteView) {
        let hostHint = stateMachine.bots[view.botId]?.hostApp ?? view.botId
        _ = OrcaWindowTracker.activateHostApp(
            hostHint: hostHint,
            hostMode: stateMachine.config.hostMode,
            customHostApps: stateMachine.config.customHostApps
        )
    }

    func petViewMenuItems(_ view: PetSpriteView) -> [PetContextMenuItem] {
        let botState = stateMachine.bots[view.botId]
        return PetContextMenuModel.buildItems(
            botId: view.botId,
            isAnchored: botState?.isAnchored ?? false,
            language: stateMachine.config.language,
            isPeeked: (botState?.peekEdge ?? .none) != .none
        )
    }

    func petView(_ view: PetSpriteView, didChangeMenuOpen open: Bool) {
        isMenuOpen = open
        updateInteractionGuard()
    }

    func petView(_ view: PetSpriteView, didSelectMenuAction action: PetContextMenuAction) {
        let now = Date().timeIntervalSince1970
        performMenuAction(action, now: now)
    }

    @discardableResult
    private func triggerPetClick(botId: String, allowSpeakOverride: Bool?, now: Double) -> (result: PetClickResult?, speechDispatched: Bool) {
        guard let result = stateMachine.handlePetClicked(botId: botId, now: now) else {
            return (nil, false)
        }
        syncRuntimeState()
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
        let shouldSpeak = (allowSpeakOverride ?? true) && result.shouldSpeak
        var dispatched = false
        if shouldSpeak {
            dispatched = ttsSpeaker.speak(
                botId: result.botId,
                text: result.phrase,
                language: result.language,
                emotion: result.emotion
            )
            if dispatched && ttsClient.isConfigured {
                ttsClient.boostPolling(forSeconds: 8.0)
            }
        }
        return (result, dispatched)
    }

    private func performMenuAction(_ action: PetContextMenuAction, now: Double) {
        switch action {
        case .freeRoam(let botId):
            stateMachine.setPeekEdge(botId: botId, edge: .none, now: now)
            stateMachine.setFreeRoam(botId: botId, now: now)
            if isStageVisible {
                syncAllPetWindows(now: now)
            }

        case .unpeek(let botId):
            stateMachine.setPeekEdge(botId: botId, edge: .none, now: now)
            smoothedPeekOffsetByBot.removeValue(forKey: botId)
            if isStageVisible {
                syncAllPetWindows(now: now)
            }

        case .hideBot(let botId):
            stateMachine.hideBot(botId: botId, now: now)
            petWindows[botId]?.close()
            petWindows.removeValue(forKey: botId)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }

        case .resetPositions:
            stateMachine.resetPositions(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }

        case .closeStage:
            var nextConfig = stateMachine.config
            nextConfig.enabled = false
            configStore.save(nextConfig)
            stateMachine.updateConfig(nextConfig, now: now)
            isStageVisible = false
            hideAllPetWindows()
            stopRenderTimer()
            syncRuntimeState()
            windowTracker.pollNow()
        }
    }

    // MARK: - HTTP API

    private func handleHTTPRequest(_ req: ParsedHTTPRequest) -> HTTPResponse {
        let now = Date().timeIntervalSince1970

        switch (req.method, req.path) {
        case ("GET", "/health"):
            return .json(buildHealthJSON(now: now))

        case ("GET", "/state"):
            return .json(buildStateJSON(now: now))

        case ("POST", "/event"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handleEventJSON(json, now: now)

        case ("POST", "/interaction"), ("POST", "/handoff"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handleInteractionJSON(json, now: now)

        case ("POST", "/bubble"), ("POST", "/tts-preview"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handleBubbleJSON(json, now: now)

        case ("POST", "/config"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            let validation = StageConfigPatch.fromHTTPJSONObject(json, allowedPackIds: petResolver.discoveredPackIds)
            if validation.hasRejections {
                return .error(
                    "forbidden_config_fields",
                    statusCode: 403,
                    statusText: "Forbidden",
                    extra: ["rejected_fields": validation.rejectedFields]
                )
            }
            let previousConfig = stateMachine.config
            let updated = validation.patch.apply(to: previousConfig)
            configStore.save(updated)
            ttsClient.updateStatusURL(updated.effectiveTTSStatusURL(), allowNonLoopback: updated.allowNonLoopbackTts)
            ttsSpeaker.update(
                speakURLString: updated.effectiveTTSSpeakURL(),
                speakCommand: updated.effectiveTTSSpeakCommand(),
                allowNonLoopback: updated.allowNonLoopbackTts
            )
            stateMachine.updateConfig(updated, now: now)
            syncRuntimeState()
            if !updated.enabled {
                hideAllPetWindows()
            } else if isStageVisible {
                syncAllPetWindows(now: now)
            }
            windowTracker.pollNow()
            return .json([
                "ok": true,
                "config": stateMachine.config.jsonObject(sanitized: true),
                "visible": isStageVisible,
                "active_count": stateMachine.bots.count
            ])

        case ("POST", "/reload"):
            // Reload local config file too so users editing ~/.config/orca-pet-stage/config.json can hot-apply it
            let diskConfig = configStore.load()
            ttsClient.updateStatusURL(diskConfig.effectiveTTSStatusURL(), allowNonLoopback: diskConfig.allowNonLoopbackTts)
            ttsSpeaker.update(
                speakURLString: diskConfig.effectiveTTSSpeakURL(),
                speakCommand: diskConfig.effectiveTTSSpeakCommand(),
                allowNonLoopback: diskConfig.allowNonLoopbackTts
            )
            stateMachine.updateConfig(diskConfig, now: now)
            reloadAssetsAndBots(config: diskConfig, now: now)
            return .json([
                "ok": true,
                "discovered_bots_count": botRegistry.allKnownProfiles(config: stateMachine.config).count,
                "discovered_pets_count": petResolver.discovery.loadedCount
            ])

        case ("POST", "/reset-positions"):
            performMenuAction(.resetPositions, now: now)
            return .json([
                "ok": true,
                "active_count": stateMachine.bots.count,
                "hidden_bots": Array(stateMachine.hiddenBots).sorted()
            ])

        case ("POST", "/pet/action"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handlePetActionJSON(json, now: now)

        case ("POST", "/simulate"):
            // Strict JSON validation: malformed non-empty JSON MUST return 400 (never silently default to demo)
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handleSimulateJSON(json, now: now)

        default:
            return .error("not_found", statusCode: 404, statusText: "Not Found")
        }
    }

    private func handlePetActionJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        let action = (json["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch action {
        case "click":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            let allowSpeak = JSONTypeHelper.bool(json["speak"])
            let outcome = triggerPetClick(botId: botId, allowSpeakOverride: allowSpeak, now: now)
            guard let res = outcome.result else {
                return .error("bot_not_active", statusCode: 404, statusText: "Not Found")
            }
            return .json([
                "ok": true,
                "bot": res.botId,
                "phrase": res.phrase,
                "visual_triggered": res.visualTriggered,
                "should_speak": res.shouldSpeak,
                "speech_dispatched": outcome.speechDispatched
            ])

        case "anchor":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String),
                  let x = JSONTypeHelper.double(json["x"]),
                  let y = JSONTypeHelper.double(json["y"]) else {
                return .error("invalid_anchor_params")
            }
            stateMachine.beginDrag(botId: botId, screenCenterX: x, screenBottomY: y, now: now)
            stateMachine.endDrag(botId: botId, screenCenterX: x, screenBottomY: y, now: now)
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "bot": botId,
                "placement": stateMachine.placements[botId]?.jsonObject() as Any? ?? NSNull()
            ])

        case "free-roam", "freeroam", "unpin":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            performMenuAction(.freeRoam(botId: botId), now: now)
            return .json(["ok": true, "bot": botId, "anchored": false])

        case "focus":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            let hostHint = stateMachine.bots[botId]?.hostApp ?? botId
            let result = OrcaWindowTracker.activateHostApp(
                hostHint: hostHint,
                hostMode: stateMachine.config.hostMode,
                customHostApps: stateMachine.config.customHostApps
            )
            return .json([
                "ok": true,
                "bot": botId,
                "focused": result.activated,
                "bundle_id": result.bundleId as Any? ?? NSNull()
            ])

        case "unpeek":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            performMenuAction(.unpeek(botId: botId), now: now)
            return .json(["ok": true, "bot": botId, "peek_edge": "none"])

        case "hide":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            performMenuAction(.hideBot(botId: botId), now: now)
            return .json(["ok": true, "bot": botId, "hidden": true, "hidden_bots": Array(stateMachine.hiddenBots).sorted()])

        case "show", "unhide":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            stateMachine.unhideBot(botId: botId, now: now)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json(["ok": true, "bot": botId, "hidden": false, "hidden_bots": Array(stateMachine.hiddenBots).sorted()])

        case "show-all", "unhide-all":
            stateMachine.showAllHiddenBots(now: now)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json(["ok": true, "hidden_bots": Array(stateMachine.hiddenBots).sorted(), "active_count": stateMachine.bots.count])

        case "reset-positions", "reset":
            performMenuAction(.resetPositions, now: now)
            return .json(["ok": true, "active_count": stateMachine.bots.count, "hidden_bots": Array(stateMachine.hiddenBots).sorted()])

        case "close":
            performMenuAction(.closeStage, now: now)
            return .json(["ok": true, "enabled": stateMachine.config.enabled, "visible": isStageVisible])

        default:
            return .error("unknown_pet_action")
        }
    }

    private func handleInteractionJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        guard let fromBot = BotIdNormalizer.normalize((json["fromBot"] ?? json["from_bot"]) as? String),
              let toBot = BotIdNormalizer.normalize((json["toBot"] ?? json["to_bot"]) as? String),
              fromBot != toBot else {
            return .error("invalid_interaction")
        }
        let rawKind = json["kind"] as? String
        let kind: BotInteractionKind
        if let rawKind, !rawKind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = BotInteractionKind(fuzzy: rawKind) else {
                return .error("invalid_interaction")
            }
            kind = parsed
        } else {
            kind = .handoff
        }
        let fromDisplayName = (json["fromDisplayName"] ?? json["from_display_name"]) as? String
        let toDisplayName = (json["toDisplayName"] ?? json["to_display_name"]) as? String
        let summary = json["summary"] as? String
        let source = ((json["source"] ?? json["origin"]) as? String) ?? "orca"
        let durationSec = JSONTypeHelper.double(json["durationSec"] ?? json["duration_sec"]) ?? StageStateMachine.interactionDefaultDurationSec
        let summon = JSONTypeHelper.bool(json["summon"]) ?? true

        guard stateMachine.config.interactionEffectsEnabled else {
            return .json(["ok": true, "interaction_id": NSNull(), "skipped": "disabled"])
        }
        guard let ix = stateMachine.handleInteraction(
            fromBot: fromBot,
            toBot: toBot,
            fromDisplayName: fromDisplayName,
            toDisplayName: toDisplayName,
            kind: kind,
            summary: summary,
            source: source,
            durationSec: durationSec,
            summon: summon,
            now: now
        ) else {
            return .error("invalid_interaction")
        }
        syncRuntimeState()
        windowTracker.pollNow()
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
        return .json([
            "ok": true,
            "interaction_id": ix.id,
            "from_bot": ix.fromBot,
            "to_bot": ix.toBot,
            "kind": ix.kind.rawValue
        ])
    }

    private func handleEventJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        let type = (json["type"] as? String ?? "agent.status").lowercased()

        switch type {
        case "workspace.changed":
            let rawBot = json["bot"] as? String
            let displayName = (json["displayName"] ?? json["display_name"]) as? String
            stateMachine.handleWorkspaceChanged(bot: rawBot, displayName: displayName, now: now)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "focused_bot": stateMachine.focusedBot as Any? ?? NSNull(),
                "engaged_bots": stateMachine.activeEngagedBotIds(now: now)
            ])

        case "sync":
            let focusedBotProvided = json.keys.contains("focused_bot") || json.keys.contains("focusedBot")
            let focused = (json["focused_bot"] ?? json["focusedBot"]) as? String
            var engagedBots: [String: Double]? = nil
            if let rawEngaged = (json["engaged_bots"] ?? json["engagedBots"]) as? [String: Any] {
                var parsed: [String: Double] = [:]
                for (k, v) in rawEngaged {
                    if let num = JSONTypeHelper.double(v) {
                        parsed[k] = num
                    }
                }
                engagedBots = parsed
            }
            var entries: [(bot: String, displayName: String?, state: AgentEventState, message: String?)] = []
            if let list = json["bots"] as? [[String: Any]] {
                for item in list {
                    guard let botId = BotIdNormalizer.normalize(item["bot"] as? String),
                          let state = AgentEventState(fuzzy: item["state"] as? String) else {
                        continue
                    }
                    let displayName = (item["displayName"] ?? item["display_name"]) as? String
                    let msg = item["message"] as? String
                    entries.append((bot: botId, displayName: displayName, state: state, message: msg))
                }
            }
            stateMachine.handleSync(
                entries: entries,
                focusedBot: focused,
                focusedBotProvided: focusedBotProvided,
                engagedBots: engagedBots,
                now: now
            )
            drainAndPlaySoundAlerts(now: now)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "synced": entries.count,
                "active_count": stateMachine.bots.count
            ])

        default:
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            guard let state = AgentEventState(fuzzy: json["state"] as? String) else {
                return .error("invalid_state")
            }
            let rawSource = (json["source"] ?? json["origin"]) as? String
            let origin = PetEventOrigin.parse(raw: rawSource, defaultOrigin: .external)
            let sourceLabel = PetEventOrigin.sanitizeSourceLabel(
                rawSource,
                fallback: origin == .orca ? "orca" : "external"
            )
            let displayName = (json["displayName"] ?? json["display_name"]) as? String
            let outcome = json["outcome"] as? String
            let message = json["message"] as? String
            let activity = BotActivityKind(fuzzy: json["activity"] as? String)
            let toolName = (json["tool"] ?? json["tool_name"] ?? json["toolName"]) as? String
            let toolCount = JSONTypeHelper.int(json["tool_count"] ?? json["toolCount"])
            let bigTask = JSONTypeHelper.bool(json["big_task"] ?? json["bigTask"])
            let asyncAskTs = JSONTypeHelper.double(json["async_ask_ts"] ?? json["asyncAskTs"])
            let hostApp = (json["host_app"] ?? json["hostApp"]) as? String
            let turnId = (json["turn_id"] ?? json["turnId"]) as? String
            stateMachine.handleEvent(
                bot: botId,
                displayName: displayName,
                state: state,
                outcome: outcome,
                message: message,
                origin: origin,
                sourceLabel: sourceLabel,
                activity: activity,
                toolName: toolName,
                toolCount: toolCount,
                bigTask: bigTask,
                asyncAskTs: asyncAskTs,
                hostApp: hostApp,
                turnId: turnId,
                now: now
            )
            drainAndPlaySoundAlerts(now: now)
            syncRuntimeState()
            if isStageVisible {
                ensureRenderTimerRunning(now: now)
                syncAllPetWindows(now: now)
            }
            if state == .done && ttsClient.isConfigured {
                ttsClient.boostPolling(forSeconds: 8.0)
                ttsClient.pollOnce()
            }
            return .json([
                "ok": true,
                "bot": botId,
                "state": state.rawValue,
                "origin": origin.rawValue,
                "source": sourceLabel,
                "active_count": stateMachine.bots.count
            ])
        }
    }

    private func handleBubbleJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
            return .error("invalid_bot")
        }
        guard let text = json["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("missing_text")
        }
        let displayName = (json["displayName"] ?? json["display_name"]) as? String
        let source = json["source"] as? String ?? "bubble"
        let rawOrigin = (json["origin"] ?? json["source"]) as? String
        let origin = PetEventOrigin.parse(raw: rawOrigin, defaultOrigin: .external)
        let groupId = (json["groupId"] ?? json["group_id"]) as? String
        let chunkIndex = JSONTypeHelper.int(json["chunkIndex"] ?? json["chunk_index"])
        let playing = JSONTypeHelper.bool(json["playing"]) ?? false
        let durationSec = JSONTypeHelper.double(json["durationSec"] ?? json["duration_sec"] ?? json["duration_s"])
        let summonIfAbsent = JSONTypeHelper.bool(json["summon"]) ?? true
        let forceSummon = JSONTypeHelper.bool(json["force_summon"] ?? json["forceSummon"]) ?? false

        guard let utt = stateMachine.handleExternalBubble(
            bot: botId,
            displayName: displayName,
            text: text,
            source: source,
            origin: origin,
            groupId: groupId,
            chunkIndex: chunkIndex,
            playing: playing,
            durationSec: durationSec,
            summonIfAbsent: summonIfAbsent,
            forceSummon: forceSummon,
            now: now
        ) else {
            return .error("invalid_bubble")
        }
        syncRuntimeState()
        windowTracker.pollNow()
        if isStageVisible {
            ensureRenderTimerRunning(now: now)
            syncAllPetWindows(now: now)
        }
        return .json([
            "ok": true,
            "bot": utt.botId,
            "text": utt.text,
            "source": utt.source,
            "playing": utt.isPlaying,
            "summoned": stateMachine.bots[utt.botId] != nil,
            "active_count": stateMachine.bots.count
        ])
    }

    private func handleSimulateJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        let action = (json["action"] as? String ?? "demo").lowercased()

        switch action {
        case "demo":
            // Auto-enable stage when user explicitly triggers Demo while disabled
            if !stateMachine.config.enabled {
                var enabledCfg = stateMachine.config
                enabledCfg.enabled = true
                configStore.save(enabledCfg)
                stateMachine.updateConfig(enabledCfg, now: now)
            }
            stateMachine.simulateDemo(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                ensureRenderTimerRunning(now: now)
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": "demo",
                "active_bots": activeBotsJSON()
            ])

        case "clear-bubbles", "clear_bubbles":
            stateMachine.clearAllBubbles(now: now)
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": "clear-bubbles",
                "active_count": stateMachine.bots.count
            ])

        case "clear":
            stateMachine.clearAll(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": "clear",
                "active_count": stateMachine.bots.count
            ])

        case "set":
            if let items = json["bots"] as? [[String: Any]] {
                for item in items {
                    guard let botId = BotIdNormalizer.normalize(item["bot"] as? String),
                          let state = AgentEventState(fuzzy: item["state"] as? String) else { continue }
                    let displayName = (item["displayName"] ?? item["display_name"]) as? String
                    if let ttsText = (item["tts_text"] ?? item["ttsText"] ?? item["bubble"]) as? String, !ttsText.isEmpty {
                        let playing = JSONTypeHelper.bool(item["playing"]) ?? false
                        stateMachine.handleExternalBubble(
                            bot: botId,
                            displayName: displayName,
                            text: ttsText,
                            source: "tts",
                            playing: playing,
                            summonIfAbsent: false,
                            isSimulated: true,
                            now: now
                        )
                    }
                    let msg = item["message"] as? String
                    stateMachine.handleAgentStatus(
                        bot: botId,
                        displayName: displayName,
                        state: state,
                        message: msg,
                        isSimulated: true,
                        now: now
                    )
                }
            }
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                ensureRenderTimerRunning(now: now)
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": "set",
                "active_bots": activeBotsJSON()
            ])

        default:
            guard let state = AgentEventState(fuzzy: action) else {
                return .error("unknown_simulate_action")
            }
            let fallbackBot = botRegistry.demoProfiles(config: stateMachine.config).first?.id ?? "atlas"
            let botId = BotIdNormalizer.normalize(json["bot"] as? String) ?? fallbackBot
            let displayName = (json["displayName"] ?? json["display_name"]) as? String
            if let ttsText = (json["tts_text"] ?? json["ttsText"] ?? json["bubble"]) as? String, !ttsText.isEmpty {
                let playing = JSONTypeHelper.bool(json["playing"]) ?? false
                stateMachine.handleExternalBubble(
                    bot: botId,
                    displayName: displayName,
                    text: ttsText,
                    source: "tts",
                    playing: playing,
                    summonIfAbsent: false,
                    isSimulated: true,
                    now: now
                )
            }
            let msg = json["message"] as? String
            stateMachine.handleAgentStatus(
                bot: botId,
                displayName: displayName,
                state: state,
                message: msg,
                isSimulated: true,
                now: now
            )
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                ensureRenderTimerRunning(now: now)
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": action,
                "bot": botId,
                "active_bots": activeBotsJSON()
            ])
        }
    }

    private func activeBotsJSON() -> [[String: Any]] {
        let cfg = stateMachine.config
        let defaultBaselineY = SlotAllocator.freeRoamBaselineY(
            orcaAppKitFrame: lastOrcaAppKitFrame,
            spriteHeight: stateMachine.spriteHeight,
            dockEdge: cfg.dockEdge,
            bottomSafeInset: cfg.bottomSafeInset
        )
        return stateMachine.orderedBots.map { bot in
            let profile = botRegistry.profile(for: bot.botId, config: cfg)
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            let pos = screenPosition(for: bot, defaultBaselineY: defaultBaselineY)
            return bot.jsonObject(petPackId: pack.id, screenPosition: pos)
        }
    }

    private func discoveredBotsJSON() -> [[String: Any]] {
        let cfg = stateMachine.config
        return botRegistry.allKnownProfiles(config: cfg).map { profile in
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            let rawExplicit = cfg.botPets[profile.id]
            let safeExplicit: Any = {
                guard let rawExplicit else { return NSNull() }
                if rawExplicit.hasPrefix("/") || rawExplicit.hasPrefix("~") {
                    return PathRedactor.redact(rawExplicit)
                }
                return rawExplicit
            }()
            return [
                "id": profile.id,
                "displayName": profile.displayName,
                "display_name": profile.displayName,
                "accentColor": profile.accentColorHex,
                "source": profile.source,
                "explicitPetId": safeExplicit,
                "assignedPetId": pack.id,
                "assignedPetName": pack.manifest.displayName,
                "isProcedural": pack.isProcedural,
                "hidden": stateMachine.hiddenBots.contains(profile.id),
                "anchored": stateMachine.placements[profile.id] != nil
            ]
        }
    }

    /// Minimal, non-sensitive health summary (no plaintext `config` echo).
    private func buildHealthJSON(now: Double) -> [String: Any] {
        let decision = windowTracker.lastDecision
        let knownBots = botRegistry.allKnownProfiles(config: stateMachine.config)
        let petsCount = petResolver.discovery.loadedCount
        let visiblePetPanels = petWindows.values.filter { $0.isPetVisible }.count
        let visibleBubblePanels = petWindows.values.filter { $0.isBubbleVisible }.count
        return [
            "ok": true,
            "status": "ok",
            "version": Self.versionString,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "port": Int(port),
            "visible": isStageVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "host_mode": stateMachine.config.hostMode.rawValue,
            "hostMode": stateMachine.config.hostMode.rawValue,
            "active_host": decision.activeHost as Any? ?? NSNull(),
            "activeHost": decision.activeHost as Any? ?? NSNull(),
            "active_host_name": decision.activeHostName as Any? ?? NSNull(),
            "activeHostName": decision.activeHostName as Any? ?? NSNull(),
            "enabled": stateMachine.config.enabled,
            "appearance_scope": stateMachine.config.appearanceScope.rawValue,
            "dock_edge": stateMachine.config.dockEdge.rawValue,
            "resolved_dock_mode": stateMachine.resolvedDockMode.rawValue,
            "discovered_bots_count": knownBots.count,
            "discovered_pets_count": petsCount,
            "using_procedural_fallback": petsCount == 0,
            "active_count": stateMachine.bots.count,
            "hidden_count": stateMachine.hiddenBots.count,
            "anchored_count": stateMachine.placements.count,
            "pet_window_count": petWindows.count,
            "visible_pet_windows": visiblePetPanels,
            "visible_bubble_windows": visibleBubblePanels,
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
            "tts_speak_configured": ttsSpeaker.isConfigured,
            "render_sleeping": renderTimer == nil,
            "render_interval_ms": renderTimer == nil ? 0 : currentRenderIntervalMs,
            "uptime_s": ((now - startedAt) * 10.0).rounded() / 10.0
        ]
    }

    /// Sanitized state snapshot: redacts local filesystem paths, masks `ttsSpeakCommand`,
    /// and never dumps historical private chat transcripts from `tts_cache`.
    private func buildStateJSON(now: Double) -> [String: Any] {
        let decision = windowTracker.lastDecision
        let rectDict: (CGRect?) -> Any = { rect in
            guard let r = rect else { return NSNull() }
            return [
                "x": Double(r.origin.x),
                "y": Double(r.origin.y),
                "width": Double(r.size.width),
                "height": Double(r.size.height)
            ]
        }

        var placementsDict: [String: Any] = [:]
        for (botId, placement) in stateMachine.placements {
            placementsDict[botId] = placement.jsonObject()
        }

        var engagedTimestamps: [String: Double] = [:]
        for (botId, ts) in stateMachine.engagedAtByBot {
            engagedTimestamps[botId] = ts
        }

        let currentPlayingSummary: Any = {
            guard let cur = stateMachine.ttsMatcher.currentPlaying, cur.isPlaying else {
                return NSNull()
            }
            return [
                "bot": cur.botId,
                "source": cur.source,
                "is_playing": cur.isPlaying,
                "is_synthesizing": cur.isSynthesizing
            ]
        }()

        return [
            "ok": true,
            "version": Self.versionString,
            "visible": isStageVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "host_mode": stateMachine.config.hostMode.rawValue,
            "hostMode": stateMachine.config.hostMode.rawValue,
            "active_host": decision.activeHost as Any? ?? NSNull(),
            "activeHost": decision.activeHost as Any? ?? NSNull(),
            "active_host_name": decision.activeHostName as Any? ?? NSNull(),
            "activeHostName": decision.activeHostName as Any? ?? NSNull(),
            "orca_frame": rectDict(decision.orcaAppKitFrame),
            "stage_frame": rectDict(decision.stageAppKitFrame),
            "focused_bot": stateMachine.focusedBot as Any? ?? NSNull(),
            "engaged_bots": stateMachine.activeEngagedBotIds(now: now),
            "engaged_timestamps": engagedTimestamps,
            "appearance_scope": stateMachine.config.appearanceScope.rawValue,
            "dock_edge": stateMachine.config.dockEdge.rawValue,
            "resolved_dock_mode": stateMachine.resolvedDockMode.rawValue,
            "engaged_window_sec": stateMachine.config.engagedWindowSec,
            "max_concurrent_pets": stateMachine.config.maxConcurrentPets,
            "config": stateMachine.config.jsonObject(sanitized: true),
            "discovered_bots": discoveredBotsJSON(),
            "discovered_pets": petResolver.discovery.packs.map { $0.jsonSummary(sanitized: true) },
            "discovered_pets_count": petResolver.discovery.loadedCount,
            "scanned_pets_dirs": petResolver.discovery.scannedDirectories.map { PathRedactor.redact($0) },
            "using_procedural_fallback": petResolver.discovery.loadedCount == 0,
            "active_count": stateMachine.bots.count,
            "active_bots": activeBotsJSON(),
            "active_interactions": stateMachine.activeInteractions(now: now).map { $0.jsonObject() },
            "fullscreen_hidden": isFullscreenHidden,
            "option_passthrough": isOptionPassthroughActive,
            "hidden_bots": Array(stateMachine.hiddenBots).sorted(),
            "placements": placementsDict,
            "pet_window_count": petWindows.count,
            "visible_pet_windows": petWindows.values.filter { $0.isPetVisible }.count,
            "visible_bubble_windows": petWindows.values.filter { $0.isBubbleVisible }.count,
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
            "tts_speak_configured": ttsSpeaker.isConfigured,
            "tts_playing": stateMachine.ttsMatcher.isPlayingAny,
            "tts_current": currentPlayingSummary,
            "tts_cache_count": stateMachine.ttsMatcher.latestByBot.count,
            "render_sleeping": renderTimer == nil,
            "render_interval_ms": renderTimer == nil ? 0 : currentRenderIntervalMs,
            "timestamp": now
        ]
    }

    private func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
