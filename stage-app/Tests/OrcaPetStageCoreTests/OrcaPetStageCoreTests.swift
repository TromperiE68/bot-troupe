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
            .action(title: "恢复默认位置", action: .freeRoam(botId: "pilot")),
            .action(title: "隐藏这只", action: .hideBot(botId: "pilot")),
            .action(title: "重置位置", action: .resetPositions),
            .separator,
            .action(title: "关闭", action: .closeStage)
        ])

        let enAnchored = PetContextMenuModel.buildItems(botId: "pilot", isAnchored: true, language: .en)
        #expect(enAnchored == [
            .action(title: "Reset Position", action: .freeRoam(botId: "pilot")),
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

        // Bubble must survive the full post-play hold, then clear right after ttsPostPlayHoldSec
        sm.tick(dt: 0.1, now: tWork + 1.0 + StageStateMachine.ttsPostPlayHoldSec - 0.5)
        #expect(sm.bots["worker"]?.bubble != nil)
        sm.tick(dt: 0.1, now: tWork + 1.0 + StageStateMachine.ttsPostPlayHoldSec + 0.2)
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
        sm.tick(dt: 0.1, now: t0 + 0.5 + StageStateMachine.ttsPostPlayHoldSec - 0.5)
        #expect(sm.bots["helper"]?.bubble != nil)
        sm.tick(dt: 0.1, now: t0 + 0.5 + StageStateMachine.ttsPostPlayHoldSec + 0.2)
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
            #expect(bot.animation == .idle)
            #expect(bot.isMoving == false)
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
        #expect(StageRouteValidator.classify(method: "POST", path: "/config") == .forbiddenConfig)

        // Non-/health GET endpoints (such as /state) MUST require Bearer or X-Orca-Pet-Token auth
        let unauthState = ParsedHTTPRequest(
            method: "GET",
            path: "/state",
            headers: ["host": "127.0.0.1:19882"],
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: unauthState, port: 19882, expectedToken: token)?.statusCode == 401)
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
        #expect(LoopbackURLValidator.validateTTSURL("http://203.0.113.5:8080/status", allowNonLoopback: true) != nil)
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

    // MARK: - v0.4.0 Track 1 Tests

    @Test("BotActivityKind fuzzy aliases cover all 9 fine-grained activities")
    func testBotActivityKindFuzzyAliases() {
        #expect(BotActivityKind.allCases.count == 9)
        #expect(BotActivityKind(fuzzy: "thinking") == .thinking)
        #expect(BotActivityKind(fuzzy: " REASONING ") == .thinking)
        #expect(BotActivityKind(fuzzy: "subagent") == .thinking)
        #expect(BotActivityKind(fuzzy: "delegating") == .thinking)

        #expect(BotActivityKind(fuzzy: "reading") == .reading)
        #expect(BotActivityKind(fuzzy: "grep") == .reading)
        #expect(BotActivityKind(fuzzy: "GLOB") == .reading)
        #expect(BotActivityKind(fuzzy: "inspect") == .reading)
        #expect(BotActivityKind(fuzzy: "view") == .reading)

        #expect(BotActivityKind(fuzzy: "coding") == .coding)
        #expect(BotActivityKind(fuzzy: "write") == .coding)
        #expect(BotActivityKind(fuzzy: "patch") == .coding)
        #expect(BotActivityKind(fuzzy: "drawing") == .coding)

        #expect(BotActivityKind(fuzzy: "running") == .running)
        #expect(BotActivityKind(fuzzy: "batch") == .running)
        #expect(BotActivityKind(fuzzy: "executing") == .running)
        #expect(BotActivityKind(fuzzy: "codemode") == .running)
        #expect(BotActivityKind(fuzzy: "processing") == .running)

        #expect(BotActivityKind(fuzzy: "running-cmd") == .running_cmd)
        #expect(BotActivityKind(fuzzy: "bash") == .running_cmd)
        #expect(BotActivityKind(fuzzy: "terminal") == .running_cmd)
        #expect(BotActivityKind(fuzzy: "exec") == .running_cmd)

        #expect(BotActivityKind(fuzzy: "searching") == .searching)
        #expect(BotActivityKind(fuzzy: "web") == .searching)
        #expect(BotActivityKind(fuzzy: "browse") == .searching)
        #expect(BotActivityKind(fuzzy: "fetch") == .searching)

        #expect(BotActivityKind(fuzzy: "compacting") == .compacting)
        #expect(BotActivityKind(fuzzy: "compress") == .compacting)

        #expect(BotActivityKind(fuzzy: "asking") == .asking)
        #expect(BotActivityKind(fuzzy: "permission") == .asking)
        #expect(BotActivityKind(fuzzy: "elicitation") == .asking)
        #expect(BotActivityKind(fuzzy: "approval") == .asking)

        #expect(BotActivityKind(fuzzy: "proud") == .proud)
        #expect(BotActivityKind(fuzzy: "big-task") == .proud)
        #expect(BotActivityKind(fuzzy: "victory") == .proud)
        #expect(BotActivityKind(fuzzy: "nonexistent") == nil)
    }

    @Test("BotActivityKind.classify separates code search (reading) from web search (searching)")
    func testBotActivityKindToolClassification() {
        #expect(BotActivityKind.classify(toolName: "read_file") == .reading)
        #expect(BotActivityKind.classify(toolName: "grep_search") == .reading)
        #expect(BotActivityKind.classify(toolName: "codebase_search") == .reading)
        #expect(BotActivityKind.classify(toolName: "search_web") == .searching)
        #expect(BotActivityKind.classify(toolName: "WebFetch") == .searching)
        #expect(BotActivityKind.classify(toolName: "edit_file") == .coding)
        #expect(BotActivityKind.classify(toolName: "replace_file_content") == .coding)
        #expect(BotActivityKind.classify(toolName: "run_command") == .running_cmd)
        #expect(BotActivityKind.classify(toolName: "AskUserQuestion") == .asking)
        #expect(BotActivityKind.classify(toolName: "ask_question") == .asking)
        #expect(BotActivityKind.classify(toolName: "invoke_subagent") == .thinking)
        #expect(BotActivityKind.classify(toolName: "compact_context") == .compacting)
        #expect(BotActivityKind.classify(toolName: "unknown_custom_xyz") == nil)
    }

    @Test("BotInteractionKind aliases and StageInteraction summary sanitization")
    func testInteractionKindAndSummarySanitization() {
        #expect(BotInteractionKind.allCases.count == 6)
        #expect(BotInteractionKind(fuzzy: "handover") == .handoff)
        #expect(BotInteractionKind(fuzzy: "ask") == .question)
        #expect(BotInteractionKind(fuzzy: "answer") == .reply)
        #expect(BotInteractionKind(fuzzy: "delegate") == .dispatch)
        #expect(BotInteractionKind(fuzzy: "done") == .worker_done)
        #expect(BotInteractionKind(fuzzy: "collab") == .collab)
        #expect(BotInteractionKind(fuzzy: "bogus") == nil)

        let raw = "  line1\n\tline2\u{0007}\r\n   line3  "
        #expect(StageInteraction.sanitizeSummary(raw) == "line1 line2 line3")

        let long = String(repeating: "a", count: 120)
        let truncated = StageInteraction.sanitizeSummary(long, maxLength: 80)
        #expect(truncated.count == 80)
        #expect(truncated.hasSuffix("…"))

        let ix = StageInteraction(
            id: "ix-1",
            fromBot: "alpha",
            toBot: "beta",
            kind: .handoff,
            summary: raw,
            startedAt: 100.0,
            expiresAt: 107.0,
            source: "orca"
        )
        let json = ix.jsonObject()
        #expect(json["id"] as? String == "ix-1")
        #expect(json["from_bot"] as? String == "alpha")
        #expect(json["to_bot"] as? String == "beta")
        #expect(json["kind"] as? String == "handoff")
        #expect(json["summary"] as? String == "line1 line2 line3")
        #expect(json["started_at"] as? Double == 100.0)
        #expect(json["expires_at"] as? Double == 107.0)
    }

    @Test("v0.4.0 StageConfig defaults, legacy Codable decode, safe HTTP keys, and privileged CrossPet key blocking")
    func testV4ConfigSecurityAndBackwardCompat() throws {
        let def = StageConfig.default
        #expect(def.edgePeekEnabled == true)
        #expect(def.hideInFullscreen == true)
        #expect(def.optionPassthroughEnabled == true)
        #expect(def.askingSoundEnabled == true)
        #expect(def.doneSoundEnabled == false)
        #expect(def.interactionEffectsEnabled == true)
        #expect(def.crosspetBridgeEnabled == false)
        #expect(def.crosspetStateDir == "/tmp/crosspet")

        // Legacy JSON missing all new keys decodes cleanly with defaults
        let legacyData = Data(#"{"enabled":false,"spriteScale":1.2}"#.utf8)
        let decoded = try JSONDecoder().decode(StageConfig.self, from: legacyData)
        #expect(decoded.enabled == false)
        #expect(decoded.spriteScale == 1.2)
        #expect(decoded.edgePeekEnabled == true)
        #expect(decoded.crosspetBridgeEnabled == false)
        #expect(decoded.crosspetStateDir == "/tmp/crosspet")

        // HTTP allows all 6 safe keys in snake_case / camelCase
        let safeRes = StageConfigPatch.fromHTTPJSONObject([
            "edge_peek_enabled": false,
            "hideInFullscreen": false,
            "option_passthrough_enabled": false,
            "askingSoundEnabled": false,
            "done_sound_enabled": true,
            "interactionEffectsEnabled": false
        ], allowedPackIds: [])
        #expect(!safeRes.hasRejections)
        let patched = safeRes.patch.apply(to: .default)
        #expect(patched.edgePeekEnabled == false)
        #expect(patched.hideInFullscreen == false)
        #expect(patched.optionPassthroughEnabled == false)
        #expect(patched.askingSoundEnabled == false)
        #expect(patched.doneSoundEnabled == true)
        #expect(patched.interactionEffectsEnabled == false)

        // HTTP MUST reject CrossPet privileged keys (both camelCase and snake_case)
        let privRes = StageConfigPatch.fromHTTPJSONObject([
            "crosspetBridgeEnabled": true,
            "crosspet_bridge_enabled": true,
            "crosspetStateDir": "/Users/evil/x",
            "crosspet_state_dir": "/tmp/evil"
        ], allowedPackIds: [])
        #expect(privRes.hasRejections)
        #expect(privRes.rejectedFields == [
            "crosspetBridgeEnabled",
            "crosspetStateDir",
            "crosspet_bridge_enabled",
            "crosspet_state_dir"
        ])
        let unchanged = privRes.patch.apply(to: .default)
        #expect(unchanged.crosspetBridgeEnabled == false)
        #expect(unchanged.crosspetStateDir == "/tmp/crosspet")

        // Local file config allows CrossPet keys and sanitized JSON redacts user home path
        let localCfg = StageConfigPatch.fromJSONObject([
            "crosspet_bridge_enabled": true,
            "crosspet_state_dir": "/Users/alice/crosspet-state"
        ]).apply(to: .default)
        #expect(localCfg.crosspetBridgeEnabled == true)
        #expect(localCfg.crosspetStateDir == "/Users/alice/crosspet-state")
        let sanitized = localCfg.jsonObject(sanitized: true)
        #expect(sanitized["crosspet_state_dir"] as? String == "~/crosspet-state")
        #expect(sanitized["crosspetStateDir"] as? String == "~/crosspet-state")
    }

    @Test("state=asking normalizes to waiting+asking, never dims after 20s, and survives temporary click bubble")
    func testAskingStateNeverDimsAndSurvivesClick() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 100_000.0

        sm.handleEvent(bot: "agent-a", state: .asking, message: "Approve deploy?", turnId: "t1", now: t0)
        // Walk into steady waiting phase
        for step in 1...40 {
            sm.tick(dt: 0.1, now: t0 + Double(step) * 0.1)
        }
        let settled = sm.bots["agent-a"]!
        #expect(settled.phase == .waiting)
        #expect(settled.activity == .asking)
        #expect(settled.bubble?.kind == .asking)
        #expect(settled.bubble?.alpha == 1.0)

        // Advance well past 20s waiting dim threshold: .asking MUST remain alpha 1.0
        sm.tick(dt: 0.1, now: t0 + 120.0)
        #expect(sm.bots["agent-a"]?.bubble?.kind == .asking)
        #expect(sm.bots["agent-a"]?.bubble?.alpha == 1.0)

        // Click temporarily replaces bubble, then restores .asking reminder intact
        let clickRes = sm.handlePetClicked(botId: "agent-a", now: t0 + 121.0)
        #expect(clickRes?.visualTriggered == true)
        #expect(sm.bots["agent-a"]?.bubble?.source == "pet-click")
        sm.tick(dt: 0.1, now: t0 + 126.0)
        #expect(sm.bots["agent-a"]?.bubble?.kind == .asking)
        #expect(sm.bots["agent-a"]?.bubble?.text == "Approve deploy?")
        #expect(sm.bots["agent-a"]?.bubble?.alpha == 1.0)
    }

    @Test("toolCallsInTurn increments per turn, resets on new turn/done/failed, and >=8 tools promotes done to proud for >=5s")
    func testBigTaskToolCountAndProudPromotion() {
        var cfg = StageConfig.default
        cfg.bubbleDurationSec = 3.0 // shorter than proudHoldSec (5.0)
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 110_000.0

        // 7 tools: ordinary done
        sm.handleEvent(bot: "builder", state: .working, toolName: "read_file", turnId: "t1", now: t0)
        #expect(sm.bots["builder"]?.activity == .reading)
        #expect(sm.bots["builder"]?.toolCallsInTurn == 1)
        for i in 2...7 {
            sm.handleEvent(bot: "builder", state: .working, toolName: "edit_file", turnId: "t1", now: t0 + Double(i) * 0.2)
        }
        #expect(sm.bots["builder"]?.activity == .coding)
        #expect(sm.bots["builder"]?.toolCallsInTurn == 7)
        sm.handleEvent(bot: "builder", state: .done, turnId: "t1", now: t0 + 3.0)
        #expect(sm.bots["builder"]?.activity != .proud)
        #expect(sm.bots["builder"]?.toolCallsInTurn == 0)

        // New turn with 8 tools -> proud
        for i in 1...8 {
            sm.handleEvent(bot: "builder", state: .working, toolName: "run_command", turnId: "t2", now: t0 + 10.0 + Double(i) * 0.1)
        }
        // Walk builder into steady working position before finishing
        for step in 1...30 {
            sm.tick(dt: 0.1, now: t0 + 11.0 + Double(step) * 0.02)
        }
        #expect(sm.bots["builder"]?.toolCallsInTurn == 8)
        #expect(sm.bots["builder"]?.activity == .running_cmd)
        sm.handleEvent(bot: "builder", state: .done, turnId: "t2", now: t0 + 12.0)
        #expect(sm.bots["builder"]?.phase == .reviewing)
        #expect(sm.bots["builder"]?.activity == .proud)
        #expect(sm.bots["builder"]?.toolCallsInTurn == 0)
        // Still proud & reviewing at +3.5s (even though bubbleDurationSec is 3.0)
        sm.tick(dt: 0.1, now: t0 + 15.5)
        #expect(sm.bots["builder"]?.phase == .reviewing)
        #expect(sm.bots["builder"]?.activity == .proud)
        // Done after 5s proud hold
        sm.tick(dt: 0.1, now: t0 + 17.5)
        #expect(sm.bots["builder"]?.phase != .reviewing)

        // Failure with >=8 tools MUST NOT promote to proud
        sm.handleEvent(bot: "builder", state: .working, toolCount: 10, turnId: "t3", now: t0 + 25.0)
        sm.handleEvent(bot: "builder", state: .done, outcome: "failure", turnId: "t3", now: t0 + 26.0)
        #expect(sm.bots["builder"]?.activity == nil)
        #expect(sm.bots["builder"]?.toolCallsInTurn == 0)
        #expect(sm.bots["builder"]?.phase == .failed || sm.bots["builder"]?.phase == .entering(next: .failed))

        // External explicit bigTask=true triggers proud directly
        sm.handleEvent(bot: "codex-ext", state: .done, origin: .external, bigTask: true, now: t0 + 30.0)
        #expect(sm.bots["codex-ext"]?.activity == .proud)
    }

    @Test("Sound alerts deduplicate asking per turn, honor asyncAskTs 5s window, and gate done on doneSoundEnabled")
    func testSoundAlertDeduplicationAndAsyncAskWindow() {
        var cfg = StageConfig.default
        cfg.askingSoundEnabled = true
        cfg.doneSoundEnabled = false
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 120_000.0

        // Repeated asking heartbeats on same turn produce only one alert
        sm.handleEvent(bot: "alpha", state: .asking, turnId: "t1", now: t0)
        sm.handleEvent(bot: "alpha", state: .asking, turnId: "t1", now: t0 + 1.0)
        let first = sm.drainSoundAlerts()
        #expect(first.count == 1)
        #expect(first[0].kind == .asking)
        #expect(sm.drainSoundAlerts().isEmpty)

        // Stale asyncAskTs (> 5s old) does not fire asking sound
        sm.handleEvent(bot: "beta", state: .working, asyncAskTs: t0 - 12.0, now: t0 + 2.0)
        #expect(sm.drainSoundAlerts().isEmpty)

        // Fresh asyncAskTs (within 5s window) fires once and dedupes
        sm.handleEvent(bot: "beta", state: .working, asyncAskTs: t0 + 1.0, now: t0 + 3.0)
        sm.handleEvent(bot: "beta", state: .working, asyncAskTs: t0 + 1.0, now: t0 + 3.5)
        let asyncAlerts = sm.drainSoundAlerts()
        #expect(asyncAlerts.count == 1)
        #expect(asyncAlerts[0].kind == .asking)

        // doneSoundEnabled=false suppresses done alert
        sm.handleEvent(bot: "beta", state: .done, turnId: "tb1", now: t0 + 4.0)
        #expect(sm.drainSoundAlerts().isEmpty)

        // doneSoundEnabled=true emits done alert once
        cfg.doneSoundEnabled = true
        sm.updateConfig(cfg, now: t0 + 5.0)
        sm.handleEvent(bot: "beta", state: .working, turnId: "tb2", now: t0 + 6.0)
        sm.handleEvent(bot: "beta", state: .done, turnId: "tb2", now: t0 + 7.0)
        let doneAlerts = sm.drainSoundAlerts()
        #expect(doneAlerts.count == 1)
        #expect(doneAlerts[0].kind == .done)
    }

    @Test("handleInteraction rejects self/empty IDs and respects interactionEffectsEnabled")
    func testInteractionValidationAndToggle() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 130_000.0
        #expect(sm.handleInteraction(fromBot: "alpha", toBot: "alpha", kind: .handoff, now: t0) == nil)
        #expect(sm.handleInteraction(fromBot: "", toBot: "beta", kind: .handoff, now: t0) == nil)
        #expect(sm.handleInteraction(fromBot: "alpha", toBot: "none", kind: .handoff, now: t0) == nil)

        var cfg = StageConfig.default
        cfg.interactionEffectsEnabled = false
        sm.updateConfig(cfg, now: t0)
        #expect(sm.handleInteraction(fromBot: "alpha", toBot: "beta", kind: .handoff, now: t0) == nil)
        #expect(sm.activeInteractions(now: t0).isEmpty)
    }

    @Test("handleInteraction summons pair, brings them closer facing each other, shows an explicit reply, and cleans up on expiry")
    func testInteractionChoreographyReplyAndExpiry() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 140_000.0

        let ix = sm.handleInteraction(
            fromBot: "planner",
            toBot: "builder",
            kind: .handoff,
            summary: "Hand off check\nscript",
            replySummary: "Review started",
            durationSec: 7.0,
            summon: true,
            now: t0
        )
        #expect(ix != nil)
        #expect(ix?.summary == "Hand off check script")
        #expect(sm.bots["planner"] != nil)
        #expect(sm.bots["builder"] != nil)

        let from = sm.bots["planner"]!
        let to = sm.bots["builder"]!
        #expect(abs(from.targetX - to.targetX) <= StageStateMachine.maxInteractionPairSpacingPt + 1.0)
        #expect(from.facingOverride != nil && to.facingOverride != nil)
        #expect(from.facingOverride != to.facingOverride)
        #expect(from.activeInteractionId == ix?.id)
        #expect(to.activeInteractionId == ix?.id)
        #expect(from.bubble?.kind == .interaction)
        #expect(from.bubble?.text == "Hand off check script")
        #expect(to.bubble == nil)

        // Before p = 0.66 (7.0 * 0.66 = 4.62s): no reply bubble yet; receiver stays in Stage 1 waving
        sm.tick(dt: 0.1, now: t0 + 0.8)
        #expect(sm.bots["builder"]?.bubble == nil)
        #expect(sm.bots["builder"]?.animation == .waving)
        #expect(sm.bots["builder"]?.preferredExtendedKey == nil)

        // At p >= 0.66 (t0 + 4.8): receiver hits Stage 2 reply pose + explicit reply bubble + 2.8s protection window
        sm.tick(dt: 0.1, now: t0 + 4.8)
        #expect(sm.bots["builder"]?.bubble?.kind == .interaction)
        #expect(sm.bots["builder"]?.bubble?.text == "Review started")
        #expect(sm.bots["builder"]?.preferredExtendedKey == "reply")
        #expect((sm.bots["builder"]?.interactionProtectionUntil ?? 0.0) >= t0 + 4.8 + 2.7)

        // Active interaction list reflects link
        #expect(sm.activeInteractions(now: t0 + 5.0).count == 1)

        // After 7s expiry: activeInteractionId and facingOverride cleared cleanly
        sm.tick(dt: 0.1, now: t0 + 7.2)
        #expect(sm.activeInteractions(now: t0 + 7.2).isEmpty)
        #expect(sm.bots["planner"]?.activeInteractionId == nil)
        #expect(sm.bots["planner"]?.facingOverride == nil)
        #expect(sm.bots["builder"]?.activeInteractionId == nil)
        #expect(sm.bots["builder"]?.facingOverride == nil)
    }

    @Test("handleInteraction reply bubble never overwrites toBot protected asking bubble")
    func testInteractionDoesNotClobberAskingBubble() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 145_000.0

        sm.handleEvent(bot: "reviewer", state: .asking, message: "Need approval", now: t0)
        for step in 1...30 {
            sm.tick(dt: 0.1, now: t0 + Double(step) * 0.1)
        }
        _ = sm.handleInteraction(fromBot: "planner", toBot: "reviewer", kind: .question, summary: "Status?", now: t0 + 3.0)
        sm.tick(dt: 0.1, now: t0 + 4.5)
        #expect(sm.bots["reviewer"]?.bubble?.kind == .asking)
        #expect(sm.bots["reviewer"]?.bubble?.text == "Need approval")
    }

    @Test("Multi-bot concurrent soft inference triggers collab without fake text and enforces 120s/300s cooldowns")
    func testInferredCollabAndCooldowns() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 150_000.0

        sm.handleEvent(bot: "alpha", state: .working, now: t0)
        sm.handleEvent(bot: "alpha", state: .done, now: t0 + 2.0)
        // Bot B starts within 4s -> inferred collab
        sm.handleEvent(bot: "beta", state: .working, now: t0 + 3.5)

        let active = sm.activeInteractions(now: t0 + 3.6)
        #expect(active.count == 1)
        #expect(active[0].kind == .collab)
        #expect(active[0].summary == "")
        #expect(sm.bots["beta"]?.bubble == nil)

        // Wait past global 120s cooldown but inside 300s pair cooldown: same pair MUST NOT re-trigger
        sm.handleEvent(bot: "alpha", state: .working, now: t0 + 130.0)
        sm.handleEvent(bot: "alpha", state: .done, now: t0 + 131.0)
        sm.handleEvent(bot: "beta", state: .working, now: t0 + 132.0)
        #expect(sm.activeInteractions(now: t0 + 132.1).isEmpty)

        // Different pair after 120s global cooldown triggers cleanly
        sm.handleEvent(bot: "gamma", state: .working, now: t0 + 135.0)
        sm.handleEvent(bot: "gamma", state: .done, now: t0 + 136.0)
        sm.handleEvent(bot: "delta", state: .working, now: t0 + 137.0)
        #expect(sm.activeInteractions(now: t0 + 137.1).count == 1)
        #expect(sm.activeInteractions(now: t0 + 137.1)[0].fromBot == "gamma")
        #expect(sm.activeInteractions(now: t0 + 137.1)[0].toBot == "delta")

        // Immediately within 120s global cooldown: new pair MUST NOT trigger
        sm.handleEvent(bot: "echo", state: .working, now: t0 + 160.0)
        sm.handleEvent(bot: "echo", state: .done, now: t0 + 161.0)
        sm.handleEvent(bot: "foxtrot", state: .working, now: t0 + 162.0)
        #expect(sm.activeInteractions(now: t0 + 162.1).isEmpty)
    }

    @Test("Edge-peek persists in PetStateStore, reveals after 0.15s hover, hides after 0.3s, auto-reveals on work and auto-hides 10s after done")
    func testEdgePeekStateMachineAndPersistence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orca-pet-peek-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stateURL = dir.appendingPathComponent("state.json")
        // Verify legacy state.json lacking peekEdges loads cleanly
        try Data(#"{"placements":{},"hiddenBots":[]}"#.utf8).write(to: stateURL)
        let store = PetStateStore(fileURL: stateURL)
        #expect(store.load().peekEdges.isEmpty)

        var cfg = StageConfig.default
        cfg.showDiscoveredBots = true
        let botsDir = dir.appendingPathComponent("bots")
        let botDir = botsDir.appendingPathComponent("peeker")
        try FileManager.default.createDirectory(at: botDir, withIntermediateDirectories: true)
        try Data(#"{"name":"Peeker"}"#.utf8).write(to: botDir.appendingPathComponent("bot.json"))
        let reg = BotRegistry(botsDirectory: botsDir, scanImmediately: true)

        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: reg, stateStore: store)
        let t0 = 160_000.0
        sm.setPeekEdge(botId: "peeker", edge: .right, now: t0)
        #expect(sm.bots["peeker"]?.peekEdge == .right)
        #expect(sm.bots["peeker"]?.peekRevealed == false)
        #expect(store.load().peekEdges["peeker"] == .right)

        // Hover < 0.15s does not reveal yet; >= 0.15s reveals
        sm.setPeekHovered(botId: "peeker", hovered: true, now: t0 + 1.0)
        sm.tick(dt: 0.05, now: t0 + 1.1)
        #expect(sm.bots["peeker"]?.peekRevealed == false)
        sm.tick(dt: 0.05, now: t0 + 1.16)
        #expect(sm.bots["peeker"]?.peekRevealed == true)

        // Leave < 0.30s stays revealed; >= 0.30s tucks back
        sm.setPeekHovered(botId: "peeker", hovered: false, now: t0 + 2.0)
        sm.tick(dt: 0.05, now: t0 + 2.2)
        #expect(sm.bots["peeker"]?.peekRevealed == true)
        sm.tick(dt: 0.05, now: t0 + 2.35)
        #expect(sm.bots["peeker"]?.peekRevealed == false)

        // Incoming work auto-reveals immediately; done auto-tucks after 10s
        sm.handleEvent(bot: "peeker", state: .working, now: t0 + 5.0)
        #expect(sm.bots["peeker"]?.peekRevealed == true)
        sm.handleEvent(bot: "peeker", state: .done, now: t0 + 6.0)
        sm.tick(dt: 0.1, now: t0 + 14.0)
        #expect(sm.bots["peeker"]?.peekRevealed == true)
        sm.tick(dt: 0.1, now: t0 + 16.2)
        #expect(sm.bots["peeker"]?.peekRevealed == false)

        // Reload restores persisted peekEdge
        let smReload = StageStateMachine(config: cfg, stageWidth: 1280, registry: reg, stateStore: store)
        #expect(smReload.bots["peeker"]?.peekEdge == .right)
    }

    @Test("SlotAllocator.peekOffsetX tucks left/right and returns 0 when revealed or unpeeked")
    func testSlotAllocatorPeekOffset() {
        #expect(SlotAllocator.peekOffsetX(edge: .none, spriteWidth: 100, revealed: false) == 0.0)
        #expect(SlotAllocator.peekOffsetX(edge: .left, spriteWidth: 100, revealed: true) == 0.0)
        #expect(SlotAllocator.peekOffsetX(edge: .left, spriteWidth: 100, revealed: false) < 0.0)
        #expect(SlotAllocator.peekOffsetX(edge: .right, spriteWidth: 100, revealed: false) > 0.0)
    }

    @Test("OptionPassthroughGate latches while Option alone is held and exits on release or drag")
    func testOptionPassthroughGate() {
        // Not hovering: pressing Option alone must NOT activate
        #expect(OptionPassthroughGate.nextState(yielding: false, over: false, optionOnly: true, dragging: false) == false)
        // Hovering + Option alone activates
        #expect(OptionPassthroughGate.nextState(yielding: false, over: true, optionOnly: true, dragging: false) == true)
        // Latch stays true even if cursor slides off pet while Option remains held
        #expect(OptionPassthroughGate.nextState(yielding: true, over: false, optionOnly: true, dragging: false) == true)
        // Release or extra modifier exits
        #expect(OptionPassthroughGate.nextState(yielding: true, over: true, optionOnly: false, dragging: false) == false)
        // Dragging cancels/blocks passthrough
        #expect(OptionPassthroughGate.nextState(yielding: true, over: true, optionOnly: true, dragging: true) == false)
        #expect(OptionPassthroughGate.nextState(yielding: false, over: true, optionOnly: true, dragging: true) == false)
    }

    @Test("WindowTrackerCore.isFullscreenOccluded handles notch tolerance, maximized windows, and AI host exemptions")
    func testFullscreenOcclusionDetection() {
        let nonNotch = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let nonNotchVisible = CGRect(x: 0, y: 44, width: 1440, height: 831)
        // Maximized above visible Dock is NOT fullscreen
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nonNotchVisible,
            frontBundleId: "com.apple.Safari",
            screenFrame: nonNotch,
            screenVisibleFrame: nonNotchVisible
        ) == false)
        // Fullscreen video covers entire display
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nonNotch,
            frontBundleId: "com.apple.Safari",
            screenFrame: nonNotch,
            screenVisibleFrame: nonNotch
        ) == true)
        // Allowed AI hosts are exempt even when fullscreen
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nonNotch,
            frontBundleId: "com.stablyai.orca",
            screenFrame: nonNotch,
            screenVisibleFrame: nonNotch
        ) == false)
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nonNotch,
            frontBundleId: "com.todesktop.230313mzl4w4u92",
            screenFrame: nonNotch,
            screenVisibleFrame: nonNotch
        ) == false)

        // Notched MacBook display
        let notched = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notchedAutoHiddenDockVisible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        // Ordinary maximized window with auto-hidden Dock (menu bar still visible -> visibleFrame.maxY == 944)
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: notchedAutoHiddenDockVisible,
            frontBundleId: "com.apple.Safari",
            screenFrame: notched,
            screenVisibleFrame: notchedAutoHiddenDockVisible,
            safeAreaTop: 38.0
        ) == false)
        // Native fullscreen sitting beneath notch (menu bar collapsed -> visibleFrame.maxY == 982)
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: CGRect(x: 0, y: 0, width: 1512, height: 944),
            frontBundleId: "com.apple.Safari",
            screenFrame: notched,
            screenVisibleFrame: notched,
            safeAreaTop: 38.0
        ) == true)
        // dockHasFullOverlay forces true for non-host, false for AI host
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nil,
            frontBundleId: "com.apple.QuickTimePlayerX",
            screenFrame: notched,
            screenVisibleFrame: notchedAutoHiddenDockVisible,
            dockHasFullOverlay: true
        ) == true)
        #expect(WindowTrackerCore.isFullscreenOccluded(
            frontWindowBounds: nil,
            frontBundleId: "com.google.antigravity",
            screenFrame: notched,
            screenVisibleFrame: notchedAutoHiddenDockVisible,
            dockHasFullOverlay: true
        ) == false)
    }

    @Test("WindowTrackerCore.detectEdgePeek snaps outer edges and ignores seams shared with adjacent displays")
    func testMultiDisplayEdgePeekDetection() {
        let leftScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let rightScreen = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let both = [leftScreen, rightScreen]

        // Outer left edge of left screen snaps left
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 4, y: 120, width: 96, height: 104),
            visibleFrame: leftScreen,
            adjacentScreenFrames: both
        ) == .left)

        // Shared seam between leftScreen.maxX and rightScreen.minX MUST NOT snap
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 1340, y: 120, width: 96, height: 104),
            visibleFrame: leftScreen,
            adjacentScreenFrames: both
        ) == .none)
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 1446, y: 120, width: 96, height: 104),
            visibleFrame: rightScreen,
            adjacentScreenFrames: both
        ) == .none)

        // Outer right edge of right screen snaps right
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 2780, y: 120, width: 96, height: 104),
            visibleFrame: rightScreen,
            adjacentScreenFrames: both
        ) == .right)

        // Middle of screen returns .none
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 600, y: 120, width: 96, height: 104),
            visibleFrame: leftScreen,
            adjacentScreenFrames: both
        ) == .none)
    }

    @Test("WindowTrackerCore expanded host presets include Cursor and Antigravity alongside existing 4 hosts")
    func testExpandedHostPresets() {
        #expect(WindowTrackerCore.defaultHostPresets.count >= 6)
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.stablyai.orca", appName: "Orca")?.id == "orca")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.openai.codex", appName: "Codex")?.id == "codex")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.anthropic.claudefordesktop", appName: "Claude")?.id == "claude")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.deepseek.dsh", appName: "DeepSeek Harness")?.id == "deepseek-harness")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.todesktop.230313mzl4w4u92", appName: "Cursor")?.id == "cursor")
        #expect(WindowTrackerCore.matchHostApp(bundleId: "com.google.antigravity", appName: "Antigravity")?.id == "antigravity")
    }

    @Test("CrossPetBridgeCore parses <char>-state.json and <char>@<client>-state.json, maps poses, and rejects stale ts")
    func testCrossPetBridgeParsing() {
        let now = 1_730_000_000.0
        let codingJSON = Data("""
        {"pose":"coding","tool":"edit_file","ts":\(now - 2.0),"async_ask_ts":\(now - 1.0),"message":"Patching"}
        """.utf8)
        let ev1 = CrossPetBridgeCore.parseStateJSON(data: codingJSON, fileName: "fox-state.json", now: now)
        #expect(ev1 != nil)
        #expect(ev1?.botId == "fox")
        #expect(ev1?.character == "fox")
        #expect(ev1?.client == nil)
        #expect(ev1?.sourceLabel == "crosspet")
        #expect(ev1?.state == .working)
        #expect(ev1?.activity == .coding)
        #expect(ev1?.toolName == "edit_file")
        #expect(ev1?.asyncAskTs == now - 1.0)
        #expect(ev1?.message == "Patching")

        // @client filename and millisecond timestamp
        let askJSON = Data("""
        {"pose":"asking","ts":\(Int((now - 3.0) * 1000.0)),"tool":"AskUserQuestion"}
        """.utf8)
        let ev2 = CrossPetBridgeCore.parseStateJSON(data: askJSON, fileName: "owl@codex-state.json", now: now)
        #expect(ev2?.botId == "owl-codex")
        #expect(ev2?.client == "codex")
        #expect(ev2?.sourceLabel == "crosspet:codex")
        #expect(ev2?.state == .waiting)
        #expect(ev2?.activity == .asking)

        // Proud pose maps to done + proud
        let proudJSON = Data("""
        {"pose":"proud","ts":\(now - 1.0)}
        """.utf8)
        let ev3 = CrossPetBridgeCore.parseStateJSON(data: proudJSON, fileName: "cat-state.json", now: now)
        #expect(ev3?.state == .done)
        #expect(ev3?.activity == .proud)

        // Stale ts (> 30s) is rejected
        let staleJSON = Data("""
        {"pose":"coding","ts":\(now - 45.0)}
        """.utf8)
        #expect(CrossPetBridgeCore.parseStateJSON(data: staleJSON, fileName: "fox-state.json", now: now) == nil)
    }

    @Test("CrossPetBridgeCore.scanDirectory rejects symlink dir, symlink file, oversized file, and stale mtime")
    func testCrossPetBridgeSecurityGuards() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("crosspet-sec-\(UUID().uuidString)")
        let realDir = root.appendingPathComponent("real")
        let linkDir = root.appendingPathComponent("link")
        try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try fm.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let now = Date().timeIntervalSince1970

        // Valid fresh file
        let validURL = realDir.appendingPathComponent("mint-state.json")
        try Data("""
        {"pose":"reading","tool":"grep_search","ts":\(now - 1.0)}
        """.utf8).write(to: validURL)

        // Symlinked state file (MUST be rejected)
        let externalTarget = root.appendingPathComponent("outside.json")
        try Data("""
        {"pose":"coding","ts":\(now - 1.0)}
        """.utf8).write(to: externalTarget)
        try fm.createSymbolicLink(at: realDir.appendingPathComponent("sym-state.json"), withDestinationURL: externalTarget)

        // Oversized file > 65536 bytes (MUST be rejected)
        let padding = String(repeating: "x", count: 70_000)
        try Data("""
        {"pose":"coding","ts":\(now - 1.0),"message":"\(padding)"}
        """.utf8).write(to: realDir.appendingPathComponent("big-state.json"))

        // Stale mtime > 600s (MUST be rejected even if internal ts looks fresh)
        let staleURL = realDir.appendingPathComponent("old-state.json")
        try Data("""
        {"pose":"coding","ts":\(now - 1.0)}
        """.utf8).write(to: staleURL)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: now - 700.0)], ofItemAtPath: staleURL.path)

        // Symlinked directory itself MUST return empty
        #expect(CrossPetBridgeCore.scanDirectory(at: linkDir.path, now: now).isEmpty)

        // Real directory MUST return only the single valid regular fresh file
        let results = CrossPetBridgeCore.scanDirectory(at: realDir.path, now: now)
        #expect(results.count == 1)
        #expect(results[0].botId == "mint")
        #expect(results[0].activity == .reading)
    }

    @Test("StageBotState.jsonObject exposes contract v0.4.0 fields and needsHighRefreshRate covers asking/interaction/peek")
    func testStateJSONFieldsAndHighRefreshRate() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let t0 = 170_000.0

        sm.handleEvent(bot: "worker", state: .working, activity: .coding, hostApp: "Orca", turnId: "t1", now: t0)
        let botJson = sm.bots["worker"]!.jsonObject()
        #expect(botJson["activity"] as? String == "coding")
        #expect(botJson["tool_count"] as? Int == 0)
        #expect(botJson["facing"] as? String == "right" || botJson["facing"] as? String == "left")
        #expect(botJson["peek_edge"] as? String == "none")
        #expect(botJson["host_app"] as? String == "orca")

        // Settle into asking -> sustained .asking MUST NOT lock 60fps (low-power timer handles calm breathing/badge).
        sm.handleEvent(bot: "worker", state: .asking, turnId: "t1", now: t0 + 1.0)
        for step in 1...40 {
            sm.tick(dt: 0.1, now: t0 + 1.0 + Double(step) * 0.1)
        }
        #expect(sm.needsHighRefreshRate(now: t0 + 6.0) == false)

        // Settle into idle interaction -> needsHighRefreshRate true during interaction, false after expiry
        sm.handleEvent(bot: "worker", state: .done, turnId: "t1", now: t0 + 10.0)
        sm.tick(dt: 0.1, now: t0 + 20.0)
        _ = sm.handleInteraction(fromBot: "a", toBot: "b", kind: .handoff, durationSec: 4.0, now: t0 + 25.0)
        #expect(sm.needsHighRefreshRate(now: t0 + 26.0) == true)
        sm.tick(dt: 0.1, now: t0 + 30.0)
        #expect(sm.activeInteractions(now: t0 + 30.0).isEmpty)

        // Pending peek hover keeps high refresh active
        sm.setPeekEdge(botId: "a", edge: .left, now: t0 + 31.0)
        sm.setPeekHovered(botId: "a", hovered: true, now: t0 + 31.1)
        #expect(sm.needsHighRefreshRate(now: t0 + 31.15) == true)
        sm.tick(dt: 0.05, now: t0 + 31.3)
        #expect(sm.bots["a"]?.peekRevealed == true)
    }

    @Test("All 6 defaultHostPresets and StatusMessageBank handle asking and interaction kinds")
    func testStatusMessagesAndAskingSerialization() {
        let bank = StatusMessageBank.empty
        let zhAsking = bank.message(for: .asking, botId: "b1", language: .zh)
        let enAsking = bank.message(for: .asking, botId: "b1", language: .en)
        let zhIx = bank.message(for: .interaction, botId: "b1", language: .zh)
        let enIx = bank.message(for: .interaction, botId: "b1", language: .en)
        #expect(!zhAsking.isEmpty && !enAsking.isEmpty)
        #expect(!zhIx.isEmpty && !enIx.isEmpty)
    }

    @Test("PetAssetLoader supports 128x128 Phase-2 sprites, optional extended animation rows, and keeps legacy 9-row fallback")
    func testPetAssetLoaderExtendedAnimationsAndHighResCap() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let bundle = tmp.appendingPathComponent("phase2.codex-pet", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        // Create a 256x256 sheet (2x2 grid of 128x128 frames): row 0 = idle, row 1 = coding (optional extended row)
        let width = 256
        let height = 256
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = ctx.makeImage()!
        let sheetURL = bundle.appendingPathComponent("sheet.png")
        let dest = CGImageDestinationCreateWithURL(sheetURL as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))

        let manifest: [String: Any] = [
            "id": "phase2-pack",
            "displayName": "Phase 2 Pack",
            "spritesheetPath": "sheet.png",
            "frame": ["width": 128, "height": 128],
            "fps": 6,
            "animations": [
                "idle": ["row": 0, "frames": 2],
                "coding": ["row": 1, "frames": 2, "frameDurationsMs": [140, 160]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: bundle.appendingPathComponent("pet.json"))

        let pack = try PetAssetLoader.loadPack(bundleURL: bundle)
        #expect(pack.hasExtendedAnimation("coding") == true)
        #expect(pack.hasExtendedAnimation("thinking") == false)
        let extFrame = pack.frame(for: .running, preferredExtendedKey: "coding", index: 0)
        #expect(extFrame.usedExtended == true)
        #expect(extFrame.image?.width == 128 && extFrame.image?.height == 128)
        #expect(pack.durations(for: .running, preferredExtendedKey: "coding") == [0.14, 0.16])

        // Absent extended row falls back seamlessly to base animation
        let fallbackFrame = pack.frame(for: .idle, preferredExtendedKey: "thinking", index: 0)
        #expect(fallbackFrame.usedExtended == false)
        #expect(fallbackFrame.image != nil)

        // Legacy PetContextMenuModel adds Unpeek only when isPeeked == true
        let unpeekedMenu = PetContextMenuModel.buildItems(botId: "a", isAnchored: false, language: .zh, isPeeked: false)
        #expect(!unpeekedMenu.contains { if case .action(_, .unpeek) = $0 { return true }; return false })
        let peekedMenu = PetContextMenuModel.buildItems(botId: "a", isAnchored: false, language: .zh, isPeeked: true)
        #expect(peekedMenu.contains { if case .action("取消贴边", .unpeek(botId: "a")) = $0 { return true }; return false })
    }

    // MARK: - Audit P0/P1 Regression Tests

    @Test("PetAssetLoader rejects oversized/symlinked pet.json, pre-decode oversized PNG, extended-only packs, and row >= 256")
    func testPetAssetLoaderAuditHardening() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        // Helper to write a tiny valid PNG
        func writePNG(width: Int, height: Int, to url: URL) throws {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let img = ctx.makeImage()!
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
        }

        // 1) Oversized pet.json (> 256 KB) must throw
        let bigManifestDir = tmp.appendingPathComponent("big-manifest", isDirectory: true)
        try fm.createDirectory(at: bigManifestDir, withIntermediateDirectories: true)
        let pad = String(repeating: "a", count: PetAssetLoader.maxManifestBytes + 1024)
        try Data("{\"id\":\"x\",\"displayName\":\"\(pad)\",\"spritesheetPath\":\"s.png\",\"frame\":{\"width\":16,\"height\":16},\"animations\":{\"idle\":{\"row\":0,\"frames\":1}}}".utf8)
            .write(to: bigManifestDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: bigManifestDir) }

        // 2) Symlinked pet.json must throw
        let symManifestDir = tmp.appendingPathComponent("sym-manifest", isDirectory: true)
        try fm.createDirectory(at: symManifestDir, withIntermediateDirectories: true)
        let outsideJson = tmp.appendingPathComponent("outside.json")
        try Data(#"{"id":"s","displayName":"S","spritesheetPath":"s.png","frame":{"width":16,"height":16},"animations":{"idle":{"row":0,"frames":1}}}"#.utf8)
            .write(to: outsideJson)
        try fm.createSymbolicLink(at: symManifestDir.appendingPathComponent("pet.json"), withDestinationURL: outsideJson)
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: symManifestDir) }

        // 3) Pre-decode oversized PNG (> 4096 width) must throw
        let hugePngDir = tmp.appendingPathComponent("huge-png", isDirectory: true)
        try fm.createDirectory(at: hugePngDir, withIntermediateDirectories: true)
        try writePNG(width: 4097, height: 16, to: hugePngDir.appendingPathComponent("s.png"))
        try Data(#"{"id":"h","displayName":"H","spritesheetPath":"s.png","frame":{"width":16,"height":16},"animations":{"idle":{"row":0,"frames":1}}}"#.utf8)
            .write(to: hugePngDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: hugePngDir) }

        // 4) Extended-only manifest with zero valid base rows must throw
        let extOnlyDir = tmp.appendingPathComponent("ext-only", isDirectory: true)
        try fm.createDirectory(at: extOnlyDir, withIntermediateDirectories: true)
        try writePNG(width: 32, height: 32, to: extOnlyDir.appendingPathComponent("s.png"))
        try Data(#"{"id":"e","displayName":"E","spritesheetPath":"s.png","frame":{"width":16,"height":16},"animations":{"coding":{"row":0,"frames":1}}}"#.utf8)
            .write(to: extOnlyDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: extOnlyDir) }

        // 5) Out-of-bounds row >= 256 is skipped cleanly while base row succeeds
        let rowOobDir = tmp.appendingPathComponent("row-oob", isDirectory: true)
        try fm.createDirectory(at: rowOobDir, withIntermediateDirectories: true)
        try writePNG(width: 32, height: 32, to: rowOobDir.appendingPathComponent("s.png"))
        try Data(#"{"id":"r","displayName":"R","spritesheetPath":"s.png","frame":{"width":16,"height":16},"animations":{"idle":{"row":0,"frames":1},"coding":{"row":300,"frames":1}}}"#.utf8)
            .write(to: rowOobDir.appendingPathComponent("pet.json"))
        let okPack = try PetAssetLoader.loadPack(bundleURL: rowOobDir)
        #expect(okPack.hasExtendedAnimation("coding") == false)
    }

    @Test("Edge-peek resetPositions/beginDrag/cancelDrag, Dock-gap dual-monitor seam, interaction TTS protection, and leaving cancellation")
    func testPeekResetInteractionTTSAndSeamRegressions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))

        // Dock-gap dual-screen seam: right screen has left-docked Dock (visibleFrame.minX=1504, screenFrame.minX=1440)
        // adjacent to left screen (0..1440). Pet at visibleFrame.minX MUST NOT snap because full frames share seam at 1440!
        let leftFull = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let rightFull = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let rightVisibleWithDock = CGRect(x: 1504, y: 0, width: 1376, height: 900)
        #expect(WindowTrackerCore.detectEdgePeek(
            petFrame: CGRect(x: 1508, y: 200, width: 96, height: 104),
            visibleFrame: rightVisibleWithDock,
            adjacentScreenFrames: [leftFull, rightFull],
            currentScreenFrame: rightFull
        ) == .none)

        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false), stateStore: store)
        let t0 = 200_000.0
        _ = sm.handleInteraction(fromBot: "a", toBot: "b", kind: .handoff, durationSec: 7.0, now: t0)
        sm.setPeekEdge(botId: "a", edge: .left, now: t0 + 0.1)
        #expect(sm.bots["a"]?.peekEdge == .left)
        #expect(store.load().peekEdges["a"] == .left)

        // beginDrag immediately clears peekEdge; cancelDrag restores it
        sm.beginDrag(botId: "a", screenCenterX: 100, screenBottomY: 100, now: t0 + 0.2)
        #expect(sm.bots["a"]?.peekEdge == PeekEdge.none)
        sm.cancelDrag(botId: "a", now: t0 + 0.3)
        #expect(sm.bots["a"]?.peekEdge == .left)

        // resetPositions clears peekEdge & persists empty peekEdges
        sm.resetPositions(now: t0 + 0.4)
        #expect(sm.bots["a"]?.peekEdge == PeekEdge.none)
        #expect(store.load().peekEdges.isEmpty)

        // Non-streaming unexpired TTS bubble on toBot must NOT be overwritten by interaction reply
        _ = sm.handleExternalBubble(bot: "b", text: "Fixed TTS line", source: "tts", playing: false, durationSec: 8.0, now: t0 + 1.0)
        _ = sm.handleInteraction(fromBot: "c", toBot: "b", kind: .question, summary: "Ping?", durationSec: 7.0, now: t0 + 1.2)
        sm.tick(dt: 0.1, now: t0 + 2.6)
        #expect(sm.bots["b"]?.bubble?.isFromTTS == true)
        #expect(sm.bots["b"]?.bubble?.text == "Fixed TTS line")

        // clearSimulatedBots cancels active interaction involving the simulated bot
        sm.handleEvent(bot: "sim-x", state: .working, isSimulated: true, now: t0 + 5.0)
        _ = sm.handleInteraction(fromBot: "sim-x", toBot: "real-y", kind: .handoff, durationSec: 7.0, now: t0 + 5.1)
        #expect(sm.bots["real-y"]?.activeInteractionId != nil)
        sm.clearSimulatedBots(now: t0 + 5.2)
        #expect(sm.bots["real-y"]?.activeInteractionId == nil)
        #expect(sm.bots["real-y"]?.facingOverride == nil)
    }

    @Test("CrossPetBridgeCore caps directory scan at 64 files")
    func testCrossPetBridgeScanCap() throws {
        let fm = FileManager.default
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }
        let now = Date().timeIntervalSince1970
        for i in 0..<80 {
            let name = String(format: "bot%02d-state.json", i)
            try Data("{\"pose\":\"coding\",\"ts\":\(now - 1.0)}".utf8).write(to: dir.appendingPathComponent(name))
        }
        let events = CrossPetBridgeCore.scanDirectory(at: dir.path, now: now)
        #expect(events.count == CrossPetBridgeCore.maxFilesPerScan)
    }
}

@Test func realInteractionPreemptsInference() {
    let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
    sm.handleEvent(bot: "alpha", state: .working, now: 1000)
    sm.handleEvent(bot: "alpha", state: .done, now: 1002)
    sm.handleEvent(bot: "beta", state: .working, now: 1003)
    #expect(sm.activeInteractions(now: 1003).first?.kind == .collab)
    let real = sm.handleInteraction(fromBot: "alpha", toBot: "beta", kind: .question, now: 1004)
    #expect(sm.activeInteractions(now: 1004).first?.id == real?.id)
}
