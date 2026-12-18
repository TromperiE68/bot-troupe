import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

final class StageController: PetSpriteViewDelegate {
    let startedAt: Double = Date().timeIntervalSince1970
    let port: UInt16

    private let configStore: ConfigStore
    private let stateStore: PetStateStore
    private let botRegistry: BotRegistry
    private let petResolver: PetResolver
    private let stateMachine: StageStateMachine
    private let windowTracker: OrcaWindowTracker
    private let ttsClient: TTSClient
    private let ttsSpeaker: TTSSpeaker
    private let httpServer: LocalHTTPServer

    private var petWindows: [String: PetWindowPair] = [:]
    private var renderTimer: DispatchSourceTimer?
    private var lastTickTime: Double = Date().timeIntervalSince1970
    private var isStageVisible: Bool = false
    private var lastOrcaAppKitFrame: CGRect = CGRect(x: 100, y: 100, width: 960, height: 720)
    private var lastScreenFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    private var draggingBotId: String?
    private var isMenuOpen: Bool = false

    init() {
        let envPort = ProcessInfo.processInfo.environment["ORCA_PET_STAGE_PORT"].flatMap { UInt16($0) }
        self.port = envPort ?? 19882

        self.configStore = ConfigStore()
        self.stateStore = PetStateStore()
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
            stageWidth: 960.0,
            registry: botRegistry,
            stateStore: stateStore
        )

        self.windowTracker = OrcaWindowTracker()
        self.ttsClient = TTSClient(statusURLString: initialConfig.effectiveTTSStatusURL())
        self.ttsSpeaker = TTSSpeaker(
            speakURLString: initialConfig.effectiveTTSSpeakURL(),
            speakCommand: initialConfig.effectiveTTSSpeakCommand()
        )
        self.httpServer = LocalHTTPServer(port: port)

        let smRef = stateMachine
        self.stateMachine.setFrameDurationsProvider { [weak smRef] botId, anim in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            return pack.durations(for: anim)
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

        windowTracker.updateInputs(enabled: stateMachine.config.enabled, hasActiveBots: !stateMachine.isIdle)
        windowTracker.start()
        ttsClient.start()
        syncRuntimeState()
    }

    func stop() {
        stopRenderTimer()
        httpServer.stop()
        ttsClient.stop()
        ttsSpeaker.stop()
        windowTracker.stop()
        for pair in petWindows.values {
            pair.close()
        }
        petWindows.removeAll()
    }

    // MARK: - Window & Render Loop (0% CPU when idle or hidden)

    private func applyWindowDecision(_ decision: WindowTrackDecision, screenFrames: [CGRect]) {
        let now = Date().timeIntervalSince1970
        if !screenFrames.isEmpty {
            lastScreenFrames = screenFrames
            stateMachine.updateScreenFrames(screenFrames)
        }
        if let orcaFrame = decision.orcaAppKitFrame {
            lastOrcaAppKitFrame = orcaFrame
            stateMachine.updateStageWidth(Double(orcaFrame.width))
        }

        let becameVisible = decision.visible && !isStageVisible
        isStageVisible = decision.visible

        if decision.visible {
            if becameVisible {
                // Immediately flush any bubbles that expired while backgrounded
                stateMachine.tick(dt: 0.016, now: now)
            }
            ensureRenderTimerRunning()
            syncAllPetWindows(now: now)
        } else {
            hideAllPetWindows()
            stopRenderTimer()
        }
    }

    private func syncRuntimeState() {
        let active = !stateMachine.isIdle
        windowTracker.updateInputs(enabled: stateMachine.config.enabled, hasActiveBots: active)
        ttsClient.setActivePolling(active || stateMachine.ttsMatcher.isPlayingAny)
        if active && isStageVisible {
            ensureRenderTimerRunning()
        } else if !active || !isStageVisible {
            stopRenderTimer()
            if !active {
                pruneStaleWindows(keeping: [])
            }
        }
    }

