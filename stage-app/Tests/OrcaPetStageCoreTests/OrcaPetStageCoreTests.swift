import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import OrcaPetStageCore

@Suite("OrcaPetStageCore Interactive Tests")
struct OrcaPetStageCoreTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeBot(_ root: URL, slug: String, name: String) throws {
        let dir = root.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["id": UUID().uuidString, "name": name]
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: dir.appendingPathComponent("bot.json"))
    }

    private func createFixturePetBundle(
        in parentDir: URL,
        dirName: String,
        id: String,
        displayName: String,
        frameWidth: Int = 32,
        frameHeight: Int = 32
    ) throws -> URL {
        let bundleDir = parentDir.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        let cols = 4
        let rows = PetAnimationName.allCases.count
        let sheetW = cols * frameWidth
        let sheetH = rows * frameHeight

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: sheetW,
            height: sheetH,
            bitsPerComponent: 8,
            bytesPerRow: sheetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.4, green: 0.6, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))
        let image = try #require(ctx.makeImage())

        let sheetURL = bundleDir.appendingPathComponent("spritesheet.png")
        let dest = try #require(CGImageDestinationCreateWithURL(sheetURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))

        var anims: [String: Any] = [:]
        for anim in PetAnimationName.allCases {
            anims[anim.rawValue] = ["row": anim.expectedRow, "frames": cols]
        }
        let manifest: [String: Any] = [
            "id": id,
            "displayName": displayName,
            "spritesheetPath": "spritesheet.png",
            "frame": ["width": frameWidth, "height": frameHeight],
            "fps": 8,
            "defaultAnimation": "idle",
            "animations": anims
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try manifestData.write(to: bundleDir.appendingPathComponent("pet.json"))
        return bundleDir
    }

    // MARK: - Dynamic Bot & Pet Discovery

    @Test("Dynamic bot discovery, .codex-pet smart matching, and procedural fallback")
    func testDynamicBotDiscoveryAndAssets() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        try FileManager.default.createDirectory(at: botsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: petsDir, withIntermediateDirectories: true)

        try writeBot(botsDir, slug: "alpha-bot", name: "Alpha")
        try writeBot(botsDir, slug: "beta-bot", name: "Beta")
        try FileManager.default.createDirectory(at: botsDir.appendingPathComponent("misc-folder"), withIntermediateDirectories: true)

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let discovered = registry.discoveredProfiles()
        #expect(discovered.map { $0.id } == ["alpha-bot", "beta-bot"])
        #expect(discovered.map { $0.displayName } == ["Alpha", "Beta"])

        // Procedural fallback when zero external packs exist
        let emptyResolver = PetResolver(discovery: PetDiscoveryResult(packs: [], scannedDirectories: [], errors: [:]))
        let fallbackPack = emptyResolver.resolvePack(for: discovered[0], config: .default)
        #expect(fallbackPack.isProcedural)
        #expect(fallbackPack.frame(for: .idle, index: 0) != nil)
        #expect(fallbackPack.frame(for: .jumping, index: 0) != nil)

        // Smart name match when .codex-pet bundles exist
        _ = try createFixturePetBundle(in: petsDir, dirName: "alpha-pixel.codex-pet", id: "alpha-retro", displayName: "Alpha Pixel")
        _ = try createFixturePetBundle(in: petsDir, dirName: "beta-pixel.codex-pet", id: "beta-retro", displayName: "Beta Pixel")
        let discovery = PetAssetLoader.discoverAll(in: [petsDir])
        #expect(discovery.loadedCount == 2)
        let resolver = PetResolver(discovery: discovery)
        #expect(resolver.resolvePack(for: discovered[0], config: .default).id == "alpha-retro")
        #expect(resolver.resolvePack(for: discovered[1], config: .default).id == "beta-retro")
    }

    // MARK: - Click vs Drag Threshold

    @Test("Click vs drag threshold separates jitter clicks from deliberate drags")
    func testDragInteractionThreshold() {
        var tracker = DragInteractionTracker(thresholdPt: 5.0)
        tracker.begin(mouseLocation: CGPoint(x: 200, y: 300), petOrigin: CGPoint(x: 200, y: 300))

        let u1 = tracker.move(mouseLocation: CGPoint(x: 202, y: 302))
        #expect(!u1.isDragging)
        let clickOutcome = tracker.end(mouseLocation: CGPoint(x: 203, y: 301))
        #expect(clickOutcome == .click)

        tracker.begin(mouseLocation: CGPoint(x: 200, y: 300), petOrigin: CGPoint(x: 200, y: 300))
        let u2 = tracker.move(mouseLocation: CGPoint(x: 225, y: 315))
        #expect(u2.isDragging)
        #expect(abs(u2.origin.x - 225) < 0.1)
        #expect(abs(u2.origin.y - 315) < 0.1)
        let dropOutcome = tracker.end(mouseLocation: CGPoint(x: 240, y: 320))
        #expect(dropOutcome == .dropped(origin: CGPoint(x: 240, y: 320)))
    }

    // MARK: - Anchored Small-Range Roam, Bottom Avoidance & Persistence

    @Test("Anchored small-range roam stays near dropped anchor and persists across restarts")
    func testAnchoredSmallRangeRoamAndPersistence() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "scout", name: "Scout")

        let stateURL = tmp.appendingPathComponent("state.json")
        let store = PetStateStore(fileURL: stateURL)
        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 72.0
        cfg.showDiscoveredBots = true

        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: registry, stateStore: store)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1440, height: 900)])
        let initialBot = try #require(sm.bots["scout"])
        #expect(!initialBot.isAnchored)

        var t = 1000.0
        sm.beginDrag(botId: "scout", screenCenterX: 300, screenBottomY: 120, now: t)
        #expect(sm.bots["scout"]?.isDragging == true)
        sm.updateDrag(botId: "scout", screenCenterX: 520, screenBottomY: 380)
        sm.endDrag(botId: "scout", screenCenterX: 520, screenBottomY: 380, now: t + 0.5)

        #expect(sm.bots["scout"]?.isAnchored == true)
        #expect(sm.placements["scout"]?.anchorX == 520)
        #expect(sm.placements["scout"]?.anchorY == 380)

        var moved = false
        for _ in 0..<520 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            let bot = try #require(sm.bots["scout"])
            #expect(bot.anchoredX >= 520.0 - 72.5)
            #expect(bot.anchoredX <= 520.0 + 72.5)
            #expect(abs(bot.anchoredY - 380.0) < 0.1)
            if abs(bot.anchoredX - 520.0) > 2.0 {
                moved = true
            }
        }
        #expect(moved)

        sm.hideBot(botId: "scout", now: t)
        #expect(sm.bots["scout"] == nil)

        let reloaded = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: registry, stateStore: store)
        #expect(reloaded.hiddenBots.contains("scout"))
        #expect(reloaded.bots["scout"] == nil)
        #expect(reloaded.placements["scout"]?.anchorX == 520)

        // resetPositions clears custom anchors without silently unhiding hidden bots
        reloaded.resetPositions(now: t + 1.0)
        #expect(reloaded.hiddenBots.contains("scout"))
        #expect(reloaded.placements.isEmpty)

        // Explicit unhide / showAllHiddenBots restores hidden pets
        reloaded.showAllHiddenBots(now: t + 2.0)
        #expect(reloaded.hiddenBots.isEmpty)
        #expect(reloaded.bots["scout"] != nil)
        #expect(reloaded.bots["scout"]?.isAnchored == false)
    }

    @Test("Default free-roam baseline stays above Orca bottom input area")
    func testDefaultFreeRoamBottomAvoidance() {
        let orcaFrame = CGRect(x: 120, y: 40, width: 1000, height: 800)
        let baselineY = PetGeometry.defaultFreeRoamBaselineY(
            orcaAppKitFrame: orcaFrame,
            spriteHeight: 104,
            bottomSafeInset: 86
        )
        #expect(abs(baselineY - 126.0) < 0.1)

        let shortFrame = CGRect(x: 120, y: 40, width: 800, height: 180)
        let shortBaseline = PetGeometry.defaultFreeRoamBaselineY(
            orcaAppKitFrame: shortFrame,
            spriteHeight: 104,
            bottomSafeInset: 200
        )
        #expect(shortBaseline + 104.0 <= shortFrame.maxY)
    }

    // MARK: - Click Cooldown, Phrases & Concise Right-Click Menu

    @Test("Click cooldown blocks rapid TTS spam and auto-clears click bubbles")
    func testClickCooldownAndCustomPhrases() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "pilot", name: "Pilot")

        var cfg = StageConfig.default
        cfg.languageOverride = .zh
        cfg.clickCooldownSec = 3.5
        cfg.showDiscoveredBots = true
        cfg.botClickPhrases = ["pilot": ["短句一", "短句二"]]

        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)
        let sm = StageStateMachine(config: cfg, registry: registry)

        let r1 = try #require(sm.handlePetClicked(botId: "pilot", now: 100.0))
        #expect(r1.visualTriggered)
        #expect(r1.shouldSpeak)
        #expect(["短句一", "短句二"].contains(r1.phrase))
        #expect(sm.bots["pilot"]?.bubble != nil)

        let r2 = try #require(sm.handlePetClicked(botId: "pilot", now: 101.0))
        #expect(!r2.shouldSpeak)
        // During cooldown with active click bubble, keep current phrase stable instead of silently swapping
        #expect(r2.phrase == r1.phrase)

        let r3 = try #require(sm.handlePetClicked(botId: "pilot", now: 103.7))
        #expect(r3.shouldSpeak)
        #expect(r3.phrase != r1.phrase)

        sm.tick(dt: 0.1, now: 109.0)
        #expect(sm.bots["pilot"]?.bubble == nil)
    }

    @Test("Right-click menu uses concise natural zh/en wording and conditional Free Roam item")
    func testRightClickMenuModel() {
        let zhFree = PetContextMenuModel.buildItems(botId: "pilot", isAnchored: false, language: .zh)
        #expect(zhFree == [
            .action(title: "隐藏这只", action: .hideBot(botId: "pilot")),
            .action(title: "重置位置", action: .resetPositions),
            .separator,
            .action(title: "关闭", action: .closeStage)
        ])

        let zhAnchored = PetContextMenuModel.buildItems(botId: "pilot", isAnchored: true, language: .zh)
        #expect(zhAnchored == [
            .action(title: "自由走动", action: .freeRoam(botId: "pilot")),
            .action(title: "隐藏这只", action: .hideBot(botId: "pilot")),
            .action(title: "重置位置", action: .resetPositions),
            .separator,
            .action(title: "关闭", action: .closeStage)
        ])

        let enAnchored = PetContextMenuModel.buildItems(botId: "pilot", isAnchored: true, language: .en)
        #expect(enAnchored == [
            .action(title: "Free Roam", action: .freeRoam(botId: "pilot")),
            .action(title: "Hide", action: .hideBot(botId: "pilot")),
            .action(title: "Reset Positions", action: .resetPositions),
            .separator,
            .action(title: "Close", action: .closeStage)
        ])
    }

    // MARK: - Window Frontmost & Anti-False-Hide Guard

    @Test("WindowTracker prevents false hiding during drag or right-click menu, hides on app switch")
    func testWindowTrackerInteractionGuard() {
        let orcaWin = CGWindowSnapshot(
            ownerName: "Orca",
            ownerPID: 100,
            layer: 0,
            alpha: 1.0,
            cgBounds: CGRect(x: 100, y: 100, width: 1000, height: 700)
        )

        let duringMenu = WindowTrackerCore.evaluate(
            windows: [orcaWin],
            orcaPID: 100,
            frontmostPID: 200,
            ownPID: 200,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            isInteracting: true,
            wasOrcaFrontmost: true
        )
        #expect(duringMenu.visible)
        #expect(duringMenu.reason == "ok")

        let switchedAway = WindowTrackerCore.evaluate(
            windows: [orcaWin],
            orcaPID: 100,
            frontmostPID: 300,
            ownPID: 200,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            isInteracting: false,
            wasOrcaFrontmost: true
        )
        #expect(!switchedAway.visible)
        #expect(switchedAway.reason == "orca_not_frontmost")
    }

    // MARK: - Frozen Voice Bubble Bug Regression Tests

    @Test("Working bot TTS bubble expires cleanly after playback stops instead of freezing forever")
    func testWorkingBotTTSBubbleExpiresWhenPlaybackStops() {
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        let sm = StageStateMachine(config: cfg, registry: BotRegistry(scanImmediately: false))

        let t0 = 2000.0
        sm.handleAgentStatus(bot: "worker", state: .working, now: t0)
        for i in 1...40 {
            sm.tick(dt: 0.1, now: t0 + Double(i) * 0.1)
        }
        let tWork = t0 + 4.0
        #expect(sm.bots["worker"]?.phase == .working)

        let playingPayload = TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(bot: "worker", text: "正在汇报进度。", source: "mcp:worker", groupId: "grp-1", at: tWork),
            recent: []
        )
        sm.handleTTSStatus(playingPayload, now: tWork)
        #expect(sm.bots["worker"]?.bubble?.text == "正在汇报进度。")
        #expect(sm.bots["worker"]?.bubble?.expiresAt != nil)

        // TTS stops while bot is still working
        let stoppedPayload = TTSStatusPayload(
            status: "ok",
            playing: false,
            synthesizing: false,
            current: nil,
            recent: [TTSRawItem(bot: "worker", text: "正在汇报进度。", source: "mcp:worker", groupId: "grp-1", at: tWork)]
        )
        sm.handleTTSStatus(stoppedPayload, now: tWork + 1.0)

        // Bubble must clear within ttsPostPlayHoldSec
        sm.tick(dt: 0.1, now: tWork + 4.0)
        #expect(sm.bots["worker"]?.bubble == nil)
    }

    @Test("Repeated stale TTS status polls cannot extend bubble past hard TTL and never freeze movement")
    func testStaleTTSPollCannotInfinitelyExtendBubble() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "speaker", name: "Speaker")

        var cfg = StageConfig.default
        cfg.showDiscoveredBots = true
        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)
        let sm = StageStateMachine(config: cfg, registry: registry)

        let t0 = 5000.0
        let stalePayload = TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(bot: "speaker", text: "这条状态一直滞留不刷新。", source: "mcp:speaker", groupId: "grp-stuck", at: t0),
            recent: []
        )

        for step in 0..<40 {
            let now = t0 + Double(step) * 0.5
            sm.handleTTSStatus(stalePayload, now: now)
            sm.tick(dt: 0.1, now: now)
            if step == 1 {
                #expect(sm.bots["speaker"]?.bubble?.text == "这条状态一直滞留不刷新。")
            }
        }

        // Past 14s hard TTL, bubble is forcefully cleared even though daemon keeps returning playing: true
        #expect(sm.bots["speaker"]?.bubble == nil)
        #expect(!sm.ttsMatcher.isPlaying(botId: "speaker", now: t0 + 20.0))

        // Pet resumes strolling normally (within calm 18-45s rhythm)
        let startX = try #require(sm.bots["speaker"]?.x)
        var moved = false
        for step in 1...520 {
            sm.tick(dt: 0.1, now: t0 + 20.0 + Double(step) * 0.1)
            if let curX = sm.bots["speaker"]?.x, abs(curX - startX) > 1.0 {
                moved = true
                break
            }
        }
        #expect(moved)
    }

    @Test("TTS offline self-healing and closing stage immediately clear bubbles")
    func testTTSOfflineAndCloseStageClearBubbles() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "helper", name: "Helper")

        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = true
        let sm = StageStateMachine(config: cfg, registry: registry)

        let t0 = 8000.0
        let payload = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "helper", text: "准备开始。", source: "mcp:helper", groupId: "grp-off", at: t0)
        )
        sm.handleTTSStatus(payload, now: t0)
        #expect(sm.bots["helper"]?.bubble != nil)

        sm.handleTTSOffline(now: t0 + 0.5)
        sm.tick(dt: 0.1, now: t0 + 3.5)
        #expect(sm.bots["helper"]?.bubble == nil)

        sm.handleExternalBubble(bot: "helper", text: "通知消息", durationSec: 10.0, now: t0 + 5.0)
        #expect(sm.bots["helper"]?.bubble != nil)

        var disabledCfg = sm.config
        disabledCfg.enabled = false
        sm.updateConfig(disabledCfg, now: t0 + 5.2)
        #expect(sm.bots["helper"]?.bubble == nil)
    }

    @Test("Default on-demand mode shows only active/speaking bots, remembers drag anchor, defers exit during interaction, and exits cleanly")
    func testOnDemandModeDefaultAnchorReuseAndDeferredExit() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "worker-a", name: "Worker A")
        try writeBot(tmp, slug: "idle-b", name: "Idle B")

        let stateURL = tmp.appendingPathComponent("state.json")
        let store = PetStateStore(fileURL: stateURL)
        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)

        // Default config MUST have showDiscoveredBots == false (clean stage when idle)
        #expect(StageConfig.default.showDiscoveredBots == false)
        let sm = StageStateMachine(config: .default, stageWidth: 1000.0, registry: registry, stateStore: store)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1440, height: 900)])
        #expect(sm.bots.isEmpty)

        // Only worker-a starts working -> only worker-a appears; idle-b stays absent
        var t = 10000.0
        sm.handleAgentStatus(bot: "worker-a", state: .working, now: t)
        #expect(sm.bots.keys.sorted() == ["worker-a"])
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["worker-a"]?.phase == .working)

        // Drag worker-a to (560, 410) and drop -> remembers placement & stays calmly in place while working
        sm.beginDrag(botId: "worker-a", screenCenterX: 300, screenBottomY: 120, now: t)
        sm.updateDrag(botId: "worker-a", screenCenterX: 560, screenBottomY: 410)
        sm.endDrag(botId: "worker-a", screenCenterX: 560, screenBottomY: 410, now: t + 0.3)
        t += 0.3
        #expect(sm.placements["worker-a"]?.anchorX == 560)
        #expect(sm.placements["worker-a"]?.anchorY == 410)

        for _ in 0..<50 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            let bot = try #require(sm.bots["worker-a"])
            #expect(abs(bot.anchoredX - 560.0) < 0.1, "Working bot should remain calmly in place at its anchor")
            #expect(bot.animation == .running)
        }

        // Finish task -> transitions to reviewing; user drags mid-review so it MUST NOT exit while held
        sm.handleAgentStatus(bot: "worker-a", state: .done, now: t)
        #expect(sm.bots["worker-a"]?.phase == .reviewing)
        sm.beginDrag(botId: "worker-a", screenCenterX: 560, screenBottomY: 410, now: t + 1.0)
        for _ in 0..<80 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["worker-a"] != nil, "Pet must not disappear while user is actively dragging it")

        // Drop pet -> exits cleanly once drag finishes and review bubble already elapsed
        sm.endDrag(botId: "worker-a", screenCenterX: 560, screenBottomY: 410, now: t)
        for _ in 0..<30 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots.isEmpty, "Finished bot must exit cleanly after drag finishes")

        // Next time worker-a speaks via TTS, it appears on-demand at its remembered anchor (560, 410)
        let ttsPayload = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "worker-a", text: "又来汇报啦。", source: "mcp:worker-a", groupId: "grp-reenter", at: t)
        )
        sm.handleTTSStatus(ttsPayload, now: t)
        let reentered = try #require(sm.bots["worker-a"])
        #expect(reentered.isAnchored)
        #expect(abs(reentered.anchoredX - 560.0) < 0.1)
        #expect(abs(reentered.anchoredY - 410.0) < 0.1)

        // Click during reviewing defers exit until click bubble finishes, then exits cleanly
        _ = sm.handlePetClicked(botId: "worker-a", now: t + 0.5)
        sm.handleTTSStatus(TTSStatusPayload(status: "ok", playing: false, current: nil, recent: []), now: t + 0.8)
        t += 2.0
        sm.tick(dt: 0.1, now: t)
        #expect(sm.bots["worker-a"] != nil, "Click bubble must defer exit until it naturally clears")

        for _ in 0..<60 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots.isEmpty, "Bot must exit cleanly once click bubble finishes")
    }

    // MARK: - Burst & Replay Guard, Default Done Bubble Preservation, and Concurrency Cap

    @Test("Standalone done event never summons absent or idle bots, while active working->done preserves default completion bubble")
    func testDoneLifecycleGateAndPreservedCompletionBubble() throws {
        var cfg = StageConfig.default
        cfg.languageOverride = .zh
        cfg.showDiscoveredBots = false
        #expect(cfg.appearanceScope == .all)
        #expect(cfg.engagedWindowSec == 600.0)
        #expect(cfg.maxConcurrentPets == 3)
        let cfgJSON = cfg.jsonObject()
        #expect(cfgJSON["privacyDemoMode"] == nil)
        #expect(cfgJSON["privacy_demo_mode"] == nil)

        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: BotRegistry(scanImmediately: false))
        let t0 = 20_000.0

        // Absent bot receives standalone `.done` (e.g. session replay) -> MUST NOT be summoned
        sm.handleAgentStatus(bot: "ghost-bot", state: .done, now: t0)
        #expect(sm.bots["ghost-bot"] == nil)
        #expect(sm.bots.isEmpty)

        // Active bot transitions working -> done -> enters reviewing and keeps default zh completion bubble
        sm.handleAgentStatus(bot: "active-bot", state: .working, now: t0 + 1.0)
        #expect(sm.bots["active-bot"] != nil)
        for step in 1...40 {
            sm.tick(dt: 0.1, now: t0 + 1.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["active-bot"]?.phase == .working)

        sm.handleAgentStatus(bot: "active-bot", state: .done, now: t0 + 6.0)
        let reviewing = try #require(sm.bots["active-bot"])
        #expect(reviewing.phase == .reviewing)
        let bubble = try #require(reviewing.bubble)
        #expect(bubble.kind == .done)
        #expect(!bubble.isFromTTS)
        #expect(!bubble.text.isEmpty)
    }

    @Test("Default all scope lets cross-bot background working and TTS appear immediately while still blocking standalone done replay")
    func testDefaultAllScopeCrossBotHandoffAndReplayGuard() throws {
        let cfg = StageConfig.default
        #expect(cfg.appearanceScope == .all)

        let sm = StageStateMachine(config: cfg, stageWidth: 1280.0, registry: BotRegistry(scanImmediately: false))
        let t0 = 25_000.0

        // User is focused on Bot A (`alpha`)
        sm.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0)

        // Unvisited Bot B (`beta`) receives background handoff and starts working -> must immediately appear
        sm.handleAgentStatus(bot: "beta", displayName: "Beta", state: .working, now: t0 + 1.0)
        #expect(sm.bots["beta"] != nil, "Cross-bot working handoff must appear immediately under default all scope")

        // Unvisited Bot C (`gamma`) speaks via TTS -> must immediately summon and show speech bubble on arrival
        let gammaTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "gamma", text: "后台任务已完成。", source: "mcp:gamma", groupId: "grp-gamma-1", at: t0 + 2.0)
        )
        sm.handleTTSStatus(gammaTTS, now: t0 + 2.0)
        #expect(sm.bots["gamma"] != nil, "Cross-bot TTS playback must summon pet under default all scope")
        for step in 1...20 {
            sm.tick(dt: 0.1, now: t0 + 2.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["gamma"]?.bubble?.text == "后台任务已完成。")
        #expect(sm.bots["gamma"]?.bubble?.isFromTTS == true)

        // Unvisited Bot D (`delta`) receiving standalone replayed `.done` or `.failed` MUST still be blocked
        sm.handleAgentStatus(bot: "delta", displayName: "Delta", state: .done, now: t0 + 3.0)
        sm.handleAgentStatus(bot: "delta", displayName: "Delta", state: .failed, now: t0 + 3.5)
        #expect(sm.bots["delta"] == nil, "Standalone done/failed replay must remain blocked in default all scope")
    }

    @Test("maxConcurrentPets caps active pets and preserves focused, speaking/dragging, and earlier entrants")
    func testMaxConcurrentPetsCapAndPriorityRetention() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        for slug in ["bot-1", "bot-2", "bot-3", "bot-4", "bot-5"] {
            try writeBot(tmp, slug: slug, name: slug.uppercased())
        }

        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        cfg.appearanceScope = .all
        cfg.maxConcurrentPets = 3
        let registry = BotRegistry(botsDirectory: tmp, scanImmediately: true)
        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: registry)

        let t = 30_000.0
        sm.handleAgentStatus(bot: "bot-1", state: .working, now: t)
        sm.handleAgentStatus(bot: "bot-2", state: .working, now: t + 1.0)
        sm.handleAgentStatus(bot: "bot-3", state: .working, now: t + 2.0)
        #expect(sm.bots.values.filter { $0.phase != .leaving }.count == 3)

        // 4th equal-priority bot is rejected so earlier entrants stay
        sm.handleAgentStatus(bot: "bot-4", state: .working, now: t + 3.0)
        #expect(sm.bots["bot-4"] == nil)
        #expect(Set(sm.bots.keys) == Set(["bot-1", "bot-2", "bot-3"]))

        // Focused bot has highest priority -> preempts latest lower-priority entrant (bot-3)
        sm.handleWorkspaceChanged(bot: "bot-4")
        sm.handleAgentStatus(bot: "bot-4", state: .working, now: t + 4.0)
        #expect(sm.bots["bot-4"] != nil)
        #expect(sm.bots["bot-3"]?.phase == .leaving)
        #expect(sm.bots.values.filter { $0.phase != .leaving }.count == 3)

        // Dragging bot-2 protects it; speaking TTS bot-5 preempts lower-priority bot-1 (leaving bot-4 focused & bot-2 dragging)
        sm.beginDrag(botId: "bot-2", screenCenterX: 400, screenBottomY: 200, now: t + 5.0)
        let ttsPayload = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "bot-5", text: "我有重要消息。", source: "mcp:bot-5", groupId: "grp-cap", at: t + 6.0)
        )
        sm.handleTTSStatus(ttsPayload, now: t + 6.0)
        #expect(sm.bots["bot-5"] != nil)
        #expect(sm.bots["bot-4"]?.phase != .leaving, "Focused bot must be retained")
        #expect(sm.bots["bot-2"]?.isDragging == true, "Dragging bot must be retained")
        #expect(sm.bots["bot-1"]?.phase == .leaving, "Lowest-priority idle/background entrant should be evicted")
        #expect(sm.bots.values.filter { $0.phase != .leaving }.count == 3)

        // Explicit showDiscoveredBots == true bypasses concurrency cap so all discovered residents appear
        sm.endDrag(botId: "bot-2", screenCenterX: 400, screenBottomY: 200, now: t + 7.0)
        var residentCfg = sm.config
        residentCfg.showDiscoveredBots = true
        sm.updateConfig(residentCfg, now: t + 8.0)
        #expect(sm.bots.values.filter { $0.phase != .leaving }.count == 5)
    }

    @Test("Config patch round-trips appearanceScope, engagedWindowSec, and maxConcurrentPets")
    func testAppearanceScopeAndConcurrencyConfigPatch() {
        let patch = StageConfigPatch.fromJSONObject([
            "appearance_scope": "focused",
            "engaged_window_sec": 900,
            "max_concurrent_pets": 5
        ])
        let updated = patch.apply(to: .default)
        #expect(updated.appearanceScope == .focused)
        #expect(updated.engagedWindowSec == 900.0)
        #expect(updated.maxConcurrentPets == 5)

        let json = updated.jsonObject()
        #expect(json["appearance_scope"] as? String == "focused")
        #expect(json["appearanceScope"] as? String == "focused")
        #expect(json["engaged_window_sec"] as? Double == 900.0)
        #expect(json["max_concurrent_pets"] as? Int == 5)
    }

    @Test("TTS polling and external bubbles strictly respect engaged and focused appearance scopes")
    func testTTSAndBubbleRespectEngagedAndFocusedScopes() throws {
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        cfg.appearanceScope = .engaged
        cfg.engagedWindowSec = 600.0

        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: BotRegistry(scanImmediately: false))
        let t0 = 40_000.0
        sm.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0)

        // Unengaged background bot speaking via TTS (e.g. scheduled cron reminder) MUST NOT summon
        let bgTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "cron-bot", text: "Background reminder", source: "cli", groupId: "grp-cron-1", at: t0 + 1.0)
        )
        sm.handleTTSStatus(bgTTS, now: t0 + 1.0)
        #expect(sm.bots["cron-bot"] == nil, "Unengaged background TTS bot must not be summoned in engaged scope")

        // Unengaged external /bubble with default summonIfAbsent: true MUST NOT summon
        _ = sm.handleExternalBubble(bot: "cron-bot", text: "External ping", source: "bubble", summonIfAbsent: true, now: t0 + 2.0)
        #expect(sm.bots["cron-bot"] == nil, "Unengaged external bubble must not summon in engaged scope")

        // Focused bot speaking via TTS IS summoned
        let focusedTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "alpha", text: "Focused reply", source: "mcp:alpha", groupId: "grp-alpha-1", at: t0 + 3.0)
        )
        sm.handleTTSStatus(focusedTTS, now: t0 + 3.0)
        #expect(sm.bots["alpha"] != nil, "Focused bot speaking via TTS should be summoned")

        // Switch focus alpha -> beta: alpha remains engaged within 600s, gamma stays unengaged
        sm.handleWorkspaceChanged(bot: "beta", displayName: "Beta", now: t0 + 10.0)
        sm.clearAll(now: t0 + 11.0)
        let recentTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "alpha", text: "Recent follow-up", source: "mcp:alpha", groupId: "grp-alpha-2", at: t0 + 120.0)
        )
        sm.handleTTSStatus(recentTTS, now: t0 + 120.0)
        #expect(sm.bots["alpha"] != nil, "Recently engaged bot within window should be summoned by TTS")

        // Advance past 600s engaged window -> alpha expires and TTS no longer summons it
        sm.clearAll(now: t0 + 620.0)
        let expiredTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "alpha", text: "Too late", source: "mcp:alpha", groupId: "grp-alpha-3", at: t0 + 625.0)
        )
        sm.handleTTSStatus(expiredTTS, now: t0 + 625.0)
        #expect(sm.bots["alpha"] == nil, "Expired engaged bot must not be summoned by TTS")

        // Focused-only scope blocks recently visited non-focused bot and dismisses non-focused active bots
        var focusedCfg = sm.config
        focusedCfg.appearanceScope = .focused
        sm.updateConfig(focusedCfg, now: t0 + 630.0)
        sm.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0 + 631.0)
        sm.handleAgentStatus(bot: "alpha", state: .working, now: t0 + 632.0)
        #expect(sm.bots["alpha"] != nil)
        sm.handleWorkspaceChanged(bot: "beta", displayName: "Beta", now: t0 + 635.0)
        #expect(sm.bots["alpha"]?.phase == .leaving, "Switching focus in focused scope must dismiss previous bot")
        let nonFocusedTTS = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "alpha", text: "Not focused", source: "mcp:alpha", groupId: "grp-alpha-4", at: t0 + 636.0)
        )
        sm.handleTTSStatus(nonFocusedTTS, now: t0 + 636.0)
        #expect(sm.bots["alpha"]?.phase == .leaving, "Non-focused bot must stay dismissed in focused scope")
    }

    @Test("handleSync clears null focus, never fabricates done bubbles on omission, and gates standalone failed/unengaged status")
    func testSyncNullFocusNoFabricatedDoneAndStrictGates() {
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        cfg.appearanceScope = .engaged
        cfg.languageOverride = .zh

        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, registry: BotRegistry(scanImmediately: false))
        let t0 = 50_000.0
        sm.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0)

        // Defense-in-depth: unengaged bot working event is blocked once workspace focus context is active
        sm.handleAgentStatus(bot: "unvisited", state: .working, now: t0 + 1.0)
        #expect(sm.bots["unvisited"] == nil)

        // Standalone failed event (direct or done+failure) never summons absent bot
        sm.handleAgentStatus(bot: "alpha", state: .failed, now: t0 + 2.0)
        #expect(sm.bots["alpha"] == nil)
        sm.handleAgentStatus(bot: "alpha", state: .done, outcome: "failure", now: t0 + 3.0)
        #expect(sm.bots["alpha"] == nil)

        // Working bot omitted from sync exits quietly via .leaving instead of fabricating a .reviewing "处理完了" bubble
        sm.handleAgentStatus(bot: "alpha", state: .working, now: t0 + 4.0)
        #expect(sm.bots["alpha"] != nil)
        sm.handleSync(
            entries: [],
            focusedBot: nil,
            focusedBotProvided: true,
            engagedBots: [:],
            now: t0 + 10.0
        )
        #expect(sm.focusedBot == nil, "Explicit focused_bot: null in sync must clear focusedBot")
        #expect(sm.bots["alpha"]?.phase == .leaving, "Omitted working bot in sync must leave quietly")
        #expect(sm.bots["alpha"]?.bubble == nil, "Omitted working bot in sync must not show a fabricated done bubble")
    }

    // MARK: - P0 Security Hardening: HTTP Parser, Security Guard, Auth Token, Privileged Config & Path Traversal

    @Test("HTTP parser rejects chunked encoding, malformed/oversized Content-Length, and partial bodies")
    func testHTTPParserHardening() {
        let chunked = Data("POST /config HTTP/1.1\r\nHost: 127.0.0.1:19882\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(chunked) == .error(statusCode: 501, statusText: "Not Implemented", code: "chunked_not_supported"))

        let negLen = Data("POST /config HTTP/1.1\r\nHost: 127.0.0.1:19882\r\nContent-Length: -5\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(negLen) == .error(statusCode: 400, statusText: "Bad Request", code: "invalid_content_length"))

        let badLen = Data("POST /config HTTP/1.1\r\nHost: 127.0.0.1:19882\r\nContent-Length: abc\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(badLen) == .error(statusCode: 400, statusText: "Bad Request", code: "invalid_content_length"))

        let hugeLen = Data("POST /config HTTP/1.1\r\nHost: 127.0.0.1:19882\r\nContent-Length: 300000\r\n\r\n{}".utf8)
        #expect(HTTPRequestParser.parse(hugeLen) == .error(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))

        let partial = Data("POST /config HTTP/1.1\r\nHost: 127.0.0.1:19882\r\nContent-Length: 20\r\n\r\n{\"a\":1}".utf8)
        #expect(HTTPRequestParser.parse(partial) == .incomplete)
    }

    @Test("HTTPSecurityGuard enforces Host, Origin, Sec-Fetch-Site, JSON Content-Type, and Bearer/Header token")
    func testHTTPSecurityGuard() {
        let token = AuthTokenManager.generateHexToken(byteCount: 32)
        #expect(token.count == 64)

        // DNS Rebinding Host blocked
        let badHostReq = ParsedHTTPRequest(method: "GET", path: "/health", headers: ["host": "evil.example:19882"], body: Data())
        #expect(HTTPSecurityGuard.validate(request: badHostReq, port: 19882, expectedToken: token)?.statusCode == 403)

        // Cross-site fetch blocked
        let crossSiteReq = ParsedHTTPRequest(
            method: "GET",
            path: "/health",
            headers: ["host": "127.0.0.1:19882", "sec-fetch-site": "cross-site"],
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: crossSiteReq, port: 19882, expectedToken: token)?.statusCode == 403)

        // External Origin blocked; orca:// allowed
        let badOriginReq = ParsedHTTPRequest(
            method: "GET",
            path: "/health",
            headers: ["host": "127.0.0.1:19882", "origin": "https://attacker.test"],
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: badOriginReq, port: 19882, expectedToken: token)?.statusCode == 403)

        let okHealthReq = ParsedHTTPRequest(
            method: "GET",
            path: "/health",
            headers: ["host": "localhost:19882", "origin": "orca://app"],
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: okHealthReq, port: 19882, expectedToken: token) == nil)

        // POST without application/json -> 415
        let textPost = ParsedHTTPRequest(
            method: "POST",
            path: "/config",
            headers: ["host": "127.0.0.1:19882", "content-type": "text/plain", "authorization": "Bearer \(token)"],
            body: Data("{}".utf8)
        )
        #expect(HTTPSecurityGuard.validate(request: textPost, port: 19882, expectedToken: token)?.statusCode == 415)

        // POST without token -> 401
        let unauthPost = ParsedHTTPRequest(
            method: "POST",
            path: "/config",
            headers: ["host": "127.0.0.1:19882", "content-type": "application/json"],
            body: Data("{}".utf8)
        )
        #expect(HTTPSecurityGuard.validate(request: unauthPost, port: 19882, expectedToken: token)?.statusCode == 401)

        // POST with Bearer or X-Orca-Pet-Token -> allowed
        let bearerPost = ParsedHTTPRequest(
            method: "POST",
            path: "/config",
            headers: ["host": "127.0.0.1:19882", "content-type": "application/json; charset=utf-8", "authorization": "Bearer \(token)"],
            body: Data("{}".utf8)
        )
        #expect(HTTPSecurityGuard.validate(request: bearerPost, port: 19882, expectedToken: token) == nil)

        let headerPost = ParsedHTTPRequest(
            method: "POST",
            path: "/config",
            headers: ["host": "[::1]:19882", "content-type": "application/json", "x-orca-pet-token": token],
            body: Data("{}".utf8)
        )
        #expect(HTTPSecurityGuard.validate(request: headerPost, port: 19882, expectedToken: token) == nil)
    }

    @Test("HTTP POST /config rejects privileged fields and arbitrary botPets paths, and fixes Bool-as-NSNumber & language_override lock")
    func testConfigSecurityAndTypeParsing() {
        let httpRes = StageConfigPatch.fromHTTPJSONObject([
            "ttsSpeakCommand": "/bin/sh -c id",
            "ttsStatusUrl": "http://169.254.169.254/latest",
            "petsDirs": ["/tmp/evil"],
            "allowNonLoopbackTts": true,
            "botPets": ["alpha": "/etc/passwd", "beta": "fox-pixel", "gamma": "__procedural__"]
        ], allowedPackIds: ["fox-pixel"])
        #expect(httpRes.hasRejections)
        #expect(httpRes.rejectedFields.contains("ttsSpeakCommand"))
        #expect(httpRes.rejectedFields.contains("ttsStatusUrl"))
        #expect(httpRes.rejectedFields.contains("petsDirs"))
        #expect(httpRes.rejectedFields.contains("allowNonLoopbackTts"))
        #expect(httpRes.rejectedFields.contains("botPets.alpha"))
        #expect(!httpRes.rejectedFields.contains("botPets.beta"))
        #expect(!httpRes.rejectedFields.contains("botPets.gamma"))

        // Bool must not be coerced to Double/Int
        let boolObj: [String: Any] = ["spriteScale": true, "maxConcurrentPets": false]
        let boolPatch = StageConfigPatch.fromJSONObject(boolObj)
        #expect(boolPatch.spriteScale == nil)
        #expect(boolPatch.maxConcurrentPets == nil)

        // Round-tripping config with language_override: null must NOT lock languageOverride
        let defaultJSON = StageConfig.default.jsonObject(sanitized: true)
        let roundTrip = StageConfigPatch.fromJSONObject(defaultJSON).apply(to: .default)
        #expect(roundTrip.languageOverride == nil)

        // Loopback URL validation
        #expect(LoopbackURLValidator.validateTTSURL("http://127.0.0.1:19881/status", allowNonLoopback: false) != nil)
        #expect(LoopbackURLValidator.validateTTSURL("http://169.254.169.254/status", allowNonLoopback: false) == nil)
        #expect(LoopbackURLValidator.validateTTSURL("http://192.168.1.5:8080/status", allowNonLoopback: true) != nil)
    }

    @Test("PetAssetLoader blocks path traversal, rejects oversized frames, and discovers symlinked bundle directories")
    func testPetAssetLoaderSecurityAndSymlinks() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1) Traversal spritesheetPath `../escape.png` must throw
        let badBundle = tmp.appendingPathComponent("evil.codex-pet", isDirectory: true)
        try FileManager.default.createDirectory(at: badBundle, withIntermediateDirectories: true)
        let outsidePng = tmp.appendingPathComponent("escape.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsidePng)
        let badManifest: [String: Any] = [
            "id": "evil",
            "displayName": "Evil",
            "spritesheetPath": "../escape.png",
            "frame": ["width": 32, "height": 32],
            "animations": ["idle": ["row": 0, "frames": 1]]
        ]
        try JSONSerialization.data(withJSONObject: badManifest).write(to: badBundle.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) {
            _ = try PetAssetLoader.loadPack(bundleURL: badBundle)
        }

        // 2) Symlinked directory discovery + deduplication
        let realStore = tmp.appendingPathComponent("real-packs", isDirectory: true)
        let scanRoot = tmp.appendingPathComponent("scan-root", isDirectory: true)
        try FileManager.default.createDirectory(at: realStore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scanRoot, withIntermediateDirectories: true)
        let realBundle = try createFixturePetBundle(in: realStore, dirName: "fox.codex-pet", id: "fox-pack", displayName: "Fox")
        let linkURL = scanRoot.appendingPathComponent("fox-link.codex-pet")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realBundle)

        let discovered = PetAssetLoader.discoverAll(in: [scanRoot, realStore])
        #expect(discovered.loadedCount == 1)
        #expect(discovered.packs.first?.id == "fox-pack")
    }

    // MARK: - Smart Edge Docking, Relative-to-Orca Anchor & Esc Drag Cancel

    @Test("Smart auto dock chooses bottom-right on wide, bottom-left on medium, and above-composer on narrow windows")
    func testSmartEdgeDocking() {
        #expect(StageConfig.default.dockEdge == .auto)
        #expect(StageConfig.default.bottomSafeInset == 156.0)

        #expect(SlotAllocator.resolvedDockMode(dockEdge: .auto, stageWidth: 1440) == .bottomRight)
        #expect(SlotAllocator.resolvedDockMode(dockEdge: .auto, stageWidth: 1000) == .bottomLeft)
        #expect(SlotAllocator.resolvedDockMode(dockEdge: .auto, stageWidth: 680) == .aboveComposer)

        let rightSlot0 = SlotAllocator.allocateSlot(for: "a", occupied: [:], stageWidth: 1440, spriteWidth: 96, dockEdge: .auto)
        #expect(rightSlot0 >= 1300.0, "Wide window should dock in bottom-right tray away from center composer")

        let leftSlot0 = SlotAllocator.allocateSlot(for: "a", occupied: [:], stageWidth: 1000, spriteWidth: 96, dockEdge: .auto)
        #expect(leftSlot0 <= 120.0, "Medium window should dock in bottom-left sidebar footer")

        let wideFrame = CGRect(x: 100, y: 50, width: 1440, height: 900)
        let narrowFrame = CGRect(x: 100, y: 50, width: 640, height: 700)
        #expect(SlotAllocator.freeRoamBaselineY(orcaAppKitFrame: wideFrame, spriteHeight: 104, dockEdge: .auto, bottomSafeInset: 156) == 54.0)
        #expect(SlotAllocator.freeRoamBaselineY(orcaAppKitFrame: narrowFrame, spriteHeight: 104, dockEdge: .auto, bottomSafeInset: 156) == 206.0)
    }

    @Test("Relative-to-Orca anchors follow window movement and Esc drag cancel restores original spot without persisting")
    func testRelativeOrcaAnchorAndCancelDrag() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeBot(tmp, slug: "buddy", name: "Buddy")

        let store = PetStateStore(fileURL: tmp.appendingPathComponent("state.json"))
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(botsDirectory: tmp, scanImmediately: true), stateStore: store)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        sm.updateOrcaFrame(CGRect(x: 100, y: 100, width: 1280, height: 800))

        // Drop inside Orca near right edge (x=1200, y=260 -> offsetX=180 from right, offsetY=160 from bottom)
        sm.beginDrag(botId: "buddy", screenCenterX: 1100, screenBottomY: 120, now: 10.0)
        sm.endDrag(botId: "buddy", screenCenterX: 1200, screenBottomY: 260, now: 10.5)
        #expect(sm.placements["buddy"]?.isRelativeToOrca == true)
        #expect(sm.placements["buddy"]?.relativeEdge == "right")

        // Move Orca window right by +200pt, up by +50pt -> pet follows seamlessly!
        sm.updateOrcaFrame(CGRect(x: 300, y: 150, width: 1280, height: 800))
        let movedBot = try #require(sm.bots["buddy"])
        #expect(abs(movedBot.anchoredX - 1400.0) <= 1.0)
        #expect(abs(movedBot.anchoredY - 310.0) <= 1.0)

        // Start drag and cancel via Esc -> snaps back without persisting dragged coordinates
        sm.beginDrag(botId: "buddy", screenCenterX: 1400, screenBottomY: 310, now: 12.0)
        sm.updateDrag(botId: "buddy", screenCenterX: 700, screenBottomY: 600)
        sm.cancelDrag(botId: "buddy", now: 12.2)
        let afterCancel = try #require(sm.bots["buddy"])
        #expect(!afterCancel.isDragging)
        #expect(abs(afterCancel.anchoredX - 1400.0) <= 1.0)
        #expect(abs(afterCancel.anchoredY - 310.0) <= 1.0)
    }

    // MARK: - TTS Audio-Visual Sync & State Machine Regression Fixes

    @Test("Fixed-duration bubbles honor full durationSec, multi-chunk TTS uses chunk_index, and waiting reminder survives clicks")
    func testTTSSyncMultiChunkAndWaitingProtection() throws {
        var cfg = StageConfig.default
        cfg.languageOverride = .zh
        cfg.bubbleDurationSec = 7.0
        cfg.showDiscoveredBots = false

        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 60_000.0

        // 1) Demo non-playing bubble MUST stay visible past 3.5s (regression test for 1.9s flash bug)
        sm.simulateDemo(now: t0)
        sm.tick(dt: 0.1, now: t0 + 4.5)
        let demoBubblesAlive = sm.bots.values.filter { $0.bubble != nil }.count
        #expect(demoBubblesAlive >= 2, "Demo bubbles must not vanish at 1.9s-2.5s")

        // 2) Multi-chunk long TTS with chunk_index 0, 1, 2 produces distinct dedupKeys and honors duration_s
        sm.clearAll(now: t0 + 20.0)
        sm.handleAgentStatus(bot: "narrator", state: .working, now: t0 + 20.0)
        for step in 1...40 {
            sm.tick(dt: 0.1, now: t0 + 20.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["narrator"]?.phase == .working)
        let chunk0 = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "narrator", text: "第一段语音。", source: "mcp:narrator", groupId: "grp-long", chunkIndex: 0, at: t0 + 25.0, audioStartedAt: t0 + 25.0, durationS: 18.0)
        )
        sm.handleTTSStatus(chunk0, now: t0 + 25.0)
        #expect(sm.bots["narrator"]?.bubble?.text == "第一段语音。")
        // Still alive at +16s because duration_s=18 allows hard TTL = 22s!
        sm.handleTTSStatus(chunk0, now: t0 + 41.0)
        sm.tick(dt: 0.1, now: t0 + 41.0)
        #expect(sm.bots["narrator"]?.bubble?.text == "第一段语音。")

        // Chunk 1 with same groupId is NOT swallowed by chunk 0's dedupKey
        let chunk1 = TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "narrator", text: "第二段语音。", source: "mcp:narrator", groupId: "grp-long", chunkIndex: 1, at: t0 + 43.0, audioStartedAt: t0 + 43.0, durationS: 6.0)
        )
        sm.handleTTSStatus(chunk1, now: t0 + 43.0)
        #expect(sm.bots["narrator"]?.bubble?.text == "第二段语音。")

        // 3) Waiting reminder bubble survives pet click and dims softly after 20s (restores on hover)
        sm.handleAgentStatus(bot: "narrator", state: .waiting, message: "请确认部署计划。", now: t0 + 50.0)
        #expect(sm.bots["narrator"]?.bubble?.kind == .waiting)
        _ = sm.handlePetClicked(botId: "narrator", now: t0 + 51.0)
        #expect(sm.bots["narrator"]?.bubble?.source == "pet-click")
        sm.tick(dt: 0.1, now: t0 + 56.0) // Click bubble expires -> waiting reminder restored!
        #expect(sm.bots["narrator"]?.bubble?.kind == .waiting)
        #expect(sm.bots["narrator"]?.bubble?.text == "请确认部署计划。")

        // After 25s waiting dims to 0.55; hover restores to 1.0
        sm.tick(dt: 0.1, now: t0 + 82.0)
        #expect((sm.bots["narrator"]?.bubble?.alpha ?? 1.0) < 0.7)
        sm.setHovered(botId: "narrator", hovering: true, now: t0 + 82.5)
        sm.tick(dt: 0.1, now: t0 + 82.6)
        #expect((sm.bots["narrator"]?.bubble?.alpha ?? 0.0) == 1.0)
    }

    @Test("Engaged timeout never evicts working bots, idle dutyBot yields to working, click rescues leaving, and ProceduralPetGenerator renders distinct headgears")
    func testStateMachineEdgeFixesAndProceduralHeadgear() throws {
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        cfg.appearanceScope = .engaged
        cfg.engagedWindowSec = 600.0
        cfg.maxConcurrentPets = 1
        cfg.dutyBot = "duty-bot"

        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 70_000.0
        #expect(sm.bots["duty-bot"] != nil)

        // Active working bot evicts idle dutyBot even when maxConcurrentPets == 1
        sm.handleWorkspaceChanged(bot: "busy-bot", now: t0)
        sm.handleAgentStatus(bot: "busy-bot", state: .working, now: t0 + 1.0)
        #expect(sm.bots["busy-bot"] != nil)
        #expect(sm.bots["duty-bot"]?.phase == .leaving)

        // Advance past 10-minute engaged window while busy-bot is still working -> MUST NOT be evicted!
        sm.handleWorkspaceChanged(bot: "other-bot", now: t0 + 5.0)
        sm.tick(dt: 0.1, now: t0 + 700.0)
        #expect(sm.bots["busy-bot"]?.phase != .leaving, "Working bot must not be evicted by 10m engaged timeout")

        // Clicking a leaving pet rescues it with a visible click bubble
        sm.handleAgentStatus(bot: "busy-bot", state: .idle, now: t0 + 705.0)
        #expect(sm.bots["busy-bot"]?.phase == .leaving)
        let clickRes = sm.handlePetClicked(botId: "busy-bot", now: t0 + 705.2)
        #expect(clickRes != nil)
        #expect(sm.bots["busy-bot"]?.phase != .leaving)
        #expect(sm.bots["busy-bot"]?.bubble?.source == "pet-click")

        // clearAllBubbles clears bubbles without removing active pets
        sm.clearAllBubbles(now: t0 + 705.5)
        #expect(sm.bots["busy-bot"] != nil)
        #expect(sm.bots["busy-bot"]?.bubble == nil)

        // ProceduralPetGenerator derives multiple distinct headgears and renders clean images
        let styles = Set(["atlas", "nova", "echo", "pixel", "sage", "spark", "mint", "luna"].map {
            ProceduralHeadgearStyle.style(for: $0)
        })
        #expect(styles.count >= 3)
        let pack = ProceduralPetGenerator.generatePack(for: BotProfile(id: "atlas", displayName: "Atlas"))
        #expect(pack.frame(for: .waving, index: 0) != nil)
        #expect(pack.frame(for: .review, index: 0) != nil)
    }

    @Test("hostMode parses aliases, defaults to hosts, and customHostApps is forbidden over HTTP POST /config")
    func testHostModeAndCustomHostAppsSecurity() {
        #expect(StageConfig.default.hostMode == .hosts)
        #expect(HostMode(fuzzy: "multi-host") == .hosts)
        #expect(HostMode(fuzzy: "auto") == .hosts)
        #expect(HostMode(fuzzy: "orca") == .orca)
        #expect(HostMode(fuzzy: "orca-only") == .orca)
        #expect(HostMode(fuzzy: "desktop") == .standalone)
        #expect(HostMode(fuzzy: "standalone") == .standalone)
        #expect(HostMode(fuzzy: "bogus") == nil)

        // Local file config allows customHostApps and host_mode alias
        let localPatch = StageConfigPatch.fromJSONObject([
            "host_mode": "desktop",
            "custom_host_apps": ["com.example.agent", "  My Agent  ", "COM.EXAMPLE.AGENT"]
        ])
        let localCfg = localPatch.apply(to: .default)
        #expect(localCfg.hostMode == .standalone)
        #expect(localCfg.customHostApps == ["com.example.agent", "My Agent"])

        let json = localCfg.jsonObject(sanitized: true)
        #expect(json["hostMode"] as? String == "standalone")
        #expect(json["host_mode"] as? String == "standalone")

        // HTTP POST /config accepts hostMode but MUST reject customHostApps / custom_host_apps
        let httpAllowed = StageConfigPatch.fromHTTPJSONObject(["hostMode": "orca"], allowedPackIds: [])
        #expect(!httpAllowed.hasRejections)
        #expect(httpAllowed.patch.apply(to: localCfg).hostMode == .orca)

        let httpRejected = StageConfigPatch.fromHTTPJSONObject(
            ["customHostApps": ["com.evil.app"], "custom_host_apps": ["Evil"]],
            allowedPackIds: []
        )
        #expect(httpRejected.hasRejections)
        #expect(httpRejected.rejectedFields.contains("customHostApps"))
        #expect(httpRejected.rejectedFields.contains("custom_host_apps"))
        #expect(httpRejected.patch.apply(to: localCfg).customHostApps == ["com.example.agent", "My Agent"])
    }

    @Test("Multi-host window tracker matches verified desktop agents, custom hosts, orca-only, and standalone visibleFrame")
    func testMultiHostTrackingAndStandaloneDocking() {
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.stablyai.orca", appName: "Orca")?.id == "orca")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.openai.codex", appName: "ChatGPT")?.id == "codex")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.anthropic.claudefordesktop", appName: "Claude")?.id == "claude")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.deepseek.dsh", appName: "DeepSeek Harness")?.id == "deepseek-harness")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.apple.Safari", appName: "Safari") == nil)
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.example.myagent", appName: "My Agent", customHostApps: ["com.example.myagent"])?.id == "com-example-myagent")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.openai.codex", appName: "ChatGPT", hostMode: .orca) == nil)

        let hosts = [
            RunningHostApp(pid: 100, bundleId: "com.stablyai.orca", appName: "Orca", hostId: "orca", displayName: "Orca"),
            RunningHostApp(pid: 200, bundleId: "com.openai.codex", appName: "ChatGPT", hostId: "codex", displayName: "Codex"),
            RunningHostApp(pid: 300, bundleId: "com.deepseek.dsh", appName: "DeepSeek Harness", hostId: "deepseek-harness", displayName: "DeepSeek Harness")
        ]
        let windows = [
            CGWindowSnapshot(ownerName: "ChatGPT", ownerPID: 200, layer: 0, alpha: 1.0, cgBounds: CGRect(x: 100, y: 80, width: 1200, height: 780), ownerBundleId: "com.openai.codex"),
            CGWindowSnapshot(ownerName: "Orca", ownerPID: 100, layer: 0, alpha: 1.0, cgBounds: CGRect(x: 40, y: 40, width: 1320, height: 820), ownerBundleId: "com.stablyai.orca")
        ]

        // hosts mode follows Codex when Codex is frontmost
        let codexDecision = WindowTrackerCore.evaluateHost(
            windows: windows,
            hostMode: .hosts,
            matchedHosts: hosts,
            frontmostPID: 200,
            ownPID: 999,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: CGRect(x: 0, y: 44, width: 1440, height: 832)
        )
        #expect(codexDecision.visible == true)
        #expect(codexDecision.orcaFrontmost == false)
        #expect(codexDecision.activeHost == "codex")
        #expect(codexDecision.activeHostName == "Codex")

        // unrelated browser hides stage in hosts mode
        let safariDecision = WindowTrackerCore.evaluateHost(
            windows: windows,
            hostMode: .hosts,
            matchedHosts: hosts,
            frontmostPID: 777,
            ownPID: 999,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: CGRect(x: 0, y: 44, width: 1440, height: 832)
        )
        #expect(safariDecision.visible == false)
        #expect(safariDecision.activeHost == nil)

        // orca mode ignores Codex even when Codex is frontmost
        let orcaOnlyDecision = WindowTrackerCore.evaluateHost(
            windows: windows,
            hostMode: .orca,
            matchedHosts: [hosts[0]],
            frontmostPID: 200,
            ownPID: 999,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: CGRect(x: 0, y: 44, width: 1440, height: 832)
        )
        #expect(orcaOnlyDecision.visible == false)
        #expect(orcaOnlyDecision.reason == "orca_not_frontmost")

        // standalone mode docks to screen visibleFrame (respecting macOS Dock inset y=44)
        let visibleFrame = CGRect(x: 0, y: 44, width: 1440, height: 832)
        let standaloneActive = WindowTrackerCore.evaluateHost(
            windows: [],
            hostMode: .standalone,
            matchedHosts: [],
            frontmostPID: 777,
            ownPID: 999,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: visibleFrame
        )
        #expect(standaloneActive.visible == true)
        #expect(standaloneActive.activeHost == "standalone")
        #expect(standaloneActive.orcaAppKitFrame == visibleFrame)
        #expect(standaloneActive.stageAppKitFrame?.minY == visibleFrame.minY + WindowTrackerCore.defaultBottomInset)

        // standalone sleeps when idle
        let standaloneIdle = WindowTrackerCore.evaluateHost(
            windows: [],
            hostMode: .standalone,
            matchedHosts: [],
            frontmostPID: 777,
            ownPID: 999,
            enabled: true,
            hasActiveBots: false,
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: visibleFrame
        )
        #expect(standaloneIdle.visible == false)
        #expect(standaloneIdle.reason == "stage_idle")
    }

    @Test("External working/waiting bots survive Orca 10s sync, refresh TTL via heartbeat, and expire after 20m watchdog")
    func testExternalEventIsolationAndTTL() {
        var cfg = StageConfig.default
        cfg.hostMode = .standalone
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 80_000.0

        sm.handleAgentStatus(bot: "orca-bot", state: .working, origin: .orca, sourceLabel: "orca", now: t0)
        sm.handleAgentStatus(bot: "codex-ext", displayName: "Codex", state: .working, origin: .external, sourceLabel: "codex", now: t0)
        sm.handleAgentStatus(bot: "claude-ext", displayName: "Claude", state: .waiting, message: "Approve tool", origin: .external, sourceLabel: "claude-code", now: t0)
        #expect(sm.bots["orca-bot"]?.origin == .orca)
        #expect(sm.bots["codex-ext"]?.origin == .external)
        #expect(sm.bots["claude-ext"]?.origin == .external)

        // Simulate Orca 10s sync reporting empty bots list
        sm.handleSync(entries: [], now: t0 + 12.0)
        #expect(sm.bots["orca-bot"]?.phase == .leaving, "Orca sync must clean up stale Orca-origin bots")
        #expect(sm.bots["codex-ext"]?.phase != .leaving, "Orca sync must NEVER kick external working bots")
        #expect(sm.bots["claude-ext"]?.phase != .leaving, "Orca sync must NEVER kick external waiting bots")

        // Also Orca idle must not clobber active external bot
        sm.handleAgentStatus(bot: "codex-ext", state: .idle, origin: .orca, sourceLabel: "orca", now: t0 + 14.0)
        #expect(sm.bots["codex-ext"]?.phase != .leaving)

        // Heartbeat bubble refreshes external TTL
        _ = sm.handleExternalBubble(bot: "codex-ext", text: "Still running", source: "codex", origin: .external, now: t0 + 1000.0)
        sm.tick(dt: 0.1, now: t0 + 1250.0)
        #expect(sm.bots["codex-ext"]?.phase != .leaving, "Refreshed external bot must stay alive past initial 20m")
        #expect(sm.bots["claude-ext"]?.phase == .leaving, "Unrefreshed external bot must expire after 20m watchdog TTL")

        // Explicit external done transitions immediately (even when entering directly without prior working)
        sm.handleAgentStatus(bot: "codex-ext", state: .done, message: "Done", origin: .external, sourceLabel: "codex", now: t0 + 1255.0)
        #expect(sm.bots["codex-ext"]?.phase == .reviewing || sm.bots["codex-ext"]?.phase == .entering(next: .reviewing))

        sm.handleAgentStatus(bot: "codex-notify", state: .done, message: "Turn complete", origin: .external, sourceLabel: "codex", now: t0 + 1256.0)
        #expect(sm.bots["codex-notify"] != nil, "External done (e.g. Codex notify) may summon directly")
    }

    @Test("Orca appearanceScope never blocks external POST /event or /bubble in standalone or non-Orca host modes")
    func testAppearanceScopeCrossHostGuard() {
        var cfg = StageConfig.default
        cfg.appearanceScope = .focused
        cfg.hostMode = .hosts
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 90_000.0

        sm.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0)

        // While activeHost is Orca, Orca-origin unengaged bot is still filtered
        sm.updateActiveHost("orca")
        sm.handleAgentStatus(bot: "beta", state: .working, origin: .orca, sourceLabel: "orca", now: t0 + 1.0)
        #expect(sm.bots["beta"] == nil)

        // Switch activeHost to Codex: external event & bubble MUST NOT be dropped by Orca focused scope
        sm.updateActiveHost("codex")
        sm.handleAgentStatus(bot: "codex", state: .working, origin: .external, sourceLabel: "codex", now: t0 + 2.0)
        #expect(sm.bots["codex"] != nil)
        _ = sm.handleExternalBubble(bot: "claude-code", text: "Need input", source: "claude-code", origin: .external, summonIfAbsent: true, now: t0 + 3.0)
        #expect(sm.bots["claude-code"] != nil)

        // Standalone mode also bypasses Orca focused scope for external events & bubbles
        var standaloneCfg = cfg
        standaloneCfg.hostMode = .standalone
        let smStandalone = StageStateMachine(config: standaloneCfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        smStandalone.handleWorkspaceChanged(bot: "alpha", displayName: "Alpha", now: t0)
        smStandalone.updateActiveHost("standalone")
        smStandalone.handleAgentStatus(bot: "deepseek-harness", state: .working, origin: .external, sourceLabel: "deepseek-harness", now: t0 + 4.0)
        #expect(smStandalone.bots["deepseek-harness"] != nil)
    }
}
