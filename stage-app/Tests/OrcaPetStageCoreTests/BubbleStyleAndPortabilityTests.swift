import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
@testable import OrcaPetStageCore

@Suite("BubbleStyle Global Config & Open-Source Roster Portability Tests")
struct BubbleStyleAndPortabilityTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-bubble-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func writeBotManifest(in botsDir: URL, slug: String, name: String) throws {
        let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let data = try JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString.lowercased(),
            "name": name
        ])
        let url = dir.appendingPathComponent("bot.json")
        try data.write(to: url)
        #expect(chmod(url.path, 0o600) == 0)
    }

    private func writePetPack(in petsDir: URL, dirName: String, id: String, displayName: String) throws {
        let bundle = petsDir.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o755))]
        )
        let fw = 32
        let fh = 32
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: fw * 8,
            height: fh * 9,
            bitsPerComponent: 8,
            bytesPerRow: fw * 8 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.6, blue: 0.8, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: fw * 8, height: fh * 9))
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(
            bundle.appendingPathComponent("spritesheet.png") as CFURL,
            "public.png" as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))

        var anims: [String: Any] = [:]
        for anim in PetAnimationName.allCases {
            anims[anim.rawValue] = ["row": anim.expectedRow, "frames": 2]
        }
        let manifest: [String: Any] = [
            "id": id,
            "displayName": displayName,
            "spritesheetPath": "spritesheet.png",
            "frame": ["width": fw, "height": fh],
            "fps": 8,
            "animations": anims
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: bundle.appendingPathComponent("pet.json"))
    }

    // MARK: - BubbleStyle Unified Orange Compatibility & Codable Resilience

    @Test("BubbleStyle resolves legacy default, missing, null, snake_case, and unknown inputs uniformly to .orange")
    func testBubbleStyleParsingAndCodable() throws {
        #expect(StageConfig.default.bubbleStyle == .orange)

        #expect(BubbleStyle(fuzzy: nil) == .orange)
        #expect(BubbleStyle(fuzzy: "") == .orange)
        #expect(BubbleStyle(fuzzy: "default") == .orange)
        #expect(BubbleStyle(fuzzy: "  DEFAULT  ") == .orange)
        #expect(BubbleStyle(fuzzy: "unknown-theme") == .orange)
        #expect(BubbleStyle(fuzzy: "orange") == .orange)
        #expect(BubbleStyle(fuzzy: "  OrAnGe ") == .orange)

        let missingCfg = try JSONDecoder().decode(StageConfig.self, from: Data(#"{"schemaVersion":2}"#.utf8))
        #expect(missingCfg.bubbleStyle == .orange)

        for rawJSON in [
            #"{"schemaVersion":2,"bubbleStyle":null}"#,
            #"{"schemaVersion":2,"bubbleStyle":""}"#,
            #"{"schemaVersion":2,"bubbleStyle":"default"}"#,
            #"{"schemaVersion":2,"bubble_style":"default"}"#,
            #"{"schemaVersion":2,"bubbleStyle":"purple"}"#,
            #"{"schemaVersion":2,"bubbleStyle":123}"#,
            #"{"schemaVersion":2,"bubbleStyle":true}"#
        ] {
            let decoded = try JSONDecoder().decode(StageConfig.self, from: Data(rawJSON.utf8))
            #expect(decoded.bubbleStyle == .orange)
        }

        let orangeCfg = try JSONDecoder().decode(
            StageConfig.self,
            from: Data(#"{"schemaVersion":2,"bubbleStyle":"ORANGE"}"#.utf8)
        )
        #expect(orangeCfg.bubbleStyle == .orange)
        let reencoded = try JSONEncoder().encode(orangeCfg)
        let roundTrip = try JSONDecoder().decode(StageConfig.self, from: reencoded)
        #expect(roundTrip.bubbleStyle == .orange)
    }

    // MARK: - ConfigStore Compatibility, Non-Rewriting Read & SettingsReducer Sync

    @Test("Legacy bubbleStyle keys resolve to .orange without proactively rewriting v2 user files, preserve unknown keys, and sync to SettingsReducer")
    func testBubbleStylePersistenceAndReducerSync() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cfgURL = tmp.appendingPathComponent("config.json")

        // Existing v2 file with legacy `"bubbleStyle":"default"` MUST resolve to `.orange` without rewriting on read.
        let v2LegacyDefaultRaw = Data(#"{"schemaVersion":2,"bubbleStyle":"default","customFutureKey":"keep"}"#.utf8)
        try v2LegacyDefaultRaw.write(to: cfgURL)
        #expect(chmod(cfgURL.path, 0o600) == 0)

        let store1 = ConfigStore(fileURL: cfgURL)
        let loaded = store1.loadResult()
        #expect(loaded.error == nil)
        #expect(loaded.config.bubbleStyle == .orange)
        #expect(loaded.config.unknownFields["customFutureKey"] == .string("keep"))
        #expect(try Data(contentsOf: cfgURL) == v2LegacyDefaultRaw)

        let migratedNoop = store1.loadAndMigrateIfNeeded()
        #expect(!migratedNoop.didMigrate)
        #expect(migratedNoop.config.bubbleStyle == .orange)
        #expect(try Data(contentsOf: cfgURL) == v2LegacyDefaultRaw)

        let sanitized = loaded.config.jsonObject(sanitized: true)
        #expect(sanitized["bubbleStyle"] as? String == "orange")
        #expect(sanitized["bubble_style"] as? String == "orange")

        // Verify SettingsReducer stays unified at `.orange` even when given a legacy `.default` config value.
        var viewState = SettingsViewState()
        #expect(viewState.bubbleStyle == .orange)
        var legacyCfg = loaded.config
        legacyCfg.bubbleStyle = .default
        #expect(legacyCfg.bubbleStyle == .orange)
        SettingsReducer.reduce(
            state: &viewState,
            action: .syncData(
                snapshot: nil,
                config: legacyCfg,
                configRevision: loaded.revision,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_179_000_000,
                orcaAppInstalled: false
            )
        )
        #expect(viewState.bubbleStyle == .orange)

        // Snake-case, default, unknown, and wrong-typed values via StageConfigPatch all stay `.orange`.
        let snakeDefault = StageConfigPatch.fromJSONObject(["bubble_style": "default"]).apply(to: .default)
        #expect(snakeDefault.bubbleStyle == .orange)
        let snakeOrange = StageConfigPatch.fromJSONObject(["bubble_style": "orange"]).apply(to: .default)
        #expect(snakeOrange.bubbleStyle == .orange)
        let unknownFallback = StageConfigPatch.fromJSONObject(["bubbleStyle": "neon"]).apply(to: snakeOrange)
        #expect(unknownFallback.bubbleStyle == .orange)
        let nonStringFallback = StageConfigPatch.fromJSONObject(["bubble_style": 42]).apply(to: snakeOrange)
        #expect(nonStringFallback.bubbleStyle == .orange)

        // Legacy v1 file missing bubbleStyle also resolves to `.orange` and preserves unknown keys.
        let v1URL = tmp.appendingPathComponent("config-v1.json")
        let v1Raw = Data(#"{"hostMode":"hosts","customFutureKey":"keep-v1"}"#.utf8)
        try v1Raw.write(to: v1URL)
        #expect(chmod(v1URL.path, 0o600) == 0)
        let v1Mig = ConfigStore(fileURL: v1URL).loadAndMigrateIfNeeded()
        #expect(v1Mig.config.bubbleStyle == .orange)
        #expect(v1Mig.config.unknownFields["customFutureKey"] == .string("keep-v1"))
    }

    // MARK: - Open-Source Portability (0 / 1 / N Bots, Rename, No Orca, Missing Pack, Legacy)

    @Test("Roster adapts cleanly to 0, 1, multiple bots, renames, no Orca, missing packs, and legacy config")
    func testRosterGeneralPortability() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        // 0 Bots (missing Orca directory)
        let missingDir = tmp.appendingPathComponent("no-orca-bots", isDirectory: true)
        let noOrcaRegistry = BotRegistry(botsDirectory: missingDir, scanImmediately: true)
        #expect(noOrcaRegistry.orcaNamedBotProfiles(config: .default).isEmpty)

        var emptyState = SettingsViewState()
        SettingsReducer.reduce(
            state: &emptyState,
            action: .syncData(
                snapshot: nil,
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_179_000_000,
                orcaAppInstalled: false,
                orcaBotRoster: []
            )
        )
        #expect(emptyState.orcaCard == nil)
        #expect(emptyState.bubbleStyle == .orange)

        // 0 Bots (empty directory)
        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try fm.createDirectory(at: botsDir, withIntermediateDirectories: true)
        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        #expect(registry.orcaNamedBotProfiles(config: .default).isEmpty)

        // 1 Bot
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        try writePetPack(in: petsDir, dirName: "sample-a.codex-pet", id: "sample-a", displayName: "Sample A")
        try writeBotManifest(in: botsDir, slug: "companion-one", name: "Companion One")
        registry.reloadFromDisk()
        var cfg = StageConfig.default.settingOrcaBotPet(for: "orca:companion-one", to: "sample-a")
        let oneList = registry.orcaNamedBotProfiles(config: cfg)
        #expect(oneList.map(\.id) == ["orca:companion-one"])
        #expect(oneList[0].displayName == "Companion One")
        #expect(oneList[0].petPackId == "sample-a")

        // Rename bot in bot.json -> displayName updates, bound pet stays attached via stable slug.
        try writeBotManifest(in: botsDir, slug: "companion-one", name: "Companion Renamed")
        registry.reloadFromDisk()
        let renamedList = registry.orcaNamedBotProfiles(config: cfg)
        #expect(renamedList.map(\.id) == ["orca:companion-one"])
        #expect(renamedList[0].displayName == "Companion Renamed")
        #expect(renamedList[0].petPackId == "sample-a")

        // Blank display name safely falls back to humanized slug.
        try writeBotManifest(in: botsDir, slug: "companion-one", name: "   ")
        registry.reloadFromDisk()
        #expect(registry.orcaNamedBotProfiles(config: cfg)[0].displayName == "Companion One")

        // Multiple bots (3) with one legacy bare key and one missing pack.
        try writeBotManifest(in: botsDir, slug: "companion-two", name: "Companion Two")
        try writeBotManifest(in: botsDir, slug: "companion-three", name: "Companion Three")
        cfg.botPets["companion-two"] = "legacy-missing-pack"
        cfg = cfg.settingOrcaBotPet(for: "orca:companion-three", to: PetResolver.proceduralPackToken)
        registry.reloadFromDisk()

        let resolver = PetResolver(discovery: PetAssetLoader.discoverAll(in: [petsDir]))
        let multi = registry.orcaNamedBotProfiles(config: cfg)
        #expect(multi.count == 3)

        let resOne = resolver.resolveOrcaBot(for: multi.first { $0.id == "orca:companion-one" }!, config: cfg)
        let resTwo = resolver.resolveOrcaBot(for: multi.first { $0.id == "orca:companion-two" }!, config: cfg)
        let resThree = resolver.resolveOrcaBot(for: multi.first { $0.id == "orca:companion-three" }!, config: cfg)
        #expect(resOne.assignedPetPackId == "sample-a" && !resOne.isSelectedPackMissing)
        #expect(resTwo.isProcedural && resTwo.isSelectedPackMissing && resTwo.selectedPetPackId == "legacy-missing-pack")
        #expect(resThree.isProcedural && !resThree.isSelectedPackMissing)
    }
}
