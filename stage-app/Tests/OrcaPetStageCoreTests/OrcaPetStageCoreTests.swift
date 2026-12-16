import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import OrcaPetStageCore

@Suite("OrcaPetStageCore Tests")
struct OrcaPetStageCoreTests {
    // Helper to synthesize a minimal valid `.codex-pet` bundle with a PNG spritesheet in a temp directory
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
        ctx.setFillColor(CGColor(srgbRed: 0.42, green: 0.65, blue: 0.85, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))
        let image = try #require(ctx.makeImage())

        let sheetURL = bundleDir.appendingPathComponent("sheet.png")
        let dest = try #require(CGImageDestinationCreateWithURL(sheetURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))

        var anims: [String: PetAnimationSpec] = [:]
        for anim in PetAnimationName.allCases {
            anims[anim.rawValue] = PetAnimationSpec(
                row: anim.expectedRow,
                frames: cols,
                frameDurationsMs: [120, 120, 120, 120]
            )
        }
        let manifest = PetManifest(
            id: id,
            displayName: displayName,
            description: "Test fixture pet pack",
            spritesheetPath: "sheet.png",
            frame: PetFrameSize(width: frameWidth, height: frameHeight),
            fps: 8.0,
            defaultAnimation: "idle",
            animations: anims
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: bundleDir.appendingPathComponent("pet.json"))
        return bundleDir
    }

    @Test("Dynamic bot discovery from bots directory, runtime registration, and deterministic colors")
    func dynamicBotDiscoveryAndColors() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-bots-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let botA = tmpRoot.appendingPathComponent("code-reviewer", isDirectory: true)
        let botB = tmpRoot.appendingPathComponent("release_bot", isDirectory: true)
        let nonBot = tmpRoot.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: botA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: botB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nonBot, withIntermediateDirectories: true)

        try Data(#"{"id":"code-reviewer","name":"Code Reviewer"}"#.utf8)
            .write(to: botA.appendingPathComponent("bot.json"))
        try Data(#"{"id":"release_bot"}"#.utf8)
            .write(to: botB.appendingPathComponent("bot.json"))

        let registry = BotRegistry(botsDirectory: tmpRoot)
        let discovered = registry.discoveredProfiles()
        #expect(discovered.count == 2)
        #expect(discovered.map(\.id) == ["code-reviewer", "release_bot"])
        #expect(registry.profile(for: "code-reviewer").displayName == "Code Reviewer")
        // Missing `name` falls back to prettified slug
        #expect(registry.profile(for: "release_bot").displayName == "Release Bot")

        // Runtime-discovered bot not on disk works automatically
        registry.registerRuntimeBot(id: "qa-agent", displayName: "QA Runner")
        #expect(registry.profile(for: "qa-agent").displayName == "QA Runner")
        #expect(registry.profile(for: "brand-new-bot").displayName == "Brand New Bot")

        // Colors are deterministic and support config override
        let c1 = RetroPalette.hex(for: "code-reviewer")
        let c2 = RetroPalette.hex(for: "code-reviewer")
        #expect(c1 == c2)
        let customCfg = StageConfig(botColors: ["code-reviewer": "#ff8800"])
        #expect(registry.profile(for: "code-reviewer", config: customCfg).accentColorHex == "#FF8800")
    }

    @Test("Multi-directory .codex-pet discovery and pet matching priority")
    func multiDirectoryPetDiscoveryAndMatchingPriority() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-pets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let primaryDir = tmpRoot.appendingPathComponent("primary", isDirectory: true)
        let secondaryDir = tmpRoot.appendingPathComponent("secondary", isDirectory: true)
        let nestedDir = secondaryDir.appendingPathComponent("nested-group", isDirectory: true)
        let externalDir = tmpRoot.appendingPathComponent("external", isDirectory: true)

        _ = try createFixturePetBundle(in: primaryDir, dirName: "fox-pixel.codex-pet", id: "fox-pixel", displayName: "Pixel Fox")
        _ = try createFixturePetBundle(in: nestedDir, dirName: "owl-coder.codex-pet", id: "owl-coder", displayName: "Owl Coder")
        let absBundle = try createFixturePetBundle(in: externalDir, dirName: "dragon.codex-pet", id: "dragon-pack", displayName: "Tiny Dragon")

        let discovery = PetAssetLoader.discoverAll(in: [primaryDir, secondaryDir])
        #expect(discovery.errors.isEmpty)
        #expect(discovery.loadedCount == 2)
        #expect(discovery.packs.map(\.id) == ["fox-pixel", "owl-coder"])

        let resolver = PetResolver(discovery: discovery)

        // 1. Name match picks fox-pixel for bot "fox"
        let foxBot = BotProfile(id: "fox", displayName: "Fox")
        let matchedFox = resolver.resolvePack(for: foxBot, config: .default)
        #expect(matchedFox.id == "fox-pixel")
        #expect(!matchedFox.isProcedural)

        // 2. Explicit botPets override by pack ID beats name match
        let cfgById = StageConfig(botPets: ["fox": "owl-coder"])
        #expect(resolver.resolvePack(for: foxBot, config: cfgById).id == "owl-coder")

        // 3. Explicit botPets override by absolute path works even outside scan dirs
        let cfgByPath = StageConfig(botPets: ["fox": absBundle.path])
        #expect(resolver.resolvePack(for: foxBot, config: cfgByPath).id == "dragon-pack")

        // 4. Explicit procedural override forces built-in sprite
        let cfgProc = StageConfig(botPets: ["fox": PetResolver.proceduralPackToken])
        #expect(resolver.resolvePack(for: foxBot, config: cfgProc).isProcedural)

        // 5. Unmatched bot receives deterministic assignment from discovered packs
        let genericBot = BotProfile(id: "build-helper", displayName: "Build Helper")
        let assigned1 = resolver.resolvePack(for: genericBot, config: .default)
        let assigned2 = resolver.resolvePack(for: genericBot, config: .default)
        #expect(assigned1.id == assigned2.id)
        #expect(!assigned1.isProcedural)
    }

    @Test("Procedural fallback sprite generates all 9 animations with zero external assets")
    func proceduralFallbackAllAnimations() throws {
        let emptyDiscovery = PetDiscoveryResult(packs: [], scannedDirectories: [], errors: [:])
        let resolver = PetResolver(discovery: emptyDiscovery)
        let bot = BotProfile(id: "atlas", displayName: "Atlas", accentColorHex: "#6C9BD2")

        let pack = resolver.resolvePack(for: bot, config: .default)
        #expect(pack.isProcedural)
        #expect(pack.manifest.frame.width == ProceduralPetGenerator.frameWidth)
        #expect(pack.manifest.frame.height == ProceduralPetGenerator.frameHeight)

        for anim in PetAnimationName.allCases {
            let frames = try #require(pack.framesByAnimation[anim], "Missing procedural animation \(anim.rawValue)")
            #expect(!frames.isEmpty)
            #expect(frames[0].width == ProceduralPetGenerator.frameWidth)
            #expect(frames[0].height == ProceduralPetGenerator.frameHeight)
            let durs = pack.durations(for: anim)
            #expect(durs.count == frames.count)
        }
    }

    @Test("Slot allocator keeps existing bots stable and avoids overlap")
    func slotAllocatorNonOverlappingAndStable() {
        var occupied: [String: Double] = [:]
        let stageWidth = 960.0
        let spriteW = 96.0

        let first = SlotAllocator.allocateSlot(for: "atlas", occupied: occupied, stageWidth: stageWidth, spriteWidth: spriteW)
        occupied["atlas"] = first

        let second = SlotAllocator.allocateSlot(for: "nova", occupied: occupied, stageWidth: stageWidth, spriteWidth: spriteW)
        occupied["nova"] = second

        let third = SlotAllocator.allocateSlot(for: "echo", occupied: occupied, stageWidth: stageWidth, spriteWidth: spriteW)
        occupied["echo"] = third

        let atlasAgain = SlotAllocator.allocateSlot(for: "atlas", occupied: occupied, stageWidth: stageWidth, spriteWidth: spriteW)
        #expect(atlasAgain == first)

        let sorted = [first, second, third].sorted()
        #expect(sorted[1] - sorted[0] >= spriteW)
        #expect(sorted[2] - sorted[1] >= spriteW)

        let moreBots = ["bot-4", "bot-5", "bot-6", "bot-7", "bot-8", "bot-9"]
        for id in moreBots {
            occupied[id] = SlotAllocator.allocateSlot(for: id, occupied: occupied, stageWidth: stageWidth, spriteWidth: spriteW)
        }
        #expect(occupied.count == 9)

        let bounds = SlotAllocator.horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteW)
        for (_, x) in occupied {
            #expect(x >= bounds.lo && x <= bounds.hi)
        }

        let clamped = SlotAllocator.reclampSlots(occupied: occupied, stageWidth: 500.0, spriteWidth: spriteW)
        let narrowBounds = SlotAllocator.horizontalBounds(stageWidth: 500.0, spriteWidth: spriteW)
        for (_, x) in clamped {
            #expect(x >= narrowBounds.lo && x <= narrowBounds.hi)
        }
    }

    @Test("Full lifecycle: enter -> working -> done review -> fade -> walk out -> idle (EN & ZH)")
    func fullLifecycleEnterWorkDoneFadeAndLeave() throws {
        let sm = StageStateMachine(
            config: StageConfig(enabled: true, dutyBot: nil, spriteScale: 1.0, bubbleDurationSec: 7.0, language: .en),
            stageWidth: 960.0
        )
        var t = 1000.0
        #expect(sm.isIdle)

        sm.handleAgentStatus(bot: "atlas", displayName: "Atlas", state: .working, now: t)
        #expect(!sm.isIdle)
        let entering = try #require(sm.bots["atlas"])
        #expect(entering.displayName == "Atlas")
        #expect(entering.phase == .entering(next: .working))
        #expect(entering.animation == .runningRight || entering.animation == .runningLeft)

        for _ in 0..<80 {
            t += 0.05
            sm.tick(dt: 0.05, now: t)
        }
        #expect(sm.bots["atlas"]?.phase == .working)
        #expect(sm.bots["atlas"]?.animation == .running)

        sm.handleAgentStatus(bot: "atlas", state: .done, now: t)
        let reviewing = try #require(sm.bots["atlas"])
        #expect(reviewing.phase == .reviewing)
        #expect(reviewing.animation == .review)
        #expect(reviewing.bubble?.isFromTTS == false)
        #expect(reviewing.bubble?.text == "Done!" || reviewing.bubble?.text == "All set.")

        // Advance 6.7s -> inside fade-out window (last 0.6s)
        for _ in 0..<134 {
            t += 0.05
            sm.tick(dt: 0.05, now: t)
        }
        let fading = try #require(sm.bots["atlas"])
        #expect(fading.phase == .reviewing)
        #expect((fading.bubble?.alpha ?? 1.0) < 0.7)
        #expect((fading.bubble?.alpha ?? 0.0) > 0.0)

        // Advance past 7.0s -> begins leaving
        for _ in 0..<10 {
            t += 0.05
            sm.tick(dt: 0.05, now: t)
        }
        #expect(sm.bots["atlas"]?.phase == .leaving)
        #expect(sm.bots["atlas"]?.bubble == nil)

        // Advance until walked off screen -> stage cleared & idle
        for _ in 0..<80 {
            t += 0.05
            sm.tick(dt: 0.05, now: t)
        }
        #expect(sm.isIdle)

        // Chinese locale + custom status messages override
        let zhCfg = StageConfig(
            language: .zh,
            statusMessages: StatusMessageBank(done: ["自定义完成文案"])
        )
        sm.updateConfig(zhCfg, now: t)
        sm.handleAgentStatus(bot: "nova", state: .done, now: t)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["nova"]?.bubble?.text == "自定义完成文案")
    }

    @Test("External /bubble API, TTS polling integration, seamless upgrade, and playback extension")
    func externalBubbleAndOptionalTTSIntegration() throws {
        let sm = StageStateMachine(
            config: StageConfig(enabled: true, dutyBot: nil, spriteScale: 1.0, bubbleDurationSec: 7.0),
            stageWidth: 960.0
        )
        var t = 2000.0

        // 1. Standalone POST /bubble summons an absent bot onto stage and displays cloud
        sm.handleExternalBubble(
            bot: "deploy-bot",
            displayName: "Deploy Bot",
            text: "Release v1.2.0 shipped cleanly!",
            source: "webhook",
            playing: false,
            durationSec: 5.0,
            now: t
        )
        #expect(sm.bots["deploy-bot"] != nil)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["deploy-bot"]?.phase == .reviewing)
        #expect(sm.bots["deploy-bot"]?.bubble?.text == "Release v1.2.0 shipped cleanly!")

        // Clear before testing polled TTS status
        sm.clearAll(now: t)

        // 2. Polled TTS status attaches during working and extends while playing
        let payload = TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(
                bot: "nova",
                text: "All unit tests passed and release artifacts are ready for review.",
                textPreview: "All unit tests passed",
                source: "mcp:nova",
                groupId: "grp-1",
                at: t
            ),
            recent: []
        )

        sm.handleAgentStatus(bot: "nova", state: .working, now: t)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["nova"]?.phase == .working)

        sm.handleTTSStatus(payload, now: t)
        #expect(sm.bots["nova"]?.bubble?.isFromTTS == true)
        #expect(sm.bots["nova"]?.bubble?.text.contains("release artifacts") == true)

        sm.handleAgentStatus(bot: "nova", state: .done, now: t)
        #expect(sm.bots["nova"]?.phase == .reviewing)
        #expect(sm.bots["nova"]?.bubble?.isFromTTS == true)

        for _ in 0..<180 {
            t += 0.05
            sm.handleTTSStatus(payload, now: t)
            sm.tick(dt: 0.05, now: t)
        }
        #expect(sm.bots["nova"]?.phase == .reviewing)

        let stopped = TTSStatusPayload(status: "ok", playing: false, synthesizing: false, current: nil, recent: [])
        sm.handleTTSStatus(stopped, now: t)
        for _ in 0..<150 {
            t += 0.05
            sm.tick(dt: 0.05, now: t)
        }
        #expect(sm.isIdle)

        // Legacy truncated text_preview receives graceful ellipsis
        let legacyItem = TTSRawItem(
            bot: "echo",
            text: nil,
            textPreview: "This is a truncated preview message exceeding forty eight characters without ending punctuation",
            source: "tts",
            groupId: "grp-legacy",
            at: t
        )
        #expect(legacyItem.resolvedText?.hasSuffix("…") == true)

        // Late bubble arrival upgrades fallback done bubble seamlessly
        sm.handleAgentStatus(bot: "echo", state: .working, now: t)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        sm.handleAgentStatus(bot: "echo", state: .done, now: t)
        #expect(sm.bots["echo"]?.bubble?.isFromTTS == false)

        t += 1.2
        sm.handleExternalBubble(
            bot: "echo",
            text: "Build finished and tests are green!",
            source: "tts",
            groupId: "grp-late",
            playing: false,
            durationSec: 6.0,
            now: t
        )
        #expect(sm.bots["echo"]?.bubble?.isFromTTS == true)
        #expect(sm.bots["echo"]?.bubble?.text == "Build finished and tests are green!")
    }

    @Test("Duty bot idle mode, failed auto-leave, and generic demo fallback")
    func dutyBotFailedAndDemoFlow() {
        let sm = StageStateMachine(
            config: StageConfig(enabled: true, dutyBot: "sentinel", spriteScale: 1.0, bubbleDurationSec: 7.0),
            stageWidth: 960.0
        )
        var t = 3000.0

        #expect(sm.bots["sentinel"] != nil)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["sentinel"]?.phase == .duty)
        #expect(sm.bots["sentinel"]?.animation == .idle)

        sm.handleAgentStatus(bot: "builder", state: .failed, message: "Compile error", now: t)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["builder"]?.phase == .failed)
        #expect(sm.bots["builder"]?.animation == .failed)
        #expect(sm.bots["builder"]?.bubble?.text == "Compile error")

        for _ in 0..<180 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.bots["builder"] == nil)
        #expect(sm.bots["sentinel"]?.phase == .duty)

        sm.updateConfig(StageConfig(enabled: true, dutyBot: nil), now: t)
        #expect(sm.bots["sentinel"]?.phase == .leaving)
        for _ in 0..<80 { t += 0.05; sm.tick(dt: 0.05, now: t) }
        #expect(sm.isIdle)

        // Demo with no discovered bots falls back to Atlas / Nova / Echo
        let emptySm = StageStateMachine(config: .default, stageWidth: 960.0)
        emptySm.simulateDemo(now: t)
        #expect(Set(emptySm.bots.keys) == Set(["atlas", "nova", "echo"]))
    }

    @Test("Window tracker coordinate conversion, visibility rules, and occlusion hiding")
    func windowTrackerCoordinatesVisibilityAndOcclusion() {
        let primaryH: CGFloat = 1080.0
        let orcaWin = CGWindowSnapshot(
            ownerName: "Orca",
            ownerPID: 100,
            layer: 0,
            alpha: 1.0,
            cgBounds: CGRect(x: 156, y: 30, width: 961, height: 1050)
        )

        let visibleDecision = WindowTrackerCore.evaluate(
            windows: [orcaWin],
            orcaPID: 100,
            frontmostPID: 100,
            ownPID: 200,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: primaryH
        )
        #expect(visibleDecision.visible)
        #expect(visibleDecision.orcaAppKitFrame == CGRect(x: 156, y: 0, width: 961, height: 1050))
        #expect(visibleDecision.stageAppKitFrame == CGRect(x: 156, y: 3, width: 961, height: 240))

        let bgDecision = WindowTrackerCore.evaluate(
            windows: [orcaWin],
            orcaPID: 100,
            frontmostPID: 999,
            ownPID: 200,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: primaryH
        )
        #expect(!bgDecision.visible)
        #expect(bgDecision.reason == "orca_not_frontmost")

        let disabledDecision = WindowTrackerCore.evaluate(
            windows: [orcaWin],
            orcaPID: 100,
            frontmostPID: 100,
            ownPID: 200,
            enabled: false,
            hasActiveBots: true,
            primaryScreenHeight: primaryH
        )
        #expect(!disabledDecision.visible)
        #expect(disabledDecision.reason == "disabled")

        let coverWin = CGWindowSnapshot(
            ownerName: "Finder",
            ownerPID: 300,
            layer: 0,
            alpha: 1.0,
            cgBounds: CGRect(x: 150, y: 900, width: 980, height: 200)
        )
        let occludedDecision = WindowTrackerCore.evaluate(
            windows: [coverWin, orcaWin],
            orcaPID: 100,
            frontmostPID: 100,
            ownPID: 200,
            enabled: true,
            hasActiveBots: true,
            primaryScreenHeight: primaryH
        )
        #expect(!occludedDecision.visible)
        #expect(occludedDecision.reason.hasPrefix("occluded_by_"))
    }

    @Test("ConfigStore persistence, default null ttsStatusUrl, and botPets merge/clear patches")
    func configStorePersistenceAndPatches() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = ConfigStore(fileURL: tmp)
        let initial = store.load()
        #expect(initial == .default)
        #expect(initial.ttsStatusUrl == nil)
        #expect(initial.trackAllWorkspaces == false)

        let patched1 = StageConfigPatch.fromJSONObject([
            "enabled": false,
            "dutyBot": "atlas",
            "spriteScale": 1.25,
            "bubbleDurationSec": 8.0,
            "language": "zh",
            "botPets": ["atlas": "fox-pixel", "nova": "owl-coder"],
            "botColors": ["atlas": "#112233"],
            "ttsStatusUrl": "http://127.0.0.1:9999/status",
            "trackAllWorkspaces": true
        ]).apply(to: initial)
        store.save(patched1)

        let reloaded = store.load()
        #expect(reloaded.enabled == false)
        #expect(reloaded.dutyBot == "atlas")
        #expect(reloaded.spriteScale == 1.25)
        #expect(reloaded.bubbleDurationSec == 8.0)
        #expect(reloaded.language == .zh)
        #expect(reloaded.botPets == ["atlas": "fox-pixel", "nova": "owl-coder"])
        #expect(reloaded.botColors == ["atlas": "#112233"])
        #expect(reloaded.ttsStatusUrl == "http://127.0.0.1:9999/status")
        #expect(reloaded.trackAllWorkspaces == true)

        // Merge patch clears one botPet and dutyBot while keeping the other botPet intact
        let patched2 = StageConfigPatch.fromJSONObject([
            "dutyBot": NSNull(),
            "ttsStatusUrl": NSNull(),
            "botPets": ["atlas": NSNull()]
        ]).apply(to: reloaded)
        #expect(patched2.dutyBot == nil)
        #expect(patched2.ttsStatusUrl == nil)
        #expect(patched2.botPets == ["nova": "owl-coder"])
    }
}
