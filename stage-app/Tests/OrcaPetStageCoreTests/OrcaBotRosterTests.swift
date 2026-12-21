import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
@testable import OrcaPetStageCore

@Suite("Dynamic Orca Bot Roster, Namespace Isolation & Skin Binding Tests")
struct OrcaBotRosterTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-bot-roster-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func writeBotManifest(
        in botsDir: URL,
        slug: String,
        payload: [String: Any],
        dirMode: mode_t = 0o755,
        mode: mode_t = 0o644
    ) throws -> URL {
        let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o755))]
        )
        let url = dir.appendingPathComponent("bot.json")
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: url)
        #expect(chmod(url.path, mode) == 0)
        #expect(chmod(dir.path, dirMode) == 0)
        return url
    }

    private func writeUserPetBundle(
        in parentDir: URL,
        dirName: String,
        id: String,
        displayName: String,
        color: BotRGB = BotRGB(hex: 0x4A90E2)
    ) throws -> URL {
        let bundle = parentDir.appendingPathComponent(dirName, isDirectory: true)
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
        ctx.setFillColor(CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: fw * 8, height: fh * 9))
        let img = try #require(ctx.makeImage())
        let pngURL = bundle.appendingPathComponent("spritesheet.png")
        let dest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil))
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
        return bundle
    }

    // MARK: - 1. Dynamic Roster Discovery (Multiple Bots, Inactive Bots, Minimal Public Fields, Safety Filters)

    @Test("Discovers all valid bots including inactive ones, ignores private bot.json fields, and filters unsafe or non-bot dirs")
    func testDynamicRosterMinimalFieldsAndFilters() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try fm.createDirectory(at: botsDir, withIntermediateDirectories: true)
        #expect(chmod(botsDir.path, 0o755) == 0)

        // Create multiple synthetic bots mirroring generic bot.json metadata (UUID id, nullable avatarColor, ignored private fields).
        let slugs = ["alpha", "beta", "gamma", "delta", "epsilon"]
        for (idx, slug) in slugs.enumerated() {
            let color: Any = (idx == 0) ? "#3399CC" : NSNull()
            let dirMode: mode_t = (idx % 2 == 0) ? 0o755 : 0o700
            let fileMode: mode_t = (idx % 2 == 0) ? 0o644 : 0o600
            _ = try writeBotManifest(in: botsDir, slug: slug, payload: [
                "id": UUID().uuidString.lowercased(),
                "name": "Bot \(slug.capitalized)\n",
                "avatarColor": color,
                "avatar": "default",
                "avatarOutfit": "casual",
                "avatarRevision": 1,
                "agent": "do-not-read-model-secret",
                "members": ["private-member"],
                "transcript": "do-not-read-chat-secret"
            ], dirMode: dirMode, mode: fileMode)
        }

        // Distractors that MUST be excluded.
        _ = try writeBotManifest(in: botsDir, slug: "group-chat", payload: ["name": "Group Should Skip"])
        _ = try writeBotManifest(in: botsDir, slug: "stage-guide", payload: ["name": "Guide Should Skip"])
        try fm.createDirectory(at: botsDir.appendingPathComponent("non-bot-assets", isDirectory: true), withIntermediateDirectories: true)

        // Symlinked bot directory must be rejected.
        let outsideBot = tmp.appendingPathComponent("outside-bot", isDirectory: true)
        _ = try writeBotManifest(in: tmp, slug: "outside-bot", payload: ["name": "Outside Bot"])
        try fm.createSymbolicLink(at: botsDir.appendingPathComponent("symlink-bot"), withDestinationURL: outsideBot)

        // Symlinked bot.json must be rejected.
        let symManifestDir = botsDir.appendingPathComponent("sym-manifest", isDirectory: true)
        try fm.createDirectory(at: symManifestDir, withIntermediateDirectories: true)
        #expect(chmod(symManifestDir.path, 0o755) == 0)
        try fm.createSymbolicLink(
            at: symManifestDir.appendingPathComponent("bot.json"),
            withDestinationURL: outsideBot.appendingPathComponent("bot.json")
        )

        // Oversized bot.json (> 256 KiB) must be skipped safely.
        let bigDir = botsDir.appendingPathComponent("huge-bot", isDirectory: true)
        try fm.createDirectory(at: bigDir, withIntermediateDirectories: true)
        #expect(chmod(bigDir.path, 0o755) == 0)
        let hugeURL = bigDir.appendingPathComponent("bot.json")
        let hugeData = Data(("{\"name\":\"Huge\",\"pad\":\"" + String(repeating: "x", count: 300_000) + "\"}").utf8)
        try hugeData.write(to: hugeURL)
        #expect(chmod(hugeURL.path, 0o644) == 0)

        // Hardlinked bot.json (nlink > 1) must be skipped safely.
        let hlDir = botsDir.appendingPathComponent("hardlink-bot", isDirectory: true)
        try fm.createDirectory(at: hlDir, withIntermediateDirectories: true)
        #expect(chmod(hlDir.path, 0o755) == 0)
        let origFile = outsideBot.appendingPathComponent("bot.json")
        let hlDest = hlDir.appendingPathComponent("bot.json")
        #expect(link(origFile.path, hlDest.path) == 0)

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let profiles = registry.orcaNamedBotProfiles(config: .default)
        #expect(profiles.count == slugs.count)
        #expect(Set(profiles.map(\.id)) == Set(slugs.map { "orca:\($0)" }))

        let alpha = try #require(profiles.first { $0.id == "orca:alpha" })
        #expect(alpha.displayName == "Bot Alpha")
        #expect(alpha.accentColorHex == "#3399CC")
        #expect(alpha.source == "filesystem")

        // Ensure private fields never surface in displayName or id or source.
        for p in profiles {
            #expect(!p.displayName.contains("do-not-read"))
            #expect(!p.displayName.contains("\n"))
            #expect(!p.id.contains("group-"))
            #expect(!p.id.contains("stage-guide"))
        }

        // SettingsReducer builds OrcaCardViewState even when Snapshot is nil (inactive bots, never opened chat).
        let rosterItems = profiles.map { profile in
            OrcaBotRosterItem(
                botId: profile.id,
                displayName: profile.displayName,
                accentColorHex: profile.accentColorHex,
                assignedPetPackId: "procedural-\(profile.id)",
                assignedPetName: profile.displayName,
                isProcedural: true,
                source: profile.source
            )
        }
        var state = SettingsViewState()
        SettingsReducer.reduce(
            state: &state,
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
                orcaBotRoster: rosterItems
            )
        )
        let orcaCard = try #require(state.orcaCard)
        #expect(orcaCard.roster.count == slugs.count)
        #expect(orcaCard.roster.allSatisfy { !$0.isActive && $0.urgency == .idle && $0.activeSessionCount == 0 })
    }

    @Test("BotRegistry enforces 0o022 trusted-file permission boundaries while accepting standard 0755/0644 installs")
    func testTrustedFilePermissionBoundariesAndNormalInstalls() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try fm.createDirectory(at: botsDir, withIntermediateDirectories: true)
        #expect(chmod(botsDir.path, 0o755) == 0)

        // 1) Normal install permissions (0755/0644), read-only (0755/0444), and private (0700/0600) MUST load without chmod.
        let standardManifest = try writeBotManifest(
            in: botsDir,
            slug: "standard-bot",
            payload: ["name": "Standard Bot", "avatarColor": "#4488CC"],
            dirMode: 0o755,
            mode: 0o644
        )
        _ = try writeBotManifest(
            in: botsDir,
            slug: "readonly-bot",
            payload: ["name": "Readonly Bot"],
            dirMode: 0o755,
            mode: 0o444
        )
        _ = try writeBotManifest(
            in: botsDir,
            slug: "private-bot",
            payload: ["name": "Private Bot"],
            dirMode: 0o700,
            mode: 0o600
        )

        // 2) Group-writable and other-writable bot.json files MUST be rejected while healthy siblings still load.
        _ = try writeBotManifest(in: botsDir, slug: "gw-file-664", payload: ["name": "GW 664"], dirMode: 0o755, mode: 0o664)
        _ = try writeBotManifest(in: botsDir, slug: "gw-file-620", payload: ["name": "GW 620"], dirMode: 0o700, mode: 0o620)
        _ = try writeBotManifest(in: botsDir, slug: "ow-file-666", payload: ["name": "OW 666"], dirMode: 0o755, mode: 0o666)
        _ = try writeBotManifest(in: botsDir, slug: "ow-file-602", payload: ["name": "OW 602"], dirMode: 0o700, mode: 0o602)

        // 3) Group-writable and other-writable bot subdirectories MUST be rejected even if bot.json is 0600.
        _ = try writeBotManifest(in: botsDir, slug: "gw-dir-775", payload: ["name": "GW Dir"], dirMode: 0o775, mode: 0o600)
        _ = try writeBotManifest(in: botsDir, slug: "gw-dir-720", payload: ["name": "GW Dir 720"], dirMode: 0o720, mode: 0o600)
        _ = try writeBotManifest(in: botsDir, slug: "ow-dir-777", payload: ["name": "OW Dir"], dirMode: 0o777, mode: 0o600)
        _ = try writeBotManifest(in: botsDir, slug: "ow-dir-702", payload: ["name": "OW Dir 702"], dirMode: 0o702, mode: 0o600)

        // 4) Non-regular bot.json (directory) MUST be skipped safely.
        let dirAsJsonBot = botsDir.appendingPathComponent("dir-manifest", isDirectory: true)
        try fm.createDirectory(at: dirAsJsonBot.appendingPathComponent("bot.json", isDirectory: true), withIntermediateDirectories: true)
        #expect(chmod(dirAsJsonBot.path, 0o755) == 0)

        // 5) Deeply nested JSON (> 32 levels) MUST NOT crash and falls back cleanly to slug display name.
        let deepDir = botsDir.appendingPathComponent("deep-bot", isDirectory: true)
        try fm.createDirectory(at: deepDir, withIntermediateDirectories: true)
        let deepPayload = String(repeating: "[", count: 64) + String(repeating: "]", count: 64)
        let deepURL = deepDir.appendingPathComponent("bot.json")
        try Data(deepPayload.utf8).write(to: deepURL)
        #expect(chmod(deepURL.path, 0o644) == 0)
        #expect(chmod(deepDir.path, 0o755) == 0)

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let discoveredIds = Set(registry.orcaNamedBotProfiles(config: .default).map(\.id))
        #expect(discoveredIds == Set([
            "orca:standard-bot",
            "orca:readonly-bot",
            "orca:private-bot",
            "orca:deep-bot"
        ]))
        let standardProfile = try #require(registry.orcaNamedBotProfiles(config: .default).first { $0.id == "orca:standard-bot" })
        #expect(standardProfile.displayName == "Standard Bot")
        #expect(standardProfile.accentColorHex == "#4488CC")
        let deepProfile = try #require(registry.orcaNamedBotProfiles(config: .default).first { $0.id == "orca:deep-bot" })
        #expect(deepProfile.displayName == "Deep Bot")

        // Scanning MUST NOT mutate permissions on normal 0755/0644 installations.
        var rootSt = stat()
        #expect(stat(botsDir.path, &rootSt) == 0)
        #expect((rootSt.st_mode & 0o777) == 0o755)
        var fileSt = stat()
        #expect(stat(standardManifest.path, &fileSt) == 0)
        #expect((fileSt.st_mode & 0o777) == 0o644)

        // 6) Group-writable or world-writable botsDirectory root MUST reject the entire directory, and recover once fixed.
        #expect(chmod(botsDir.path, 0o775) == 0)
        #expect(registry.reloadFromDisk().isEmpty)
        #expect(registry.orcaNamedBotProfiles(config: .default).isEmpty)

        #expect(chmod(botsDir.path, 0o777) == 0)
        #expect(registry.reloadFromDisk().isEmpty)

        #expect(chmod(botsDir.path, 0o755) == 0)
        #expect(registry.reloadFromDisk().count == 4)

        // 7) Symlinked botsDirectory root MUST be rejected.
        let symRoot = tmp.appendingPathComponent("bots-symlink", isDirectory: true)
        try fm.createSymbolicLink(at: symRoot, withDestinationURL: botsDir)
        let symRegistry = BotRegistry(botsDirectory: symRoot, scanImmediately: true)
        #expect(symRegistry.discoveredProfiles().isEmpty)
        #expect(symRegistry.orcaNamedBotProfiles(config: .default).isEmpty)

        // 8) Ownership mismatch (expectedUID != file owner) MUST reject botsDirectory.
        let mismatchedUID: uid_t = (getuid() == 0) ? 1 : 0
        let wrongOwnerRegistry = BotRegistry(botsDirectory: botsDir, expectedUID: mismatchedUID, scanImmediately: true)
        #expect(wrongOwnerRegistry.discoveredProfiles().isEmpty)
        #expect(wrongOwnerRegistry.orcaNamedBotProfiles(config: .default).isEmpty)
    }

    // MARK: - 2. Legacy Config Compatibility & Harness Namespace Isolation

    @Test("Reads legacy bare botPets/botColors, migrates on write, avoids dutyBot double-prefix, and never cross-wires harness keys")
    func testLegacyConfigCompatibilityAndHarnessIsolation() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        _ = try writeBotManifest(in: botsDir, slug: "alpha", payload: ["name": "Alpha"])
        _ = try writeUserPetBundle(in: petsDir, dirName: "alpha-pack.codex-pet", id: "alpha-pack", displayName: "Alpha Pack")
        _ = try writeUserPetBundle(in: petsDir, dirName: "beta-pack.codex-pet", id: "beta-pack", displayName: "Beta Pack")
        _ = try writeUserPetBundle(in: petsDir, dirName: "harness-pack.codex-pet", id: "harness-pack", displayName: "Harness Pack")

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let discovery = PetAssetLoader.discoverAll(in: [petsDir])
        let resolver = PetResolver(discovery: discovery)

        var legacyCfg = StageConfig.default
        legacyCfg.botPets["alpha"] = "alpha-pack"
        legacyCfg.botColors["alpha"] = "#11AA22"
        legacyCfg.botPets["codex"] = "harness-pack"
        legacyCfg.botColors["codex"] = "#FF0000"
        legacyCfg.dutyBot = "orca:alpha"

        // Legacy bare key works for non-harness Orca bot.
        #expect(legacyCfg.selectedOrcaBotPet(for: "alpha") == "alpha-pack")
        #expect(legacyCfg.selectedOrcaBotPet(for: "orca:alpha") == "alpha-pack")
        #expect(legacyCfg.selectedOrcaBotColor(for: "orca:alpha") == "#11AA22")

        // dutyBot "orca:alpha" must NOT double-prefix to "orca:orca:alpha".
        let named = registry.orcaNamedBotProfiles(config: legacyCfg)
        #expect(named.map(\.id) == ["orca:alpha"])
        #expect(named[0].petPackId == "alpha-pack")
        #expect(named[0].accentColorHex == "#11AA22")

        // Orca bot named "codex" MUST NOT inherit HarnessID.codex's bare skin or color.
        #expect(legacyCfg.selectedOrcaBotPet(for: "orca:codex") == nil)
        #expect(legacyCfg.selectedOrcaBotColor(for: "orca:codex") == nil)
        let orcaCodexProfile = registry.profile(for: "orca:codex", config: legacyCfg)
        #expect(orcaCodexProfile.id == "orca:codex")
        #expect(orcaCodexProfile.petPackId == nil)
        #expect(orcaCodexProfile.accentColorHex != "#FF0000")

        // Updating orca:codex writes ONLY "orca:codex" and leaves bare "codex" untouched.
        let updatedCodexCfg = legacyCfg.settingOrcaBotPet(for: "orca:codex", to: "beta-pack")
        #expect(updatedCodexCfg.botPets["codex"] == "harness-pack")
        #expect(updatedCodexCfg.botPets["orca:codex"] == "beta-pack")
        #expect(resolver.resolvePack(for: registry.profile(for: "orca:codex", config: updatedCodexCfg), config: updatedCodexCfg).id == "beta-pack")
        #expect(resolver.resolveHarness(for: .codex, config: updatedCodexCfg).assignedPetPackId == "harness-pack")

        // Updating non-harness "orca:alpha" writes canonical "orca:alpha" and cleans up stale bare "alpha".
        let updatedAlpha = legacyCfg.settingOrcaBotPet(for: "alpha", to: "beta-pack")
        #expect(updatedAlpha.botPets["orca:alpha"] == "beta-pack")
        #expect(updatedAlpha.botPets["alpha"] == nil)

        // Clearing "orca:alpha" removes BOTH canonical and stale legacy bare key so reload stays cleared.
        let clearedAlpha = legacyCfg.settingOrcaBotPet(for: "orca:alpha", to: nil)
        #expect(clearedAlpha.botPets["orca:alpha"] == nil)
        #expect(clearedAlpha.botPets["alpha"] == nil)
        #expect(clearedAlpha.selectedOrcaBotPet(for: "orca:alpha") == nil)

        // Duty bot with "orca:codex" stays cleanly "orca:codex" (never "orca:orca:codex") alongside discovered "orca:alpha".
        var codexDutyCfg = StageConfig.default
        codexDutyCfg.dutyBot = "orca:codex"
        let codexDutyNamed = registry.orcaNamedBotProfiles(config: codexDutyCfg)
        #expect(codexDutyNamed.map(\.id) == ["orca:alpha", "orca:codex"])
        #expect(!codexDutyNamed.contains { $0.id.contains("orca:orca:") })

        // Invalid / non-persistable IDs are safely ignored.
        #expect(legacyCfg.settingOrcaBotPet(for: "stage-guide", to: "alpha-pack").botPets["orca:stage-guide"] == nil)
        #expect(legacyCfg.settingOrcaBotPet(for: "group-room", to: "alpha-pack").botPets["orca:group-room"] == nil)
        #expect(legacyCfg.settingOrcaBotPet(for: "orca:a:b", to: "alpha-pack").botPets.count == legacyCfg.botPets.count)
    }

    // MARK: - 3. Two Bots Never Cross-Wire & Deduplicate Cleanly

    @Test("Two Orca bots bind independently without cross-wiring and deduplicate orca:<slug> vs bare slug")
    func testTwoBotsIndependentAndDeduplicated() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        _ = try writeBotManifest(in: botsDir, slug: "alpha", payload: ["name": "Alpha"])
        _ = try writeBotManifest(in: botsDir, slug: "beta", payload: ["name": "Beta"])
        _ = try writeUserPetBundle(in: petsDir, dirName: "sun.codex-pet", id: "sun-skin", displayName: "Sun Skin")
        _ = try writeUserPetBundle(in: petsDir, dirName: "moon.codex-pet", id: "moon-skin", displayName: "Moon Skin")

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        registry.registerRuntimeBot(id: "orca:alpha", displayName: "Alpha Runtime")
        let discovery = PetAssetLoader.discoverAll(in: [petsDir])
        let resolver = PetResolver(discovery: discovery)

        var cfg = StageConfig.default
            .settingOrcaBotPet(for: "orca:alpha", to: "sun-skin")
            .settingOrcaBotPet(for: "orca:beta", to: "moon-skin")

        // Deduplicated in both orcaNamedBotProfiles and allKnownProfiles.
        let named = registry.orcaNamedBotProfiles(config: cfg)
        #expect(named.map(\.id) == ["orca:alpha", "orca:beta"])
        let all = registry.allKnownProfiles(config: cfg)
        #expect(all.filter { $0.id.contains("alpha") }.count == 1)
        #expect(all.filter { $0.id.contains("beta") }.count == 1)

        // Independent resolution.
        let alphaRes = resolver.resolveOrcaBot(for: registry.profile(for: "orca:alpha", config: cfg), config: cfg)
        let betaRes = resolver.resolveOrcaBot(for: registry.profile(for: "orca:beta", config: cfg), config: cfg)
        #expect(alphaRes.assignedPetPackId == "sun-skin")
        #expect(betaRes.assignedPetPackId == "moon-skin")
        #expect(!alphaRes.isSelectedPackMissing)
        #expect(!betaRes.isSelectedPackMissing)

        // Changing alpha to procedural never affects beta.
        cfg = cfg.settingOrcaBotPet(for: "orca:alpha", to: PetResolver.proceduralPackToken)
        let alphaProc = resolver.resolveOrcaBot(for: registry.profile(for: "orca:alpha", config: cfg), config: cfg)
        let betaUnchanged = resolver.resolveOrcaBot(for: registry.profile(for: "orca:beta", config: cfg), config: cfg)
        #expect(alphaProc.isProcedural)
        #expect(!alphaProc.isSelectedPackMissing)
        #expect(betaUnchanged.assignedPetPackId == "moon-skin")
    }

    // MARK: - 4. SessionStore orca:<slug> vs Bare ID Mismatch Fix

    @Test("SessionStore resolves orca:<slug> SnapshotContext metadata for bare botNamespace and preserves precedence")
    func testSessionStoreOrcaNamespaceLookupFix() {
        let clock = ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)

        // StageController populates SnapshotContext with "orca:<slug>" keys.
        let context = SnapshotContext(
            orcaBotDisplayNames: [
                "orca:alpha": "Alpha Custom",
                "alpha": "Alpha Bare Shadow",
                "orca:beta": "Beta Custom"
            ],
            orcaBotAccentColors: [
                "orca:alpha": "#2288EE",
                "alpha": "#000000",
                "orca:beta": "#EE5588"
            ],
            orcaBotAssignedPacks: [
                "orca:alpha": PetPackAssignment(packId: "sun-skin", displayName: "Sun Skin", isProcedural: false),
                "alpha": PetPackAssignment(packId: "wrong-skin", displayName: "Wrong Skin", isProcedural: false),
                "gamma": PetPackAssignment(packId: "bare-skin", displayName: "Bare Skin", isProcedural: false)
            ]
        )

        // Events arrive with bare bot slug (plugin wire format) or namespaced "orca:<slug>".
        let evAlpha = Event(
            source: .orca,
            harness: .orca,
            eventId: "ev-a",
            occurredAtMs: clock.now().wallMs,
            state: .working,
            sessionId: "sess-a",
            bot: "alpha"
        )
        let evGamma = Event(
            source: .orca,
            harness: .orca,
            eventId: "ev-g",
            occurredAtMs: clock.now().wallMs,
            state: .asking,
            sessionId: "sess-g",
            bot: "orca:gamma"
        )
        _ = store.ingest(event: evAlpha, provenance: .authenticatedOrcaPlugin, context: context)
        _ = store.ingest(event: evGamma, provenance: .authenticatedOrcaPlugin, context: context)

        let snap = store.snapshot(context: context)
        let orca = snap.harnesses.first { $0.harness == .orca }
        let namedBots = orca?.namedBots ?? []
        #expect(namedBots.count == 2)

        // "orca:<slug>" wins over bare "<slug>" when both exist.
        let alphaSnap = namedBots.first { $0.botId == "alpha" }
        #expect(alphaSnap?.displayName == "Alpha Custom")
        #expect(alphaSnap?.accentColorHex == "#2288EE")
        #expect(alphaSnap?.assignedPetPackId == "sun-skin")
        #expect(alphaSnap?.assignedPetName == "Sun Skin")
        #expect(alphaSnap?.isProcedural == false)

        // Bare "<slug>" fallback still works when only bare key is supplied, and "orca:gamma" didn't mangle to "orca-gamma".
        let gammaSnap = namedBots.first { $0.botId == "gamma" }
        #expect(gammaSnap?.assignedPetPackId == "bare-skin")
        #expect(gammaSnap?.assignedPetName == "Bare Skin")
        #expect(gammaSnap?.urgency == .asking)

        // SessionKey and NamedBotSnapshot strip "orca:" cleanly instead of producing "orca-alpha".
        #expect(SessionKey(harness: .orca, sessionId: "s1", botNamespace: "orca:alpha").botNamespace == "alpha")
        #expect(SessionKey(harness: .orca, sessionId: "s1", botNamespace: "orca:alpha").entityId == "orca:alpha")
        let directNamed = NamedBotSnapshot(
            botId: "orca:alpha",
            displayName: "Alpha",
            accentColorHex: "#112233",
            urgency: .idle,
            badgeCount: 0,
            assignedPetPackId: "sun-skin",
            assignedPetName: "Sun Skin",
            isProcedural: false
        )
        #expect(directNamed.botId == "alpha")

        // Legacy sync and workspace.changed strip "orca:" cleanly without mangling into "orca-delta".
        _ = store.applyWorkspaceChanged(
            LegacyWorkspaceChangedPayload(source: .orca, bot: "orca:delta", occurredAtMs: clock.now().wallMs, provenance: .authenticatedOrcaPlugin),
            context: context
        )
        #expect(store.focusedBotForOrca() == "delta")

        _ = store.applySync(
            LegacySyncPayload(
                source: .orca,
                focusedBot: "orca:alpha",
                focusedBotProvided: true,
                engagedBots: ["orca:alpha": clock.now().wallMs],
                entries: [LegacySyncEntry(bot: "orca:beta", displayName: "Beta Sync", state: .working, sessionId: "sync-b", occurredAtMs: clock.now().wallMs)],
                occurredAtMs: clock.now().wallMs,
                provenance: .authenticatedOrcaPlugin
            ),
            context: context
        )
        #expect(store.focusedBotForOrca() == "alpha")
        let afterSync = store.snapshot(context: context)
        let betaSnap = afterSync.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "beta" }
        #expect(betaSnap?.displayName == "Beta Custom")
        #expect(betaSnap?.accentColorHex == "#EE5588")

        // hasAskingForTargetLocked handles "orca:gamma" properly when checking speech overlay suppression.
        _ = store.applySpeechOverlay(target: .orcaBot(botId: "orca:gamma"), isSpeaking: true, utteranceId: "u-1", durationMs: 5_000, context: context)
        #expect(store.speechOverlay(for: .orcaBot(botId: "orca:gamma"))?.suppressedByAsking == true)
    }

    // MARK: - 5. Persistence Across Restart & Unknown/Corrupt Config Protection

    @Test("Independent bot bindings persist cleanly across restart without losing unknown fields")
    func testPersistenceAcrossRestart() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        let cfgURL = tmp.appendingPathComponent("config.json")
        _ = try writeBotManifest(in: botsDir, slug: "alpha", payload: ["name": "Alpha"])
        _ = try writeBotManifest(in: botsDir, slug: "beta", payload: ["name": "Beta"])
        _ = try writeUserPetBundle(in: petsDir, dirName: "sun.codex-pet", id: "sun-skin", displayName: "Sun Skin")
        _ = try writeUserPetBundle(in: petsDir, dirName: "moon.codex-pet", id: "moon-skin", displayName: "Moon Skin")

        let initialRaw = Data(#"{"schemaVersion":2,"futureKey":"keep-me","botPets":{"alpha":"sun-skin"}}"#.utf8)
        try initialRaw.write(to: cfgURL)
        #expect(chmod(cfgURL.path, 0o600) == 0)

        let store1 = ConfigStore(fileURL: cfgURL, orcaBotsDirectory: botsDir)
        _ = try store1.update { cfg in
            cfg = cfg.settingOrcaBotPet(for: "orca:beta", to: "moon-skin")
        }

        // Simulate full app restart with brand-new ConfigStore / BotRegistry / PetResolver.
        let store2 = ConfigStore(fileURL: cfgURL, orcaBotsDirectory: botsDir)
        let registry2 = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let resolver2 = PetResolver(discovery: PetAssetLoader.discoverAll(in: [petsDir]))
        let reloaded = store2.loadResult()
        #expect(reloaded.error == nil)
        #expect(reloaded.config.unknownFields["futureKey"] == .string("keep-me"))
        #expect(reloaded.config.selectedOrcaBotPet(for: "orca:alpha") == "sun-skin")
        #expect(reloaded.config.selectedOrcaBotPet(for: "orca:beta") == "moon-skin")
        #expect(resolver2.resolveOrcaBot(for: registry2.profile(for: "orca:alpha", config: reloaded.config), config: reloaded.config).assignedPetPackId == "sun-skin")
        #expect(resolver2.resolveOrcaBot(for: registry2.profile(for: "orca:beta", config: reloaded.config), config: reloaded.config).assignedPetPackId == "moon-skin")

        // Corrupt/future-version config must refuse overwrite and keep last valid binding in memory.
        let futureRaw = Data(#"{"schemaVersion":99,"botPets":{"orca:alpha":"future-pack"}}"#.utf8)
        try futureRaw.write(to: cfgURL)
        #expect(chmod(cfgURL.path, 0o600) == 0)
        let futureLoad = store2.loadResult()
        #expect(futureLoad.usedLastValidFallback)
        #expect(futureLoad.config.selectedOrcaBotPet(for: "orca:alpha") == "sun-skin")
        let updateFailed = (try? store2.update { cfg in
            cfg = cfg.settingOrcaBotPet(for: "orca:alpha", to: "moon-skin")
        }) == nil
        #expect(updateFailed)
        #expect(try Data(contentsOf: cfgURL) == futureRaw)
    }

    // MARK: - 6. Unknown Appearance & Disconnect Safe Fallback

    @Test("Unknown/missing explicit appearance falls back safely to procedural without borrowing other packs or wiping saved ID")
    func testUnknownAppearanceAndDisconnectFallback() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        _ = try writeBotManifest(in: botsDir, slug: "alpha", payload: ["name": "Alpha"])
        _ = try writeUserPetBundle(in: petsDir, dirName: "other.codex-pet", id: "other-skin", displayName: "Other Skin")

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let resolver = PetResolver(discovery: PetAssetLoader.discoverAll(in: [petsDir]))

        for missingId in ["deleted-pack", "model:missing-model", "preinstalled:missing"] {
            let cfg = StageConfig.default.settingOrcaBotPet(for: "orca:alpha", to: missingId)
            let profile = registry.profile(for: "orca:alpha", config: cfg)
            let res = resolver.resolveOrcaBot(for: profile, config: cfg)
            #expect(res.isProcedural)
            #expect(res.isSelectedPackMissing)
            #expect(res.fallbackReason == "selected_pack_unavailable")
            #expect(res.assignedPetPackId != "other-skin")
            #expect(res.pack.frame(for: .idle, index: 0) != nil)
            // Saved config retains the user's choice until explicitly changed.
            #expect(cfg.selectedOrcaBotPet(for: "orca:alpha") == missingId)
        }

        // Disconnected / missing bots directory returns empty roster safely without crashing or mutating config.
        let missingBotsDir = tmp.appendingPathComponent("does-not-exist", isDirectory: true)
        let offlineRegistry = BotRegistry(botsDirectory: missingBotsDir, scanImmediately: true)
        #expect(offlineRegistry.discoveredProfiles().isEmpty)
        let savedCfg = StageConfig.default.settingOrcaBotPet(for: "orca:alpha", to: "other-skin")
        let retained = offlineRegistry.orcaNamedBotProfiles(config: savedCfg)
        #expect(retained.count == 1)
        #expect(retained[0].id == "orca:alpha")
        #expect(retained[0].petPackId == "other-skin")
        #expect(retained[0].source == "config")

        // buildOrcaBotSkinOptions marks selected pack cleanly and exposes auto/procedural + installed packs.
        let options = SettingsReducer.buildOrcaBotSkinOptions(
            selectedPackId: "other-skin",
            autoResolvedPetName: "Other Skin",
            discoveredPacks: [
                SettingsSkinDescriptor(id: "other-skin", displayName: "Other Skin", isPreinstalled: false),
                SettingsSkinDescriptor(id: "model:shared", displayName: "Shared Model", isPreinstalled: true, modelAssetId: "shared")
            ],
            language: .en
        )
        #expect(options.contains { $0.id == "auto" })
        #expect(options.contains { $0.id == "procedural" })
        #expect(options.first { $0.packIdForIntent == "other-skin" }?.isSelected == true)
        #expect(options.first { $0.packIdForIntent == "model:shared" }?.isSelected == false)
    }

    @Test("Unmatched auto Orca bots stay procedural instead of hash-borrowing another bot's user skin")
    func testUnmatchedAutoBotsDoNotBorrowOtherBotsUserPack() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        for slug in ["alpha", "beta", "delta", "epsilon", "eta", "iota", "theta", "zeta"] {
            _ = try writeBotManifest(in: botsDir, slug: slug, payload: ["name": slug.capitalized])
        }
        _ = try writeUserPetBundle(in: petsDir, dirName: "alpha", id: "alpha", displayName: "Alpha Red")
        _ = try writeUserPetBundle(in: petsDir, dirName: "generic-beta-skin", id: "generic-beta-skin", displayName: "Generic Blue")

        let cfg = StageConfig.default.settingOrcaBotPet(for: "orca:beta", to: "generic-beta-skin")
        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let resolver = PetResolver(discovery: PetAssetLoader.discoverAll(in: [petsDir]))

        let alphaRes = resolver.resolveOrcaBot(for: registry.profile(for: "orca:alpha", config: cfg), config: cfg)
        #expect(alphaRes.assignedPetPackId == "alpha")
        #expect(!alphaRes.isProcedural)

        let betaRes = resolver.resolveOrcaBot(for: registry.profile(for: "orca:beta", config: cfg), config: cfg)
        #expect(betaRes.assignedPetPackId == "generic-beta-skin")
        #expect(!betaRes.isProcedural)

        for unmatched in ["delta", "epsilon", "eta", "iota", "theta", "zeta"] {
            let res = resolver.resolveOrcaBot(for: registry.profile(for: "orca:\(unmatched)", config: cfg), config: cfg)
            #expect(res.isProcedural, "Unmatched bot \(unmatched) should remain procedural")
            #expect(res.assignedPetPackId != "generic-beta-skin")
            #expect(res.assignedPetPackId != "alpha")
        }
    }
}
