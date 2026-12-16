import AppKit
import Foundation
import OrcaPetStageCore

final class StageController {
    let startedAt: Double = Date().timeIntervalSince1970
    let port: UInt16

    private let configStore: ConfigStore
    private let botRegistry: BotRegistry
    private let petResolver: PetResolver
    private let stateMachine: StageStateMachine
    private let windowTracker: OrcaWindowTracker
    private let ttsClient: TTSClient
    private let httpServer: LocalHTTPServer
    private let panel: StagePanel
    private let stageView: StageView

    private var renderTimer: DispatchSourceTimer?
    private var lastTickTime: Double = Date().timeIntervalSince1970
    private var isPanelVisible: Bool = false
    private var lastAppliedFrame: CGRect = .zero

    init() {
        let envPort = ProcessInfo.processInfo.environment["ORCA_PET_STAGE_PORT"].flatMap { UInt16($0) }
        self.port = envPort ?? 19882

        self.configStore = ConfigStore()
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
            registry: botRegistry
        )

        let initialRect = NSRect(x: 100, y: 100, width: 960, height: 240)
        self.panel = StagePanel(contentRect: initialRect)
        let smRef = stateMachine
        self.stageView = StageView(frame: NSRect(origin: .zero, size: initialRect.size)) { bot in
            let cfg = smRef.config
            let profile = registryRef.profile(for: bot.botId, config: cfg)
            return resolverRef.resolvePack(for: profile, config: cfg)
        }
        self.stageView.autoresizingMask = [.width, .height]
        self.panel.contentView = stageView

        self.windowTracker = OrcaWindowTracker()
        self.ttsClient = TTSClient(statusURLString: initialConfig.effectiveTTSStatusURL())
        self.httpServer = LocalHTTPServer(port: port)

