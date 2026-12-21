import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Harness Catalog, Asset Security & Badge Spec Tests")
struct CatalogTests {

    // MARK: - Temporary Fixture Helpers (100% Original Geometric Data)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-catalog-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func findExecutable(_ name: String) -> String? {
        let candidates = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    private func runTool(_ executable: String, args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let errPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(
                domain: "CatalogTests.Tool",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "\(executable) failed: \(errText)"]
            )
        }
    }

    private func writePNG(width: Int, height: Int, to url: URL, draw: (CGContext) -> Void) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "CatalogTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate CGContext"])
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        draw(ctx)
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "CatalogTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG"])
        }
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func nativeAnimationsJSON() -> [String: Any] {
        var anims: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout {
            anims[spec.key] = [
                "row": spec.row,
                "frames": spec.frameCount,
                "frameDurationsMs": Array(repeating: 120 + spec.row * 5, count: spec.frameCount)
            ]
        }
        return anims
    }

    /// Generates a 1536×3990 (8×19 grid of 192×210 frames) lossless VP8L WebP containing distinct
    /// simple geometric blocks inside all 113 valid slots (and leaving the 39 unused slots transparent).
    private func createNativeLosslessWebP(to webpURL: URL, tintRGB: BotRGB, scratchDir: URL) throws {
        let cwebp = try #require(findExecutable("cwebp"), "cwebp (libwebp) is required for native WebP fixture tests")
        let pngURL = scratchDir.appendingPathComponent("geom-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: pngURL) }

        let fw = PetAssetLoader.nativePhysicalFrameWidth
        let fh = PetAssetLoader.nativePhysicalFrameHeight
        let sheetW = PetAssetLoader.nativeSheetWidth
        let sheetH = PetAssetLoader.nativeSheetHeight

        try writePNG(width: sheetW, height: sheetH, to: pngURL) { ctx in
            // CoreGraphics uses bottom-left origin while CGImage.cropping uses top-left origin.
            for spec in PetAssetLoader.native19RowLayout {
                for col in 0..<spec.frameCount {
                    let topLeftY = spec.row * fh
                    let cgY = sheetH - topLeftY - fh
                    let baseX = col * fw

                    let r = min(1.0, max(0.0, tintRGB.r * 0.7 + Double(spec.row) / 28.0))
                    let g = min(1.0, max(0.0, tintRGB.g * 0.7 + Double(col) / 14.0))
                    let b = min(1.0, max(0.0, tintRGB.b * 0.7 + Double((spec.row + col) % 7) / 12.0))
                    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
                    ctx.fill(CGRect(x: baseX + 36, y: cgY + 36, width: 120, height: 138))

                    // Row/column-unique inner marker rectangle so cross-row mis-crops fail pixel checks.
                    ctx.setFillColor(CGColor(
                        srgbRed: spec.isExtended ? 0.95 : 0.15,
                        green: Double(col % 8) / 8.0,
                        blue: Double(spec.row % 19) / 19.0,
                        alpha: 1.0
                    ))
                    ctx.fill(CGRect(x: baseX + 60 + col * 4, y: cgY + 60 + spec.row * 3, width: 30, height: 30))
                }
            }
        }

        try runTool(cwebp, args: ["-lossless", "-z", "0", "-quiet", pngURL.path, "-o", webpURL.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: webpURL.path)
    }

    private func writePreinstalledFixturePack(
        root: URL,
        harness: HarnessID,
        baseWebP: URL,
        accentColor: String? = nil,
        outlineColor: String? = nil,
        overrideManifestId: String? = nil,
        overrideDisplayName: String? = nil,
        spritesheetPath: String = "spritesheet.webp",
        animationsOverride: [String: Any]? = nil,
        frameSize: (Int, Int)? = nil,
        metadataOverride: [String: Any]? = nil
    ) throws -> URL {
        let key = try #require(harness.integrationKey)
        let dir = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileManager.default.copyItem(at: baseWebP, to: dir.appendingPathComponent("spritesheet.webp"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("spritesheet.webp").path)

        var metadata: [String: Any] = metadataOverride ?? [
            "harness": harness.rawValue,
            "integrationKey": key,
            "logicalFrame": ["width": 64, "height": 70],
            "pixelScale": 3,
            "outlineColor": outlineColor ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
        ]
        if metadataOverride == nil, let accentColor {
            metadata["accentColor"] = accentColor
        }

        let manifest: [String: Any] = [
            "id": overrideManifestId ?? harness.rawValue,
            "displayName": overrideDisplayName ?? "\(harness.displayName) Pack",
            "description": "Temporary geometric fixture pack.",
            "spritesheetPath": spritesheetPath,
            "frame": ["width": frameSize?.0 ?? 192, "height": frameSize?.1 ?? 210],
            "fps": 8,
            "defaultAnimation": "idle",
            "animations": animationsOverride ?? nativeAnimationsJSON(),
            "metadata": metadata
        ]
        let manifestURL = dir.appendingPathComponent("pet.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifestURL.path)
        return dir
    }

    private func writeLegacyPNGBundle(
        in parentDir: URL,
        dirName: String,
        id: String,
        displayName: String,
        color: BotRGB = BotRGB(hex: 0x4A90E2)
    ) throws -> URL {
        let bundle = parentDir.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let fw = 32
        let fh = 32
        try writePNG(width: fw * 8, height: fh * 9, to: bundle.appendingPathComponent("spritesheet.png")) { ctx in
            ctx.setFillColor(CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: fw * 8, height: fh * 9))
        }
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
        try JSONSerialization.data(withJSONObject: manifest).write(to: bundle.appendingPathComponent("pet.json"))
        return bundle
    }

    private func pixelBytes(of image: CGImage) -> Data {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        let cs = CGColorSpaceCreateDeviceRGB()
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return
            }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return data
    }

    private func injectWebPChunk(fourCC: String, payload: [UInt8], into webpData: Data) -> Data {
        var bytes = [UInt8](webpData)
        var chunk: [UInt8] = Array(fourCC.utf8)
        let len = UInt32(payload.count)
        chunk.append(contentsOf: [
            UInt8(len & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 24) & 0xFF)
        ])
        chunk.append(contentsOf: payload)
        if payload.count % 2 == 1 {
            chunk.append(0)
        }
        bytes.append(contentsOf: chunk)
        let totalPayload = UInt32(bytes.count - 8)
        bytes[4] = UInt8(totalPayload & 0xFF)
        bytes[5] = UInt8((totalPayload >> 8) & 0xFF)
        bytes[6] = UInt8((totalPayload >> 16) & 0xFF)
        bytes[7] = UInt8((totalPayload >> 24) & 0xFF)
        return Data(bytes)
    }

    // MARK: - 1. Identity & Alias Normalization

    @Test("HarnessIdNormalizer handles canonical IDs, legacy aliases (claude/dsh/gemini), and isolates orca:<slug>")
    func testHarnessAliasNormalizationAndOrcaIsolation() {
        #expect(HarnessIdNormalizer.normalize("claude") == .claudeCode)
        #expect(HarnessIdNormalizer.normalize("claude_code") == .claudeCode)
        #expect(HarnessIdNormalizer.normalize("ClaudeCode") == .claudeCode)
        #expect(HarnessIdNormalizer.normalize("claude-code") == .claudeCode)

        #expect(HarnessIdNormalizer.normalize("dsh") == .deepseekHarness)
        #expect(HarnessIdNormalizer.normalize("deepseek_harness") == .deepseekHarness)
        #expect(HarnessIdNormalizer.normalize("deepseek-harness") == .deepseekHarness)

        #expect(HarnessIdNormalizer.normalize("gemini") == .geminiCLI)
        #expect(HarnessIdNormalizer.normalize("gemini_cli") == .geminiCLI)
        #expect(HarnessIdNormalizer.normalize("gemini-cli") == .geminiCLI)

        #expect(HarnessIdNormalizer.normalize("codex-cli") == .codex)
        #expect(HarnessIdNormalizer.normalize("open_code") == .openCode)
        #expect(HarnessIdNormalizer.normalize("orca-plugin") == .orca)
        #expect(HarnessIdNormalizer.normalize("external") == .external)

        #expect(HarnessIdNormalizer.normalize("custom-agent") == nil)
        #expect(HarnessIdNormalizer.normalizeOrExternal("custom-agent") == .external)

        // Orca named bots stay strictly isolated (even if slug matches a harness name).
        #expect(HarnessIdNormalizer.orcaNamedBotSlug(from: "orca:alpha-bot") == "alpha-bot")
        #expect(HarnessIdNormalizer.orcaNamedBotSlug(from: "orca:codex") == "codex")
        #expect(HarnessIdNormalizer.normalize("orca:codex") == nil)
        #expect(HarnessIdNormalizer.normalize("orca:alpha-bot") == nil)

        // BotRGB rejects multi-hash and malformed strings cleanly.
        #expect(BotRGB(hexString: "#12AB34")?.hexString == "#12AB34")
        #expect(BotRGB(hexString: "12ab34")?.hexString == "#12AB34")
        #expect(BotRGB(hexString: "##12AB34") == nil)
        #expect(BotRGB(hexString: "#12#AB34") == nil)
        #expect(BotRGB(hexString: "#123") == nil)
        #expect(BotRGB(hexString: "not-hex") == nil)
    }

    // MARK: - 2. Pre-skinning, Priority, Reversible Proxy, Palette & Non-Persistent Guide

    @Test("Pre-skinning, explicit override, reversible proxy bot (identity kept), valid pack palette, and ephemeral guide pet")
    func testPreSkinningProxyPaletteAndGuide() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let preRoot = tmp.appendingPathComponent("harness-pets", isDirectory: true)
        let userPets = tmp.appendingPathComponent("user-pets", isDirectory: true)
        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: preRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userPets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: botsDir, withIntermediateDirectories: true)

        // Create one shared geometric lossless WebP fixture for preinstalled codex & claude packs.
        let sharedWebP = tmp.appendingPathComponent("shared.webp")
        try createNativeLosslessWebP(to: sharedWebP, tintRGB: BotRGB(hex: 0x3377BB), scratchDir: tmp)
        _ = try writePreinstalledFixturePack(
            root: preRoot,
            harness: .codex,
            baseWebP: sharedWebP,
            accentColor: "#2266AA",
            outlineColor: "#112233"
        )
        // Malformed metadata colors must fall back safely to default harness colors without failing pack load.
        _ = try writePreinstalledFixturePack(
            root: preRoot,
            harness: .claudeCode,
            baseWebP: sharedWebP,
            accentColor: "#12#3456",
            outlineColor: "bad-color"
        )

        // User-installed custom skin & Orca named bot with its own color/skin.
        _ = try writeLegacyPNGBundle(
            in: userPets,
            dirName: "star-skin.codex-pet",
            id: "star-skin",
            displayName: "Star Skin",
            color: BotRGB(hex: 0xF5B041)
        )
        _ = try writeLegacyPNGBundle(
            in: userPets,
            dirName: "helper-bot.codex-pet",
            id: "helper-skin",
            displayName: "Helper Skin",
            color: BotRGB(hex: 0x66E2C5)
        )

        let helperBotDir = botsDir.appendingPathComponent("helper-bot", isDirectory: true)
        try FileManager.default.createDirectory(at: helperBotDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["name": "Helper Bot", "avatarColor": "#22AA88"])
            .write(to: helperBotDir.appendingPathComponent("bot.json"))

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let discovery = PetAssetLoader.discoverAll(in: [userPets], preinstalledDirectory: preRoot, allowedPreinstalledOwnerUIDs: [getuid()])
        let resolver = PetResolver(discovery: discovery)

        // Pre-skinning lists all 7 tools even before any runtime event arrives.
        let seven = registry.sevenToolProfiles(config: .default)
        #expect(seven.count == 7)
        #expect(seven.map(\.id) == HarnessID.sevenTools.map(\.rawValue))

        // Valid in-pack accent/outline wins; invalid in-pack colors safely fall back to contract defaults.
        let codexAuto = resolver.resolveHarness(for: .codex, config: .default, orcaBotRegistry: registry)
        #expect(codexAuto.isPreinstalled)
        #expect(!codexAuto.isProcedural)
        #expect(codexAuto.assignedPetPackId == "codex")
        #expect(codexAuto.assignedPetName == "Codex Pack")
        #expect(codexAuto.accentColorHex == "#2266AA")
        #expect(codexAuto.outlineColorHex == "#112233")

        let claudeAuto = resolver.resolveHarness(for: .claudeCode, config: .default, orcaBotRegistry: registry)
        #expect(claudeAuto.isPreinstalled)
        #expect(claudeAuto.accentColorHex == HarnessID.claudeCode.defaultAccentColorHex)
        #expect(claudeAuto.outlineColorHex == HarnessIdNormalizer.defaultOutlineHex(for: .claudeCode))

        // Explicit user color override still wins over valid in-pack palette.
        var coloredCfg = StageConfig.default
        coloredCfg.botColors["codex"] = "#EE4477"
        let codexColorOverride = resolver.resolveHarness(for: .codex, config: coloredCfg, orcaBotRegistry: registry)
        #expect(codexColorOverride.accentColorHex == "#EE4477")

        // Reversible proxy bot changes visuals only, preserves harness identity & SessionKey isolation.
        var proxyCfg = StageConfig.default.settingProxyBot(for: .codex, to: "helper-bot")
        #expect(proxyCfg.proxyBot(for: .codex) == "helper-bot")
        // Reject harness IDs or aliases as proxy targets.
        #expect(proxyCfg.settingProxyBot(for: .codex, to: "claude").proxyBot(for: .codex) == nil)
        #expect(proxyCfg.settingProxyBot(for: .codex, to: "codex").proxyBot(for: .codex) == nil)

        // Proxy persistence round-trips via StageConfig unknownFields.
        let persistedData = try JSONSerialization.data(withJSONObject: proxyCfg.toPersistenceJSONObject())
        let reloadedCfg = try JSONDecoder().decode(StageConfig.self, from: persistedData)
        #expect(reloadedCfg.proxyBot(for: .codex) == "helper-bot")

        let proxied = resolver.resolveHarness(for: .codex, config: proxyCfg, orcaBotRegistry: registry)
        #expect(proxied.harness == .codex)
        #expect(proxied.profile.id == "codex")
        #expect(proxied.profile.displayName == "Codex")
        #expect(proxied.proxyBotId == "helper-bot")
        #expect(proxied.assignedPetPackId == "helper-skin")
        #expect(proxied.assignedPetName == "Helper Skin")
        #expect(SessionKey(harness: proxied.harness, sessionId: "s-1").entityId == "codex")

        // Explicit user skin selection beats BOTH proxy bot and preinstalled pack (legacy alias key supported).
        let explicitCfg = proxyCfg.settingHarnessPet(for: .codex, to: "star-skin")
        let explicitRes = resolver.resolveHarness(for: .codex, config: explicitCfg, orcaBotRegistry: registry)
        #expect(explicitRes.assignedPetPackId == "star-skin")
        #expect(explicitRes.assignedPetName == "Star Skin")
        #expect(explicitRes.proxyBotId == "helper-bot")

        let aliasSkinCfg = StageConfig.default.settingHarnessPet(for: .claudeCode, to: PetResolver.proceduralPackToken)
        var legacyAliasCfg = StageConfig.default
        legacyAliasCfg.botPets["claude"] = PetResolver.proceduralPackToken
        let claudeForcedProc = resolver.resolveHarness(for: .claudeCode, config: legacyAliasCfg, orcaBotRegistry: registry)
        #expect(claudeForcedProc.isProcedural)
        #expect(claudeForcedProc.assignedPetName.contains("Claude Code"))
        #expect(resolver.resolveHarness(for: .claudeCode, config: aliasSkinCfg, orcaBotRegistry: registry).isProcedural)

        // Missing explicit selection records fallbackReason and safely falls back to preinstalled pack.
        let missingSkinCfg = StageConfig.default.settingHarnessPet(for: .codex, to: "does-not-exist")
        let missingSkinRes = resolver.resolveHarness(for: .codex, config: missingSkinCfg, orcaBotRegistry: registry)
        #expect(missingSkinRes.fallbackReason == "selected_pack_unavailable")
        #expect(missingSkinRes.isPreinstalled)
        #expect(missingSkinRes.assignedPetPackId == "codex")

        // Revoking proxy removes storage key and restores preinstalled pack cleanly.
        proxyCfg = proxyCfg.settingProxyBot(for: .codex, to: nil)
        #expect(proxyCfg.proxyBot(for: .codex) == nil)
        #expect(proxyCfg.unknownFields[StageConfig.proxyBotsStorageKey] == nil)
        let reverted = resolver.resolveHarness(for: .codex, config: proxyCfg, orcaBotRegistry: registry)
        #expect(reverted.isPreinstalled)
        #expect(reverted.assignedPetPackId == "codex")
        #expect(reverted.proxyBotId == nil)

        // Onboarding guide pet is never persisted or registered.
        let guide = BotRegistry.onboardingGuideProfile(language: .zh)
        #expect(guide.isEphemeral)
        #expect(!guide.shouldPersist)
        #expect(!BotRegistry.isPersistable(botId: BotRegistry.onboardingGuideProfileId))
        #expect(!BotRegistry.onboardingGuideMessage(language: .zh).isEmpty)
        #expect(!BotRegistry.onboardingGuideMessage(language: .en).isEmpty)
        #expect(registry.registerRuntimeBot(id: BotRegistry.onboardingGuideProfileId, displayName: "Should Fail") == nil)
        var pollutedCfg = StageConfig.default
        pollutedCfg.botPets[BotRegistry.onboardingGuideProfileId] = "star-skin"
        #expect(!registry.allKnownProfiles(config: pollutedCfg).contains { $0.id == BotRegistry.onboardingGuideProfileId })
        #expect(!registry.orcaNamedBotProfiles(config: pollutedCfg).contains { $0.id.contains(BotRegistry.onboardingGuideProfileId) })
        let guidePack = resolver.resolvePack(for: guide, config: pollutedCfg)
        #expect(guidePack.isProcedural)

        // Orca named bot matching a harness slug (`orca:codex`) stays isolated from HarnessID.codex.
        let orcaCodex = registry.profile(for: "orca:codex", config: .default)
        #expect(orcaCodex.id == "orca:codex")
        #expect(orcaCodex.source == "orca-named")
        let orcaCodexPack = resolver.resolvePack(for: orcaCodex, config: .default)
        #expect(!orcaCodexPack.isPreinstalled)

        // Alias normalization in BotRegistry.profile(for:) deduplicates `allKnownProfiles`.
        var dedupCfg = StageConfig.default
        dedupCfg.botPets["claude"] = "star-skin"
        dedupCfg.botPets["claude-code"] = "star-skin"
        let claudeProfiles = registry.allKnownProfiles(config: dedupCfg).filter { $0.id == "claude-code" }
        #expect(claudeProfiles.count == 1)
        #expect(claudeProfiles.first?.displayName == "Claude Code")
    }

    // MARK: - 3. Native 19-Row / 113-Frame Fixture, Locomotion Separation & Legacy Compatibility

    @Test("Preinstalled 19-row / 113-frame lossless WebP loads cleanly, separates locomotion from office poses, and keeps legacy PNG compatible")
    func testNative19RowAndLegacyCompatibility() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let preRoot = tmp.appendingPathComponent("harness-pets", isDirectory: true)
        let userPets = tmp.appendingPathComponent("user-pets", isDirectory: true)
        try FileManager.default.createDirectory(at: preRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userPets, withIntermediateDirectories: true)

        let baseWebP = tmp.appendingPathComponent("native.webp")
        try createNativeLosslessWebP(to: baseWebP, tintRGB: BotRGB(hex: 0x4488CC), scratchDir: tmp)

        for harness in HarnessID.sevenTools {
            _ = try writePreinstalledFixturePack(root: preRoot, harness: harness, baseWebP: baseWebP)
        }
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "legacy-fox.codex-pet", id: "legacy-fox", displayName: "Legacy Fox")

        let discovery = PetAssetLoader.discoverAll(in: [userPets], preinstalledDirectory: preRoot, allowedPreinstalledOwnerUIDs: [getuid()])
        #expect(discovery.errors.isEmpty)
        #expect(discovery.preinstalledPacks.count == 7)
        #expect(discovery.userPacks.count == 1)

        // Verify all 19 rows and 113 total frames across each preinstalled pack.
        for harness in HarnessID.sevenTools {
            let pack = try #require(discovery.preinstalledByHarness[harness])
            #expect(pack.isPreinstalled)
            #expect(pack.preinstalledHarness == harness)
            #expect(pack.totalFrameCount == 113)
            #expect(pack.framesByAnimation.count == 9)
            #expect(pack.extendedFramesByAnimation.count == 10)
            #expect(pack.sheet.width == 1536 && pack.sheet.height == 3990)
            #expect(pack.manifest.frame.width == 192 && pack.manifest.frame.height == 210)
            let sanitized = pack.jsonSummary(sanitized: true)
            #expect(sanitized["bundlePath"] == nil)
            #expect(sanitized["isPreinstalled"] as? Bool == true)
        }

        // Verify locomotion (`runningRight`/`runningLeft`) never gets overridden by office extended poses (`coding`).
        let agy = try #require(discovery.preinstalledByHarness[.antigravity])
        #expect(PetAnimationName.runningRight.isLocomotion)
        #expect(PetAnimationName.runningLeft.isLocomotion)
        #expect(!PetAnimationName.running.isLocomotion)
        #expect(PetAnimationName.running.isStaticOfficePose)

        let runRightWithCoding = agy.frame(for: .runningRight, preferredExtendedKey: "coding", index: 0)
        #expect(!runRightWithCoding.usedExtended)
        #expect(agy.durations(for: .runningRight, preferredExtendedKey: "coding") == agy.durations(for: .runningRight))
        let officeWithCoding = agy.frame(for: .running, preferredExtendedKey: "coding", index: 0)
        #expect(officeWithCoding.usedExtended)
        #expect(pixelBytes(of: try #require(runRightWithCoding.image)) != pixelBytes(of: try #require(officeWithCoding.image)))

        // Verify extended alias fallbacks (`running_cmd` -> `running`, `question` -> `waiting`, `reply` -> `waving`, `collab` -> `handoff`).
        #expect(!agy.hasExtendedAnimation("collab"))
        let collab = agy.frame(for: .waving, preferredExtendedKey: "collab", index: 0)
        #expect(collab.usedExtended)
        #expect(pixelBytes(of: try #require(collab.image)) == pixelBytes(of: try #require(agy.frame(for: .waving, preferredExtendedKey: "handoff", index: 0).image)))

        let cmd = agy.frame(for: .idle, preferredExtendedKey: "running_cmd", index: 0)
        #expect(!cmd.usedExtended)
        #expect(pixelBytes(of: try #require(cmd.image)) == pixelBytes(of: try #require(agy.frame(for: .running, index: 0))))

        let q = agy.frame(for: .idle, preferredExtendedKey: "question", index: 0)
        #expect(!q.usedExtended)
        #expect(pixelBytes(of: try #require(q.image)) == pixelBytes(of: try #require(agy.frame(for: .waiting, index: 0))))

        let r = agy.frame(for: .idle, preferredExtendedKey: "reply", index: 0)
        #expect(!r.usedExtended)
        #expect(pixelBytes(of: try #require(r.image)) == pixelBytes(of: try #require(agy.frame(for: .waving, index: 0))))

        // Legacy 9-row PNG user pack still loads cleanly alongside preinstalled packs.
        let legacy = try #require(discovery.userPacks.first)
        #expect(!legacy.isPreinstalled)
        #expect(legacy.id == "legacy-fox")
        #expect(legacy.framesByAnimation.count == 9)
    }

    // MARK: - 4. Anti-Impersonation & Security Hardening

    @Test("Anti-impersonation blocks user packs from hijacking preinstalled harness IDs or defaults")
    func testUserDirectoryCannotImpersonatePreinstalledHarness() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let userPets = tmp.appendingPathComponent("user-pets", isDirectory: true)
        let emptyPreRoot = tmp.appendingPathComponent("empty-pre", isDirectory: true)
        try FileManager.default.createDirectory(at: userPets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyPreRoot, withIntermediateDirectories: true)

        _ = try writeLegacyPNGBundle(in: userPets, dirName: "spoof-codex.codex-pet", id: "codex", displayName: "Spoof Codex")
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "spoof-claude.codex-pet", id: "claude", displayName: "Spoof Claude")
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "spoof-dsh.codex-pet", id: "deepseek_harness", displayName: "Spoof DSH")

        let discovery = PetAssetLoader.discoverAll(in: [userPets], preinstalledDirectory: emptyPreRoot, allowedPreinstalledOwnerUIDs: [getuid()])
        #expect(discovery.userPacks.isEmpty)
        #expect(discovery.errors.count == 3)

        let resolver = PetResolver(discovery: discovery)
        let codex = resolver.resolveHarness(for: .codex, config: .default)
        #expect(codex.isProcedural)
        #expect(!codex.isPreinstalled)
        #expect(codex.fallbackReason == "preinstalled_pack_missing")
    }

    @Test("PetAssetLoader rejects symlinks, hardlinks, bad permissions, traversal, cross-harness swaps, corrupt/metadata WebP, and bad bounds")
    func testSecurityHardeningAndErrorFallback() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let baseWebP = tmp.appendingPathComponent("valid-native.webp")
        try createNativeLosslessWebP(to: baseWebP, tintRGB: BotRGB(hex: 0x3377AA), scratchDir: tmp)

        // 1) Symlinked preinstalled root rejected.
        let realPreRoot = tmp.appendingPathComponent("real-pre", isDirectory: true)
        try fm.createDirectory(at: realPreRoot, withIntermediateDirectories: true)
        _ = try writePreinstalledFixturePack(root: realPreRoot, harness: .codex, baseWebP: baseWebP)
        let symPreRoot = tmp.appendingPathComponent("sym-pre", isDirectory: true)
        try fm.createSymbolicLink(at: symPreRoot, withDestinationURL: realPreRoot)
        let symRootRes = PetAssetLoader.discoverPreinstalled(in: symPreRoot, allowedOwnerUIDs: [getuid()])
        #expect(symRootRes.preinstalledPacks.isEmpty)
        #expect(!symRootRes.errors.isEmpty)

        // 2) Symlinked bundle directory rejected by loadPack.
        let realUserBundle = try writeLegacyPNGBundle(in: tmp, dirName: "real-user.codex-pet", id: "real-user", displayName: "Real User")
        let symUserBundle = tmp.appendingPathComponent("sym-user.codex-pet", isDirectory: true)
        try fm.createSymbolicLink(at: symUserBundle, withDestinationURL: realUserBundle)
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: symUserBundle) }

        // 3) Symlinked subdirectory inside spritesheetPath rejected.
        let nestedDir = tmp.appendingPathComponent("nested-sym-pack", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let outsideImgDir = tmp.appendingPathComponent("outside-imgs", isDirectory: true)
        try fm.createDirectory(at: outsideImgDir, withIntermediateDirectories: true)
        try writePNG(width: 64, height: 64, to: outsideImgDir.appendingPathComponent("sheet.png")) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.7, blue: 0.3, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        try fm.createSymbolicLink(at: nestedDir.appendingPathComponent("imgs"), withDestinationURL: outsideImgDir)
        let nestedManifest: [String: Any] = [
            "id": "nested-sym",
            "displayName": "Nested Sym",
            "spritesheetPath": "imgs/sheet.png",
            "frame": ["width": 32, "height": 32],
            "animations": ["idle": ["row": 0, "frames": 1]]
        ]
        try JSONSerialization.data(withJSONObject: nestedManifest).write(to: nestedDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: nestedDir) }

        // 4) Symlinked spritesheet file, hardlinked file, and world-writable (0666) file rejected.
        let symlinkSheetDir = tmp.appendingPathComponent("sym-sheet", isDirectory: true)
        try fm.createDirectory(at: symlinkSheetDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: symlinkSheetDir.appendingPathComponent("sheet.png"),
            withDestinationURL: outsideImgDir.appendingPathComponent("sheet.png")
        )
        try JSONSerialization.data(withJSONObject: [
            "id": "sym-sheet", "displayName": "Sym", "spritesheetPath": "sheet.png",
            "frame": ["width": 32, "height": 32], "animations": ["idle": ["row": 0, "frames": 1]]
        ]).write(to: symlinkSheetDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: symlinkSheetDir) }

        let hardlinkDir = tmp.appendingPathComponent("hardlink-sheet", isDirectory: true)
        try fm.createDirectory(at: hardlinkDir, withIntermediateDirectories: true)
        hardlinkDir.appendingPathComponent("sheet.png").path.withCString { dst in
            outsideImgDir.appendingPathComponent("sheet.png").path.withCString { src in
                #expect(Darwin.link(src, dst) == 0)
            }
        }
        try JSONSerialization.data(withJSONObject: [
            "id": "hl", "displayName": "HL", "spritesheetPath": "sheet.png",
            "frame": ["width": 32, "height": 32], "animations": ["idle": ["row": 0, "frames": 1]]
        ]).write(to: hardlinkDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: hardlinkDir) }

        let writableDir = try writeLegacyPNGBundle(in: tmp, dirName: "writable.codex-pet", id: "writable", displayName: "Writable")
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: writableDir.appendingPathComponent("pet.json").path)
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: writableDir) }

        // 5) Malicious spritesheetPath variants (absolute, backslash, traversal) rejected.
        for evilPath in ["/etc/passwd", "../real-user.codex-pet/spritesheet.png", "sub\\sheet.png", "./sheet.png"] {
            let evilDir = tmp.appendingPathComponent("evil-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: evilDir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [
                "id": "evil", "displayName": "Evil", "spritesheetPath": evilPath,
                "frame": ["width": 32, "height": 32], "animations": ["idle": ["row": 0, "frames": 1]]
            ]).write(to: evilDir.appendingPathComponent("pet.json"))
            #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: evilDir) }
        }

        // 6) Preinstalled pack rejects cross-harness swap, non-spritesheet.webp name, EXIF WebP, PNG disguised as WebP, and bad row count.
        let badPreRoot = tmp.appendingPathComponent("bad-pre", isDirectory: true)
        try fm.createDirectory(at: badPreRoot, withIntermediateDirectories: true)
        // Cross-harness swap: cursor manifest inside codex/
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .codex, baseWebP: baseWebP, overrideManifestId: "cursor")
        // Non-standard spritesheetPath inside claude/
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .claudeCode, baseWebP: baseWebP, spritesheetPath: "alt.webp")
        // EXIF chunk injected into dsh/
        let exifWebP = tmp.appendingPathComponent("exif.webp")
        let origWebPData = try Data(contentsOf: baseWebP)
        try injectWebPChunk(fourCC: "EXIF", payload: Array("fake".utf8), into: origWebPData).write(to: exifWebP)
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .deepseekHarness, baseWebP: exifWebP)
        // PNG disguised as spritesheet.webp inside cursor/
        let fakePngWebP = tmp.appendingPathComponent("fake-png.webp")
        try writePNG(width: 64, height: 64, to: fakePngWebP) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .cursor, baseWebP: fakePngWebP)
        // Missing extended row (only 9 base rows) inside gemini/
        var onlyBaseAnims: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout where !spec.isExtended {
            onlyBaseAnims[spec.key] = ["row": spec.row, "frames": spec.frameCount]
        }
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .geminiCLI, baseWebP: baseWebP, animationsOverride: onlyBaseAnims)
        // Wrong frame dimensions inside opencode/
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .openCode, baseWebP: baseWebP, frameSize: (128, 128))
        // Lossy VP8 chunk inside antigravity/ (if cwebp supports lossy)
        let lossyWebP = tmp.appendingPathComponent("lossy.webp")
        let lossySrc = tmp.appendingPathComponent("lossy-src.png")
        try writePNG(width: 64, height: 64, to: lossySrc) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        try runTool(try #require(findExecutable("cwebp")), args: ["-q", "75", "-quiet", lossySrc.path, "-o", lossyWebP.path])
        _ = try writePreinstalledFixturePack(root: badPreRoot, harness: .antigravity, baseWebP: lossyWebP)

        let badDiscovery = PetAssetLoader.discoverPreinstalled(in: badPreRoot, allowedOwnerUIDs: [getuid()])
        #expect(badDiscovery.preinstalledPacks.isEmpty)
        #expect(badDiscovery.errors.count == 7)

        // Every failed harness safely falls back to its own original procedural companion.
        let fallbackResolver = PetResolver(discovery: badDiscovery)
        for harness in HarnessID.sevenTools {
            let res = fallbackResolver.resolveHarness(for: harness, config: .default)
            #expect(res.isProcedural)
            #expect(!res.isPreinstalled)
            #expect(res.assignedPetPackId == "procedural-\(harness.rawValue)")
            #expect(res.pack.frame(for: .idle, index: 0) != nil)
        }

        // 7) Ownership mismatch (UID check) rejects a user-owned preinstalled pack when only UID 0 is permitted.
        let mismatchRes = PetAssetLoader.discoverPreinstalled(in: realPreRoot, allowedOwnerUIDs: [0])
        if getuid() != 0 {
            #expect(mismatchRes.preinstalledPacks.isEmpty)
            #expect(!mismatchRes.errors.isEmpty)
        }

        // 8) VP8X animation flag (0x02) must be rejected in preinstalled WebP container.
        let vp8xAnimRoot = tmp.appendingPathComponent("vp8x-anim-root", isDirectory: true)
        try fm.createDirectory(at: vp8xAnimRoot, withIntermediateDirectories: true)
        let vp8lSlice = try Data(contentsOf: baseWebP).dropFirst(12)
        var vp8xBytes: [UInt8] = Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBP".utf8)
        // VP8X header + 10-byte payload with animation bit (0x02) set.
        vp8xBytes.append(contentsOf: Array("VP8X".utf8))
        vp8xBytes.append(contentsOf: [10, 0, 0, 0, 0x02, 0, 0, 0, 0xFF, 0x05, 0x00, 0x95, 0x0F, 0x00])
        vp8xBytes.append(contentsOf: vp8lSlice)
        let vp8xTotal = UInt32(vp8xBytes.count - 8)
        vp8xBytes[4] = UInt8(vp8xTotal & 0xFF)
        vp8xBytes[5] = UInt8((vp8xTotal >> 8) & 0xFF)
        vp8xBytes[6] = UInt8((vp8xTotal >> 16) & 0xFF)
        vp8xBytes[7] = UInt8((vp8xTotal >> 24) & 0xFF)
        let vp8xWebP = tmp.appendingPathComponent("vp8x-anim.webp")
        try Data(vp8xBytes).write(to: vp8xWebP)
        _ = try writePreinstalledFixturePack(root: vp8xAnimRoot, harness: .codex, baseWebP: vp8xWebP)
        let vp8xRes = PetAssetLoader.discoverPreinstalled(in: vp8xAnimRoot, allowedOwnerUIDs: [getuid()])
        #expect(vp8xRes.preinstalledPacks.isEmpty)
        #expect(vp8xRes.errors.count == 1)

        // 9) Out-of-bounds frame count (9 columns on 8-column sheet) rejected cleanly.
        let oobDir = tmp.appendingPathComponent("oob-cols", isDirectory: true)
        try fm.createDirectory(at: oobDir, withIntermediateDirectories: true)
        try writePNG(width: 64 * 8, height: 64, to: oobDir.appendingPathComponent("sheet.png")) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64 * 8, height: 64))
        }
        try JSONSerialization.data(withJSONObject: [
            "id": "oob-cols", "displayName": "OOB", "spritesheetPath": "sheet.png",
            "frame": ["width": 64, "height": 64],
            "animations": ["idle": ["row": 0, "frames": 9]]
        ]).write(to: oobDir.appendingPathComponent("pet.json"))
        #expect(throws: Error.self) { _ = try PetAssetLoader.loadPack(bundleURL: oobDir) }

        // 10) Production search directories never scan repository `assets/harness-pets`.
        let searchDirs = PetAssetLoader.defaultSearchDirectories(
            config: .default,
            environment: ["ORCA_PET_STAGE_NO_DEFAULT_PETS": "1"]
        )
        #expect(!searchDirs.contains { $0.path.contains("assets/harness-pets") })
    }

    // MARK: - 5. Procedural Companions Uniqueness & Office vs Locomotion Separation

    @Test("All 7 harness procedural companions render pairwise-distinct idle frames and separate office vs running frames")
    func testProceduralSevenHarnessesDistinct() throws {
        var idleImages: [HarnessID: Data] = [:]
        for harness in HarnessID.sevenTools {
            let pack = ProceduralPetGenerator.generatePack(for: harness)
            #expect(pack.isProcedural)
            let idle = try #require(pack.frame(for: .idle, index: 0))
            idleImages[harness] = pixelBytes(of: idle)

            let office = try #require(pack.frame(for: .running, index: 0))
            let runRight = try #require(pack.frame(for: .runningRight, index: 0))
            let runLeft = try #require(pack.frame(for: .runningLeft, index: 0))
            #expect(pixelBytes(of: office) != pixelBytes(of: runRight))
            #expect(pixelBytes(of: office) != pixelBytes(of: runLeft))
            #expect(pixelBytes(of: runRight) != pixelBytes(of: runLeft))
        }

        let uniqueCount = Set(idleImages.values).count
        #expect(uniqueCount == 7)
    }

    // MARK: - 6. Concurrent Session Badge Policy & Bubble Basename Sanitization

    @Test("SessionBadgeSpec shows ×N strictly for >= 2 active sessions and marks asking amber")
    func testConcurrentSessionBadgeSpec() {
        #expect(SessionBadgeSpec.from(count: -1) == nil)
        #expect(SessionBadgeSpec.from(count: 0) == nil)
        #expect(SessionBadgeSpec.from(count: 1) == nil)
        #expect(!SessionBadgeSpec.shouldShow(count: 1))

        let two = SessionBadgeSpec.from(count: 2, hasAsking: false)
        #expect(two?.label == "×2")
        #expect(two?.isAmber == false)

        let askingFive = SessionBadgeSpec.from(count: 5, hasAsking: true)
        #expect(askingFive?.label == "×5")
        #expect(askingFive?.isAmber == true)

        let capped = SessionBadgeSpec.from(count: 140, hasAsking: false)
        #expect(capped?.label == "×99+")

        let snapOne = HarnessSnapshot(
            harness: .codex,
            connection: HarnessConnectionSnapshot(state: .connected, lastHandshakeAtMs: 1_000),
            urgency: .working,
            activeSessionCount: 1,
            badgeCount: 1,
            assignedPetPackId: "codex",
            assignedPetName: "Codex",
            isProcedural: true
        )
        #expect(SessionBadgeSpec.from(snapshot: snapOne) == nil)

        let snapThreeAsking = HarnessSnapshot(
            harness: .codex,
            connection: HarnessConnectionSnapshot(state: .connected, lastHandshakeAtMs: 1_000),
            urgency: .asking,
            activeSessionCount: 3,
            badgeCount: 3,
            assignedPetPackId: "codex",
            assignedPetName: "Codex",
            isProcedural: true
        )
        let snapSpec = SessionBadgeSpec.from(snapshot: snapThreeAsking)
        #expect(snapSpec?.label == "×3")
        #expect(snapSpec?.isAmber == true)
    }

    @Test("BubbleTextSanitizer enforces strict path-free truncated basenames and picks the highest-urgency session")
    func testBubbleBasenameSanitizationAndWinningSession() {
        #expect(BubbleTextSanitizer.sanitizeBasename("repo-demo") == "repo-demo")
        #expect(BubbleTextSanitizer.sanitizeBasename("  my_app-2  ") == "my_app-2")

        // Full paths, traversal, drive letters, tilde, control chars, and bidi overrides must all be rejected.
        #expect(BubbleTextSanitizer.sanitizeBasename(nil) == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename(".") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("..") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("/Users/example/repo") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("a/b") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("C:\\work\\repo") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("~/repo") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("bad\nname") == nil)
        #expect(BubbleTextSanitizer.sanitizeBasename("bad\u{202E}name") == nil)

        let longName = String(repeating: "a", count: 40)
        let truncated = BubbleTextSanitizer.sanitizeBasename(longName, maxLength: 24)
        #expect(truncated?.count == 24)
        #expect(truncated?.hasSuffix("…") == true)

        // Winning session picks older `asking` over newer `working`, and drops unsafe basename paths.
        let sAsk = SessionSnapshot(
            key: SessionKey(harness: .claudeCode, sessionId: "s-ask"),
            state: .asking,
            cwdBasename: "proj-alpha",
            lastEventId: "evt-1",
            occurredAtMs: 1_000
        )
        let sWork = SessionSnapshot(
            key: SessionKey(harness: .claudeCode, sessionId: "s-work"),
            state: .working,
            cwdBasename: "proj-beta",
            lastEventId: "evt-2",
            occurredAtMs: 9_000
        )
        #expect(BubbleTextSanitizer.pickWinningBasename(from: [sWork, sAsk]) == "proj-alpha")

        let sUnsafe = SessionSnapshot(
            key: SessionKey(harness: .claudeCode, sessionId: "s-unsafe"),
            state: .asking,
            cwdBasename: "/Users/example/secret/repo",
            lastEventId: "evt-3",
            occurredAtMs: 10_000
        )
        #expect(BubbleTextSanitizer.pickWinningBasename(from: [sWork, sUnsafe]) == nil)

        // Body text sanitizer strips bidi/control chars and redacts embedded home-directory paths.
        let sanitizedBody = BubbleTextSanitizer.sanitizeDisplayText("Check /Users/example/work/app\u{202E}\u{0007} now")
        #expect(!sanitizedBody.contains("/Users/example"))
        #expect(!sanitizedBody.contains("\u{202E}"))
        #expect(!sanitizedBody.contains("\u{0007}"))
        #expect(sanitizedBody.contains("~/work/app"))
    }

    // MARK: - 7. Independent Dynamic Model Skins (`Bundle.main.resourceURL/model-pets/<asset-id>/`)

    private func writeModelFixturePack(
        root: URL,
        assetId: String,
        baseWebP: URL,
        manifestId: String? = nil,
        displayName: String? = nil,
        spritesheetPath: String = "spritesheet.webp",
        animationsOverride: [String: Any]? = nil,
        frameSize: (Int, Int)? = nil,
        accentColor: String? = nil,
        outlineColor: String? = nil,
        extraMetadata: [String: Any] = [:]
    ) throws -> URL {
        let dir = root.appendingPathComponent(assetId, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let sheetURL = dir.appendingPathComponent("spritesheet.webp")
        try FileManager.default.copyItem(at: baseWebP, to: sheetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sheetURL.path)

        var metadata: [String: Any] = [
            "logicalFrame": ["width": 64, "height": 70],
            "pixelScale": 3,
            "outlineColor": outlineColor ?? "#202430"
        ]
        if let accentColor {
            metadata["accentColor"] = accentColor
        }
        for (k, v) in extraMetadata {
            metadata[k] = v
        }

        let manifest: [String: Any] = [
            "id": manifestId ?? assetId,
            "displayName": displayName ?? "Model \(assetId)",
            "description": "Temporary geometric model skin fixture.",
            "spritesheetPath": spritesheetPath,
            "frame": ["width": frameSize?.0 ?? 192, "height": frameSize?.1 ?? 210],
            "fps": 8,
            "defaultAnimation": "idle",
            "animations": animationsOverride ?? nativeAnimationsJSON(),
            "metadata": metadata
        ]
        let manifestURL = dir.appendingPathComponent("pet.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifestURL.path)
        return dir
    }

    @Test("Model pets dynamic discovery handles 0, 1, and multiple packs with asset-ids independent of HarnessID")
    func testModelPetsZeroOneAndMultipleDynamicDiscovery() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let baseWebP = tmp.appendingPathComponent("geom-model.webp")
        try createNativeLosslessWebP(to: baseWebP, tintRGB: BotRGB(hex: 0x3D8099), scratchDir: tmp)

        // 0 packs: missing directory and empty directory both succeed with zero errors.
        let missingRoot = tmp.appendingPathComponent("missing-model-pets", isDirectory: true)
        let missingRes = PetAssetLoader.discoverModelPets(in: missingRoot, allowedOwnerUIDs: [getuid()])
        #expect(missingRes.modelPacks.isEmpty)
        #expect(missingRes.preinstalledPacks.isEmpty)
        #expect(missingRes.errors.isEmpty)

        let emptyRoot = tmp.appendingPathComponent("empty-model-pets", isDirectory: true)
        try fm.createDirectory(at: emptyRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let emptyRes = PetAssetLoader.discoverModelPets(in: emptyRoot, allowedOwnerUIDs: [getuid()])
        #expect(emptyRes.modelPacks.isEmpty)
        #expect(emptyRes.errors.isEmpty)

        // 1 pack: arbitrary asset-id unrelated to HarnessID.integrationKey.
        let oneRoot = tmp.appendingPathComponent("one-model-pets", isDirectory: true)
        try fm.createDirectory(at: oneRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try writeModelFixturePack(root: oneRoot, assetId: "geom-alpha", baseWebP: baseWebP, accentColor: "#338899")
        let oneRes = PetAssetLoader.discoverModelPets(in: oneRoot, allowedOwnerUIDs: [getuid()])
        #expect(oneRes.errors.isEmpty)
        #expect(oneRes.modelPacks.count == 1)
        #expect(oneRes.preinstalledPacks.isEmpty)
        #expect(oneRes.userPacks.isEmpty)
        let alpha = try #require(oneRes.modelPacksByAssetId["geom-alpha"])
        #expect(alpha.isPreinstalled)
        #expect(alpha.isPreinstalledModel)
        #expect(alpha.preinstalledHarness == nil)
        #expect(alpha.modelAssetId == "geom-alpha")
        #expect(alpha.selectionId == "model:geom-alpha")
        #expect(alpha.totalFrameCount == 113)
        let sanitized = alpha.jsonSummary(sanitized: true)
        #expect(sanitized["bundlePath"] == nil)
        #expect(sanitized["isPreinstalledModel"] as? Bool == true)
        #expect(sanitized["modelAssetId"] as? String == "geom-alpha")
        #expect(sanitized["selectionId"] as? String == "model:geom-alpha")

        // Multiple packs (count != 7): sorted deterministically and exposed to every harness skin picker.
        let multiRoot = tmp.appendingPathComponent("multi-model-pets", isDirectory: true)
        try fm.createDirectory(at: multiRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try writeModelFixturePack(root: multiRoot, assetId: "zeta-cube", baseWebP: baseWebP)
        _ = try writeModelFixturePack(root: multiRoot, assetId: "alpha-prism", baseWebP: baseWebP)
        _ = try writeModelFixturePack(root: multiRoot, assetId: "mid-hex", baseWebP: baseWebP)
        let multiRes = PetAssetLoader.discoverModelPets(in: multiRoot, allowedOwnerUIDs: [getuid()])
        #expect(multiRes.errors.isEmpty)
        #expect(multiRes.modelPacks.map(\.modelAssetId) == ["alpha-prism", "mid-hex", "zeta-cube"])

        let resolver = PetResolver(discovery: multiRes)
        #expect(resolver.availableModelSkinOptions().map(\.selectionId) == [
            "model:alpha-prism", "model:mid-hex", "model:zeta-cube"
        ])
        for harness in HarnessID.sevenTools {
            #expect(resolver.availableSkinOptions(for: harness).map(\.selectionId) == [
                "model:alpha-prism", "model:mid-hex", "model:zeta-cube"
            ])
        }
        #expect(resolver.discoveredPackIds.contains("model:alpha-prism"))
        #expect(resolver.resolveModelPack(query: "model:mid-hex")?.modelAssetId == "mid-hex")
    }

    @Test("Model pets never auto-bind by name, never auto-register tools, support cross-tool sharing, and survive restart")
    func testModelPetsNoInferenceCrossToolSharingAndRestart() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let modelRoot = tmp.appendingPathComponent("model-pets", isDirectory: true)
        let userPets = tmp.appendingPathComponent("user-pets", isDirectory: true)
        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try fm.createDirectory(at: modelRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try fm.createDirectory(at: userPets, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try fm.createDirectory(at: botsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        let baseWebP = tmp.appendingPathComponent("geom-shared.webp")
        try createNativeLosslessWebP(to: baseWebP, tintRGB: BotRGB(hex: 0x5577AA), scratchDir: tmp)

        // Deliberately name packs close to harness names (and even set metadata.harness) to verify ZERO inference.
        _ = try writeModelFixturePack(
            root: modelRoot,
            assetId: "codex-companion",
            baseWebP: baseWebP,
            displayName: "Codex Companion Geometry",
            accentColor: "#4488BB",
            extraMetadata: ["harness": "codex"]
        )
        _ = try writeModelFixturePack(
            root: modelRoot,
            assetId: "claude-orb",
            baseWebP: baseWebP,
            displayName: "Claude Orb Geometry"
        )
        // Existing user custom skin must remain selectable and unaffected.
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "user-legacy.codex-pet", id: "user-legacy", displayName: "User Legacy")

        let discovery = PetAssetLoader.discoverAll(
            in: [userPets],
            preinstalledDirectory: nil,
            modelPetsDirectory: modelRoot,
            allowedPreinstalledOwnerUIDs: [getuid()]
        )
        #expect(discovery.errors.isEmpty)
        #expect(discovery.modelPacks.count == 2)
        #expect(discovery.userPacks.count == 1)

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        // Model packs must NOT auto-register any new tools or bots.
        #expect(registry.sevenToolProfiles().map(\.id) == HarnessID.sevenTools.map(\.rawValue))
        #expect(registry.allKnownProfiles().isEmpty)
        #expect(registry.orcaNamedBotProfiles().isEmpty)

        let resolver = PetResolver(discovery: discovery)

        // No automatic binding by similar name for harnesses or Orca named bots.
        for harness in HarnessID.sevenTools {
            let auto = resolver.resolveHarness(for: harness, config: .default, orcaBotRegistry: registry)
            #expect(auto.isProcedural)
            #expect(!auto.isPreinstalledModel)
            #expect(auto.modelAssetId == nil)
        }
        let orcaLookalike = registry.profile(for: "orca:codex-companion", config: .default)
        let orcaResolved = resolver.resolvePack(for: orcaLookalike, config: .default)
        #expect(!orcaResolved.isPreinstalledModel)
        #expect(orcaResolved.isProcedural)
        #expect(orcaResolved.id != "user-legacy")

        // Multiple harnesses explicitly select the exact same model skin; identities and sessions remain separate.
        let cfg = StageConfig.default
            .settingHarnessPet(for: .codex, to: "model:codex-companion")
            .settingHarnessPet(for: .claudeCode, to: "model:codex-companion")
            .settingHarnessPet(for: .geminiCLI, to: "model:codex-companion")
            .settingHarnessPet(for: .cursor, to: "user-legacy")

        #expect(cfg.selectedHarnessModelAssetId(for: .codex) == "codex-companion")
        #expect(cfg.selectedHarnessModelAssetId(for: .cursor) == nil)

        // Simulate app restart via persistence JSON round-trip.
        let persisted = try JSONSerialization.data(withJSONObject: cfg.toPersistenceJSONObject())
        let reloaded = try JSONDecoder().decode(StageConfig.self, from: persisted)

        for harness in [HarnessID.codex, .claudeCode, .geminiCLI] {
            let res = resolver.resolveHarness(for: harness, config: reloaded, orcaBotRegistry: registry)
            #expect(res.harness == harness)
            #expect(res.profile.id == harness.rawValue)
            #expect(res.profile.displayName == harness.displayName)
            #expect(res.isPreinstalled)
            #expect(res.isPreinstalledModel)
            #expect(!res.isProcedural)
            #expect(res.modelAssetId == "codex-companion")
            #expect(res.assignedSelectionId == "model:codex-companion")
            #expect(res.assignedPetName == "Codex Companion Geometry")
            #expect(res.accentColorHex == "#4488BB")
            #expect(SessionKey(harness: res.harness, sessionId: "s-1").entityId == harness.rawValue)
        }
        // Existing user skin selection stays preserved.
        let cursorRes = resolver.resolveHarness(for: .cursor, config: reloaded, orcaBotRegistry: registry)
        #expect(!cursorRes.isPreinstalledModel)
        #expect(!cursorRes.isProcedural)
        #expect(cursorRes.assignedPetPackId == "user-legacy")

        // Missing model pack after upgrade/removal safely falls back to procedural without losing saved config.
        let afterRemoval = PetResolver(discovery: PetAssetLoader.discoverAll(in: [userPets], preinstalledDirectory: nil, modelPetsDirectory: nil))
        let codexFallback = afterRemoval.resolveHarness(for: .codex, config: reloaded, orcaBotRegistry: registry)
        #expect(codexFallback.isProcedural)
        #expect(!codexFallback.isPreinstalledModel)
        #expect(codexFallback.fallbackReason == "selected_pack_unavailable")
        #expect(reloaded.selectedHarnessPet(for: .codex) == "model:codex-companion")
        #expect(afterRemoval.resolveHarness(for: .cursor, config: reloaded, orcaBotRegistry: registry).assignedPetPackId == "user-legacy")
    }

    @Test("Model pets enforce non-symlink, ownership, size, container, frame bounds, deduplication, and conflict rejection")
    func testModelPetsSecurityDeduplicationAndConflicts() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let baseWebP = tmp.appendingPathComponent("geom-sec.webp")
        try createNativeLosslessWebP(to: baseWebP, tintRGB: BotRGB(hex: 0x2F6F8F), scratchDir: tmp)

        // 1) Symlinked model-pets root rejected.
        let realRoot = tmp.appendingPathComponent("real-model-root", isDirectory: true)
        try fm.createDirectory(at: realRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try writeModelFixturePack(root: realRoot, assetId: "valid-one", baseWebP: baseWebP)
        let symRoot = tmp.appendingPathComponent("sym-model-root", isDirectory: true)
        try fm.createSymbolicLink(at: symRoot, withDestinationURL: realRoot)
        let symRootRes = PetAssetLoader.discoverModelPets(in: symRoot, allowedOwnerUIDs: [getuid()])
        #expect(symRootRes.modelPacks.isEmpty)
        #expect(!symRootRes.errors.isEmpty)

        // 2) UID ownership mismatch rejected when only UID 0 is permitted.
        if getuid() != 0 {
            let uidRes = PetAssetLoader.discoverModelPets(in: realRoot, allowedOwnerUIDs: [0])
            #expect(uidRes.modelPacks.isEmpty)
            #expect(!uidRes.errors.isEmpty)
        }

        // 3) Mixed directory: one valid pack alongside invalid/malicious/conflicting entries.
        let mixedRoot = tmp.appendingPathComponent("mixed-model-pets", isDirectory: true)
        try fm.createDirectory(at: mixedRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let validDir = try writeModelFixturePack(root: mixedRoot, assetId: "aaa-valid", baseWebP: baseWebP, manifestId: "shared-geom")

        // Duplicate manifest.id conflict (sorted after aaa-valid).
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "bbb-dup-id", baseWebP: baseWebP, manifestId: "shared-geom")
        // Symlinked pack directory.
        try fm.createSymbolicLink(at: mixedRoot.appendingPathComponent("ccc-symdir"), withDestinationURL: validDir)
        // Symlinked pet.json.
        let symJsonDir = mixedRoot.appendingPathComponent("ddd-symjson", isDirectory: true)
        try fm.createDirectory(at: symJsonDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try fm.createSymbolicLink(at: symJsonDir.appendingPathComponent("pet.json"), withDestinationURL: validDir.appendingPathComponent("pet.json"))
        try fm.copyItem(at: baseWebP, to: symJsonDir.appendingPathComponent("spritesheet.webp"))
        // Symlinked spritesheet.webp.
        let symSheetDir = mixedRoot.appendingPathComponent("eee-symsheet", isDirectory: true)
        try fm.createDirectory(at: symSheetDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try fm.copyItem(at: validDir.appendingPathComponent("pet.json"), to: symSheetDir.appendingPathComponent("pet.json"))
        try fm.createSymbolicLink(at: symSheetDir.appendingPathComponent("spritesheet.webp"), withDestinationURL: baseWebP)
        // Hardlinked spritesheet.webp.
        let hardlinkDir = mixedRoot.appendingPathComponent("fff-hardlink", isDirectory: true)
        try fm.createDirectory(at: hardlinkDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let hlManifest: [String: Any] = [
            "id": "fff-hardlink", "displayName": "HL", "spritesheetPath": "spritesheet.webp",
            "frame": ["width": 192, "height": 210], "animations": nativeAnimationsJSON()
        ]
        try JSONSerialization.data(withJSONObject: hlManifest).write(to: hardlinkDir.appendingPathComponent("pet.json"))
        hardlinkDir.appendingPathComponent("spritesheet.webp").path.withCString { dst in
            baseWebP.path.withCString { src in
                #expect(Darwin.link(src, dst) == 0)
            }
        }
        // World-writable pet.json (0666).
        let writableDir = try writeModelFixturePack(root: mixedRoot, assetId: "ggg-writable", baseWebP: baseWebP)
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: writableDir.appendingPathComponent("pet.json").path)
        // Non-standard spritesheetPath.
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "hhh-badpath", baseWebP: baseWebP, spritesheetPath: "alt.webp")
        // Reserved folder name mimicking a harness & guide pet.
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "codex", baseWebP: baseWebP, manifestId: "codex-fake")
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "stage-guide", baseWebP: baseWebP)
        // Reserved manifest.id mimicking a harness alias.
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "iii-spoof-id", baseWebP: baseWebP, manifestId: "claude")
        // EXIF-injected WebP.
        let exifWebP = tmp.appendingPathComponent("model-exif.webp")
        try injectWebPChunk(fourCC: "EXIF", payload: Array("meta".utf8), into: try Data(contentsOf: baseWebP)).write(to: exifWebP)
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "jjj-exif", baseWebP: exifWebP)
        // Missing extended rows (9 base rows only).
        var baseOnly: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout where !spec.isExtended {
            baseOnly[spec.key] = ["row": spec.row, "frames": spec.frameCount]
        }
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "kkk-short", baseWebP: baseWebP, animationsOverride: baseOnly)
        // Wrong frame dimensions.
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "lll-badframe", baseWebP: baseWebP, frameSize: (128, 128))
        // Oversized manifest (> 256 KiB).
        let bigDir = mixedRoot.appendingPathComponent("mmm-bigjson", isDirectory: true)
        try fm.createDirectory(at: bigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let pad = String(repeating: "z", count: PetAssetLoader.maxManifestBytes + 512)
        try Data("{\"id\":\"mmm-bigjson\",\"displayName\":\"\(pad)\",\"spritesheetPath\":\"spritesheet.webp\",\"frame\":{\"width\":192,\"height\":210},\"animations\":{}}".utf8)
            .write(to: bigDir.appendingPathComponent("pet.json"))
        try fm.copyItem(at: baseWebP, to: bigDir.appendingPathComponent("spritesheet.webp"))
        // Malformed directory name containing dot.
        _ = try writeModelFixturePack(root: mixedRoot, assetId: "bad.name", baseWebP: baseWebP)

        // User directory packs trying to shadow loaded model pack or use reserved `model:` prefix.
        let userPets = tmp.appendingPathComponent("spoof-user-pets", isDirectory: true)
        try fm.createDirectory(at: userPets, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "shadow-model.codex-pet", id: "aaa-valid", displayName: "Shadow Model")
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "shadow-id.codex-pet", id: "shared-geom", displayName: "Shadow ID")
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "prefix-spoof.codex-pet", id: "model:spoof", displayName: "Prefix Spoof")

        let discovery = PetAssetLoader.discoverAll(
            in: [userPets],
            preinstalledDirectory: nil,
            modelPetsDirectory: mixedRoot,
            allowedPreinstalledOwnerUIDs: [getuid()]
        )
        #expect(discovery.modelPacks.count == 1)
        #expect(discovery.modelPacks.first?.modelAssetId == "aaa-valid")
        #expect(discovery.userPacks.isEmpty)
        // 15 invalid/conflicting model entries + 3 spoofed user packs.
        #expect(discovery.errors.count >= 18)

        // Explicit `model:missing` never falls through to a user pack claiming the same bare name.
        let missingModelUser = tmp.appendingPathComponent("user-only-fallback", isDirectory: true)
        try fm.createDirectory(at: missingModelUser, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try writeLegacyPNGBundle(in: missingModelUser, dirName: "ghost.codex-pet", id: "ghost-orb", displayName: "Fake Ghost")
        let strictDiscovery = PetAssetLoader.discoverAll(in: [missingModelUser], preinstalledDirectory: nil, modelPetsDirectory: nil)
        let strictResolver = PetResolver(discovery: strictDiscovery)
        let ghostCfg = StageConfig.default.settingHarnessPet(for: .codex, to: "model:ghost-orb")
        let ghostRes = strictResolver.resolveHarness(for: .codex, config: ghostCfg)
        #expect(ghostRes.isProcedural)
        #expect(!ghostRes.isPreinstalledModel)
        #expect(ghostRes.fallbackReason == "selected_pack_unavailable")

        // Production search helpers never reference repository checkout paths.
        #expect(PetAssetLoader.preinstalledModelPetsDirectoryName == "model-pets")
        let dirs = PetAssetLoader.defaultSearchDirectories(config: .default, environment: ["ORCA_PET_STAGE_NO_DEFAULT_PETS": "1"])
        #expect(!dirs.contains { $0.path.contains("assets/model-pets") || $0.path.contains("assets/harness-pets") })
    }

    @Test("Proxy fallback prefers namespaced orca:<slug> keys over flat <slug> and never confuses flat orca-<slug>")
    func testProxyFallbackNamespacedOrcaIsolation() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let userPets = tmp.appendingPathComponent("user-pets", isDirectory: true)
        try FileManager.default.createDirectory(at: userPets, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        _ = try writeLegacyPNGBundle(in: userPets, dirName: "named-skin.codex-pet", id: "named-skin", displayName: "Named Skin", color: BotRGB(hex: 0x11AA22))
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "flat-skin.codex-pet", id: "flat-skin", displayName: "Flat Skin", color: BotRGB(hex: 0x557799))
        _ = try writeLegacyPNGBundle(in: userPets, dirName: "dash-skin.codex-pet", id: "dash-skin", displayName: "Dash Skin", color: BotRGB(hex: 0xDD3311))

        let discovery = PetAssetLoader.discoverAll(in: [userPets], preinstalledDirectory: nil, modelPetsDirectory: nil)
        #expect(discovery.errors.isEmpty)
        let resolver = PetResolver(discovery: discovery)
        let registry = BotRegistry(botsDirectory: tmp.appendingPathComponent("bots"), scanImmediately: false)

        // 1) Coexisting `orca:helper`, flat `helper`, and flat `orca-helper`: namespaced `orca:helper` wins without registry.
        var cfg = StageConfig.default.settingProxyBot(for: .codex, to: "helper")
        cfg.botColors["orca:helper"] = "#11AA22"
        cfg.botColors["helper"] = "#557799"
        cfg.botColors["orca-helper"] = "#DD3311"
        cfg.botPets["orca:helper"] = "named-skin"
        cfg.botPets["helper"] = "flat-skin"
        cfg.botPets["orca-helper"] = "dash-skin"

        let namedFallback = resolver.resolveHarness(for: .codex, config: cfg, orcaBotRegistry: nil)
        #expect(namedFallback.proxyBotId == "helper")
        #expect(namedFallback.assignedPetPackId == "named-skin")
        #expect(namedFallback.accentColorHex == "#11AA22")

        let namedWithRegistry = resolver.resolveHarness(for: .codex, config: cfg, orcaBotRegistry: registry)
        #expect(namedWithRegistry.assignedPetPackId == "named-skin")
        #expect(namedWithRegistry.accentColorHex == "#11AA22")

        // When `orca:helper` uses procedural (so accent comes directly from fallback `proxyProfile`), `orca:helper` color still wins.
        cfg.botPets["orca:helper"] = PetResolver.proceduralPackToken
        let namedProc = resolver.resolveHarness(for: .codex, config: cfg, orcaBotRegistry: nil)
        #expect(namedProc.isProcedural)
        #expect(namedProc.accentColorHex == "#11AA22")

        // 2) Removing `orca:helper` falls back to flat `helper`, never flat `orca-helper`.
        cfg.botColors.removeValue(forKey: "orca:helper")
        cfg.botPets.removeValue(forKey: "orca:helper")
        let flatFallback = resolver.resolveHarness(for: .codex, config: cfg, orcaBotRegistry: nil)
        #expect(flatFallback.assignedPetPackId == "flat-skin")
        #expect(flatFallback.accentColorHex == "#557799")

        // 3) Only flat `orca-helper` present: proxy `helper` must not borrow `orca-helper` color or skin.
        cfg.botColors.removeValue(forKey: "helper")
        cfg.botPets.removeValue(forKey: "helper")
        let dashOnlyFallback = resolver.resolveHarness(for: .codex, config: cfg, orcaBotRegistry: nil)
        #expect(dashOnlyFallback.assignedPetPackId != "dash-skin")
        #expect(dashOnlyFallback.accentColorHex != "#DD3311")

        // Distinct flat `orca-helper` bot still keeps its own color and skin intact.
        let dashProfile = registry.profile(for: "orca-helper", config: cfg)
        #expect(dashProfile.accentColorHex == "#DD3311")
        #expect(resolver.resolvePack(for: dashProfile, config: cfg).id == "dash-skin")
    }

    @Test("PetAssetLoader.isValidModelAssetId enforces lowercase ^[a-z0-9][a-z0-9_-]{0,63}$")
    func testModelAssetIdLowercaseValidation() {
        #expect(PetAssetLoader.isValidModelAssetId("my-pet_01") == true)
        #expect(PetAssetLoader.isValidModelAssetId("a") == true)
        #expect(PetAssetLoader.isValidModelAssetId("MyPet") == false)
        #expect(PetAssetLoader.isValidModelAssetId("my_Pet") == false)
        #expect(PetAssetLoader.isValidModelAssetId("-bad") == false)
        #expect(PetAssetLoader.isValidModelAssetId("") == false)
        #expect(PetAssetLoader.isValidModelAssetId(String(repeating: "a", count: 65)) == false)
    }
}