    private func ensureRenderTimerRunning() {
        guard renderTimer == nil else { return }
        lastTickTime = Date().timeIntervalSince1970
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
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
        let dt = max(0.001, min(0.15, now - lastTickTime))
        lastTickTime = now

        let stillActive = stateMachine.tick(dt: dt, now: now)
        if isStageVisible {
            syncAllPetWindows(now: now)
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
        let defaultBaselineY = PetGeometry.defaultFreeRoamBaselineY(
            orcaAppKitFrame: lastOrcaAppKitFrame,
            spriteHeight: stateMachine.spriteHeight,
            bottomSafeInset: cfg.bottomSafeInset
        )

        for bot in bots {
            let pair: PetWindowPair
            if let existing = petWindows[bot.botId] {
                pair = existing
            } else {
                let created = PetWindowPair(botId: bot.botId, initialSize: spriteSize, delegate: self)
                petWindows[bot.botId] = created
                pair = created
            }

            let profile = botRegistry.profile(for: bot.botId, config: cfg)
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            let pos = screenPosition(for: bot, defaultBaselineY: defaultBaselineY)

            pair.update(
                bot: bot,
                pack: pack,
                spriteSize: spriteSize,
                screenCenterX: Double(pos.x),
                screenBottomY: Double(pos.y),
                visible: isStageVisible,
                language: cfg.language,
                screenFrames: lastScreenFrames,
                now: now
            )
        }
    }

    private func hideAllPetWindows() {
        for pair in petWindows.values {
            pair.hideAll()
        }
    }

    private func pruneStaleWindows(keeping activeIds: Set<String>) {
        for botId in Array(petWindows.keys) where !activeIds.contains(botId) {
            petWindows[botId]?.close()
            petWindows.removeValue(forKey: botId)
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
        windowTracker.setInteracting(draggingBotId != nil || isMenuOpen)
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
        // Passive hover keeps Orca frontmost natively via .nonactivatingPanel; no need to block Cmd+Tab hiding.
        _ = hovering
    }

    func petView(_ view: PetSpriteView, didBeginDragAtScreenCenter center: CGPoint) {
        let now = Date().timeIntervalSince1970
        draggingBotId = view.botId
        updateInteractionGuard()
        stateMachine.beginDrag(
            botId: view.botId,
            screenCenterX: Double(center.x),
            screenBottomY: Double(center.y),
            now: now
        )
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
        draggingBotId = nil
        updateInteractionGuard()
        syncAllPetWindows(now: now)
    }

    func petViewDidClick(_ view: PetSpriteView) {
        let now = Date().timeIntervalSince1970
        _ = triggerPetClick(botId: view.botId, allowSpeakOverride: nil, now: now)
    }

    func petViewMenuItems(_ view: PetSpriteView) -> [PetContextMenuItem] {
        let isAnchored = stateMachine.bots[view.botId]?.isAnchored ?? false
        return PetContextMenuModel.buildItems(
            botId: view.botId,
            isAnchored: isAnchored,
            language: stateMachine.config.language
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
        }
        return (result, dispatched)
    }

    private func performMenuAction(_ action: PetContextMenuAction, now: Double) {
        switch action {
        case .freeRoam(let botId):
            stateMachine.setFreeRoam(botId: botId, now: now)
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

    private func handleHTTPRequest(_ req: HTTPRequest) -> HTTPResponse {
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

        case ("POST", "/bubble"), ("POST", "/tts-preview"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            return handleBubbleJSON(json, now: now)

        case ("POST", "/config"):
            guard let json = parseJSONObject(req.body) else {
                return .error("invalid_json")
            }
            let previousConfig = stateMachine.config
            let patch = StageConfigPatch.fromJSONObject(json)
            let updated = patch.apply(to: previousConfig)
            configStore.save(updated)
            if previousConfig.petsDirs != updated.petsDirs {
                reloadAssetsAndBots(config: updated, now: now)
            }
            ttsClient.updateStatusURL(updated.effectiveTTSStatusURL())
            ttsSpeaker.update(
                speakURLString: updated.effectiveTTSSpeakURL(),
                speakCommand: updated.effectiveTTSSpeakCommand()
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
                "config": stateMachine.config.jsonObject(),
                "visible": isStageVisible,
                "active_count": stateMachine.bots.count
            ])

        case ("POST", "/reload"):
            reloadAssetsAndBots(config: stateMachine.config, now: now)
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
            let json = parseJSONObject(req.body) ?? [:]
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
            let allowSpeak = json["speak"] as? Bool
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
                  let x = (json["x"] as? NSNumber)?.doubleValue,
                  let y = (json["y"] as? NSNumber)?.doubleValue else {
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

        case "free-roam", "freeroam":
            guard let botId = BotIdNormalizer.normalize(json["bot"] as? String) else {
                return .error("invalid_bot")
            }
            performMenuAction(.freeRoam(botId: botId), now: now)
            return .json(["ok": true, "bot": botId, "anchored": false])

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
                    if let num = v as? NSNumber {
                        parsed[k] = num.doubleValue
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
            let displayName = (json["displayName"] ?? json["display_name"]) as? String
            let outcome = json["outcome"] as? String
            let message = json["message"] as? String
            stateMachine.handleAgentStatus(
                bot: botId,
                displayName: displayName,
                state: state,
                outcome: outcome,
                message: message,
                now: now
            )
            syncRuntimeState()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            if state == .done && ttsClient.isConfigured {
                ttsClient.pollOnce()
            }
            return .json([
                "ok": true,
                "bot": botId,
                "state": state.rawValue,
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
        let groupId = (json["groupId"] ?? json["group_id"]) as? String
        let playing = json["playing"] as? Bool ?? false
        let durationSec = ((json["durationSec"] ?? json["duration_sec"] ?? json["duration_s"]) as? NSNumber)?.doubleValue
        let summonIfAbsent = json["summon"] as? Bool ?? true
        let forceSummon = (json["force_summon"] ?? json["forceSummon"]) as? Bool ?? false

        guard let utt = stateMachine.handleExternalBubble(
            bot: botId,
            displayName: displayName,
            text: text,
            source: source,
            groupId: groupId,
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
            stateMachine.simulateDemo(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
            if isStageVisible {
                syncAllPetWindows(now: now)
            }
            return .json([
                "ok": true,
                "action": "demo",
                "active_bots": activeBotsJSON()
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
                        let playing = item["playing"] as? Bool ?? false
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
                let playing = json["playing"] as? Bool ?? false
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
        let defaultBaselineY = PetGeometry.defaultFreeRoamBaselineY(
            orcaAppKitFrame: lastOrcaAppKitFrame,
            spriteHeight: stateMachine.spriteHeight,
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
            return [
                "id": profile.id,
                "displayName": profile.displayName,
                "display_name": profile.displayName,
                "accentColor": profile.accentColorHex,
                "source": profile.source,
                "explicitPetId": cfg.botPets[profile.id] as Any? ?? NSNull(),
                "assignedPetId": pack.id,
                "assignedPetName": pack.manifest.displayName,
                "isProcedural": pack.isProcedural,
                "hidden": stateMachine.hiddenBots.contains(profile.id),
                "anchored": stateMachine.placements[profile.id] != nil
            ]
        }
    }

    private func buildHealthJSON(now: Double) -> [String: Any] {
        let decision = windowTracker.lastDecision
        let knownBots = botRegistry.allKnownProfiles(config: stateMachine.config)
        let petsCount = petResolver.discovery.loadedCount
        let visiblePetPanels = petWindows.values.filter { $0.isPetVisible }.count
        let visibleBubblePanels = petWindows.values.filter { $0.isBubbleVisible }.count
        return [
            "ok": true,
            "status": "ok",
            "pid": ProcessInfo.processInfo.processIdentifier,
            "port": Int(port),
            "visible": isStageVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "enabled": stateMachine.config.enabled,
            "duty_bot": stateMachine.config.dutyBot as Any? ?? NSNull(),
            "appearance_scope": stateMachine.config.appearanceScope.rawValue,
            "engaged_window_sec": stateMachine.config.engagedWindowSec,
            "max_concurrent_pets": stateMachine.config.maxConcurrentPets,
            "discovered_bots_count": knownBots.count,
            "discovered_pets_count": petsCount,
            "using_procedural_fallback": petsCount == 0,
            "active_count": stateMachine.bots.count,
            "active_bots": stateMachine.orderedBots.map { $0.botId },
            "hidden_bots": Array(stateMachine.hiddenBots).sorted(),
            "anchored_count": stateMachine.placements.count,
            "pet_window_count": petWindows.count,
            "visible_pet_windows": visiblePetPanels,
            "visible_bubble_windows": visibleBubblePanels,
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
            "tts_speak_configured": ttsSpeaker.isConfigured,
            "render_sleeping": renderTimer == nil,
            "uptime_s": ((now - startedAt) * 10.0).rounded() / 10.0,
            "config": stateMachine.config.jsonObject()
        ]
    }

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

        var ttsCacheDict: [String: Any] = [:]
        for (botId, utt) in stateMachine.ttsMatcher.latestByBot {
            ttsCacheDict[botId] = utt.jsonObject()
        }

        var placementsDict: [String: Any] = [:]
        for (botId, placement) in stateMachine.placements {
            placementsDict[botId] = placement.jsonObject()
        }

        return [
            "ok": true,
            "visible": isStageVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "orca_frame": rectDict(decision.orcaAppKitFrame),
            "stage_frame": rectDict(decision.stageAppKitFrame),
            "focused_bot": stateMachine.focusedBot as Any? ?? NSNull(),
            "engaged_bots": stateMachine.activeEngagedBotIds(now: now),
            "appearance_scope": stateMachine.config.appearanceScope.rawValue,
            "engaged_window_sec": stateMachine.config.engagedWindowSec,
            "max_concurrent_pets": stateMachine.config.maxConcurrentPets,
            "config": stateMachine.config.jsonObject(),
            "discovered_bots": discoveredBotsJSON(),
            "discovered_pets": petResolver.discovery.packs.map { $0.jsonSummary() },
            "discovered_pets_count": petResolver.discovery.loadedCount,
            "scanned_pets_dirs": petResolver.discovery.scannedDirectories,
            "using_procedural_fallback": petResolver.discovery.loadedCount == 0,
            "active_count": stateMachine.bots.count,
            "active_bots": activeBotsJSON(),
            "hidden_bots": Array(stateMachine.hiddenBots).sorted(),
            "placements": placementsDict,
            "pet_window_count": petWindows.count,
            "visible_pet_windows": petWindows.values.filter { $0.isPetVisible }.count,
            "visible_bubble_windows": petWindows.values.filter { $0.isBubbleVisible }.count,
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
            "tts_speak_configured": ttsSpeaker.isConfigured,
            "tts_playing": stateMachine.ttsMatcher.isPlayingAny,
            "tts_current": stateMachine.ttsMatcher.currentPlaying?.jsonObject() as Any? ?? NSNull(),
            "tts_cache": ttsCacheDict,
            "render_sleeping": renderTimer == nil,
            "timestamp": now
        ]
    }

    private func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