        self.stateMachine.setFrameDurationsProvider { [weak smRef] botId, anim in
            let cfg = smRef?.config ?? initialConfig
            let profile = registryRef.profile(for: botId, config: cfg)
            let pack = resolverRef.resolvePack(for: profile, config: cfg)
            return pack.durations(for: anim)
        }
    }

    func start() {
        windowTracker.onDecision = { [weak self] decision in
            self?.applyWindowDecision(decision)
        }

        ttsClient.onStatus = { [weak self] payload in
            guard let self else { return }
            let now = Date().timeIntervalSince1970
            if let payload {
                self.stateMachine.handleTTSStatus(payload, now: now)
            } else {
                self.stateMachine.ttsMatcher.markOffline()
            }
            self.syncRuntimeState()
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
        windowTracker.stop()
        panel.orderOut(nil)
    }

    // MARK: - Window & Render Loop (0% CPU when idle or hidden)

    private func applyWindowDecision(_ decision: WindowTrackDecision) {
        if let stageFrame = decision.stageAppKitFrame {
            stateMachine.updateStageWidth(Double(stageFrame.width))
            if abs(stageFrame.minX - lastAppliedFrame.minX) >= 0.5 ||
                abs(stageFrame.minY - lastAppliedFrame.minY) >= 0.5 ||
                abs(stageFrame.width - lastAppliedFrame.width) >= 0.5 ||
                abs(stageFrame.height - lastAppliedFrame.height) >= 0.5 {
                lastAppliedFrame = stageFrame
                panel.setFrame(stageFrame, display: false)
                stageView.frame = NSRect(origin: .zero, size: stageFrame.size)
            }
        }

        if decision.visible {
            if !isPanelVisible {
                panel.orderFrontRegardless()
                isPanelVisible = true
            }
            ensureRenderTimerRunning()
            stageView.update(
                bots: stateMachine.orderedBots,
                spriteWidth: stateMachine.spriteWidth,
                spriteHeight: stateMachine.spriteHeight,
                language: stateMachine.config.language
            )
        } else {
            if isPanelVisible {
                panel.orderOut(nil)
                isPanelVisible = false
            }
            if stateMachine.isIdle {
                stopRenderTimer()
            } else {
                ensureRenderTimerRunning()
            }
        }
    }

    private func syncRuntimeState() {
        let active = !stateMachine.isIdle
        windowTracker.updateInputs(enabled: stateMachine.config.enabled, hasActiveBots: active)
        ttsClient.setActivePolling(active || stateMachine.ttsMatcher.isPlayingAny)
        if active {
            ensureRenderTimerRunning()
        } else {
            stopRenderTimer()
            stageView.update(
                bots: [],
                spriteWidth: stateMachine.spriteWidth,
                spriteHeight: stateMachine.spriteHeight,
                language: stateMachine.config.language
            )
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
        if isPanelVisible {
            stageView.update(
                bots: stateMachine.orderedBots,
                spriteWidth: stateMachine.spriteWidth,
                spriteHeight: stateMachine.spriteHeight,
                language: stateMachine.config.language
            )
        }
        if !stillActive {
            syncRuntimeState()
        }
    }

    private func reloadAssetsAndBots(config: StageConfig) {
        botRegistry.reloadFromDisk()
        let dirs = PetAssetLoader.defaultSearchDirectories(config: config)
        let nextDiscovery = PetAssetLoader.discoverAll(in: dirs)
        petResolver.updateDiscovery(nextDiscovery)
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
                reloadAssetsAndBots(config: updated)
            }
            ttsClient.updateStatusURL(updated.effectiveTTSStatusURL())
            stateMachine.updateConfig(updated, now: now)
            syncRuntimeState()
            if isPanelVisible {
                stageView.update(
                    bots: stateMachine.orderedBots,
                    spriteWidth: stateMachine.spriteWidth,
                    spriteHeight: stateMachine.spriteHeight,
                    language: stateMachine.config.language
                )
            }
            windowTracker.pollNow()
            return .json([
                "ok": true,
                "config": stateMachine.config.jsonObject(),
                "visible": isPanelVisible,
                "active_count": stateMachine.bots.count
            ])

        case ("POST", "/reload"):
            reloadAssetsAndBots(config: stateMachine.config)
            return .json([
                "ok": true,
                "discovered_bots_count": botRegistry.allKnownProfiles(config: stateMachine.config).count,
                "discovered_pets_count": petResolver.discovery.loadedCount
            ])

        case ("POST", "/simulate"):
            let json = parseJSONObject(req.body) ?? [:]
            return handleSimulateJSON(json, now: now)

        default:
            return .error("not_found", statusCode: 404, statusText: "Not Found")
        }
    }

    private func handleEventJSON(_ json: [String: Any], now: Double) -> HTTPResponse {
        let type = (json["type"] as? String ?? "agent.status").lowercased()

        switch type {
        case "workspace.changed":
            let rawBot = json["bot"] as? String
            let displayName = (json["displayName"] ?? json["display_name"]) as? String
            stateMachine.handleWorkspaceChanged(bot: rawBot, displayName: displayName)
            return .json(["ok": true, "focused_bot": stateMachine.focusedBot as Any? ?? NSNull()])

        case "sync":
            let focused = (json["focused_bot"] ?? json["focusedBot"]) as? String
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
            stateMachine.handleSync(entries: entries, focusedBot: focused, now: now)
            syncRuntimeState()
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

        guard let utt = stateMachine.handleExternalBubble(
            bot: botId,
            displayName: displayName,
            text: text,
            source: source,
            groupId: groupId,
            playing: playing,
            durationSec: durationSec,
            summonIfAbsent: summonIfAbsent,
            now: now
        ) else {
            return .error("invalid_bubble")
        }
        syncRuntimeState()
        windowTracker.pollNow()
        return .json([
            "ok": true,
            "bot": utt.botId,
            "text": utt.text,
            "source": utt.source,
            "playing": utt.isPlaying,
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
            return .json([
                "ok": true,
                "action": "demo",
                "active_bots": activeBotsJSON()
            ])

        case "clear":
            stateMachine.clearAll(now: now)
            syncRuntimeState()
            windowTracker.pollNow()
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
        return stateMachine.orderedBots.map { bot in
            let profile = botRegistry.profile(for: bot.botId, config: cfg)
            let pack = petResolver.resolvePack(for: profile, config: cfg)
            return bot.jsonObject(petPackId: pack.id)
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
                "isProcedural": pack.isProcedural
            ]
        }
    }

    private func buildHealthJSON(now: Double) -> [String: Any] {
        let decision = windowTracker.lastDecision
        let knownBots = botRegistry.allKnownProfiles(config: stateMachine.config)
        let petsCount = petResolver.discovery.loadedCount
        return [
            "ok": true,
            "status": "ok",
            "pid": ProcessInfo.processInfo.processIdentifier,
            "port": Int(port),
            "visible": isPanelVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "enabled": stateMachine.config.enabled,
            "duty_bot": stateMachine.config.dutyBot as Any? ?? NSNull(),
            "discovered_bots_count": knownBots.count,
            "discovered_pets_count": petsCount,
            "using_procedural_fallback": petsCount == 0,
            "active_count": stateMachine.bots.count,
            "active_bots": stateMachine.orderedBots.map { $0.botId },
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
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

        return [
            "ok": true,
            "visible": isPanelVisible,
            "visibility_reason": decision.reason,
            "orca_frontmost": decision.orcaFrontmost,
            "orca_frame": rectDict(decision.orcaAppKitFrame),
            "stage_frame": rectDict(decision.stageAppKitFrame),
            "focused_bot": stateMachine.focusedBot as Any? ?? NSNull(),
            "config": stateMachine.config.jsonObject(),
            "discovered_bots": discoveredBotsJSON(),
            "discovered_pets": petResolver.discovery.packs.map { $0.jsonSummary() },
            "discovered_pets_count": petResolver.discovery.loadedCount,
            "scanned_pets_dirs": petResolver.discovery.scannedDirectories,
            "using_procedural_fallback": petResolver.discovery.loadedCount == 0,
            "active_count": stateMachine.bots.count,
            "active_bots": activeBotsJSON(),
            "tts_configured": ttsClient.isConfigured,
            "tts_online": ttsClient.isConfigured && stateMachine.ttsMatcher.daemonOnline,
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
