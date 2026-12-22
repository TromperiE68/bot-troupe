import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Stage v1.1 Stardew Valley Nano Banana VFX Asset Integrity, Layout & Choreography Tests")
struct StardewVFXTests {
    @Test("All 26 Stardew Valley VFX assets decode cleanly with expected dimensions, transparency, and lightweight footprint")
    func testAllEmbeddedAssetsIntegrityAndTransparency() {
        #expect(StardewVFXAssetKey.allCases.count == 26)
        #expect(StardewVFXAssetStore.totalEmbeddedBytes > 50_000)
        #expect(StardewVFXAssetStore.totalEmbeddedBytes < 2 * 1024 * 1024)

        let store = StardewVFXAssetStore()
        for key in StardewVFXAssetKey.allCases {
            let loaded = store.loadPNGData(for: key)
            #expect(loaded != nil, "Missing PNG payload for \(key.rawValue)")
            guard let loaded else { continue }
            #expect(loaded.data.count > 500, "Suspiciously tiny PNG for \(key.rawValue)")

            let image = store.image(for: key)
            #expect(image != nil, "Failed to decode CGImage for \(key.rawValue)")
            guard let img = image else { continue }
            #expect(img.width == key.expectedPixelSize, "\(key.rawValue) width \(img.width) != \(key.expectedPixelSize)")
            #expect(img.height == key.expectedPixelSize, "\(key.rawValue) height \(img.height) != \(key.expectedPixelSize)")

            // Render to RGBA buffer to verify real transparency, non-empty artwork, and zero magenta chroma residual.
            let w = img.width
            let h = img.height
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: &pixels,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                Issue.record("Failed to create CGContext for \(key.rawValue)")
                continue
            }
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))

            var opaqueCount = 0
            var transparentCount = 0
            var magentaResidualCount = 0
            for idx in stride(from: 0, to: pixels.count, by: 4) {
                let r = Int(pixels[idx])
                let g = Int(pixels[idx + 1])
                let b = Int(pixels[idx + 2])
                let a = Int(pixels[idx + 3])
                if a == 0 {
                    transparentCount += 1
                } else {
                    if a >= 180 { opaqueCount += 1 }
                    if a > 30 {
                        // Un-premultiply approximately to check for chroma-key neon magenta bleed
                        let ur = min(255, (r * 255) / a)
                        let ug = min(255, (g * 255) / a)
                        let ub = min(255, (b * 255) / a)
                        if ur > 165 && ub > 165 && ug < 95 && (min(ur, ub) - ug) > 50 {
                            magentaResidualCount += 1
                        }
                    }
                }
            }
            #expect(opaqueCount > 120, "\(key.rawValue) has too few opaque pixels (\(opaqueCount))")
            #expect(transparentCount > 200, "\(key.rawValue) lacks transparent background margin")
            #expect(magentaResidualCount == 0, "\(key.rawValue) leaked \(magentaResidualCount) magenta chroma pixel(s)")
        }
    }

    @Test("On-disk Resources/VFX PNGs match embedded binary payloads SHA-256 byte-for-byte")
    func testDiskAndEmbeddedSHA256Parity() throws {
        // Locate Sources/OrcaPetStageCore/Resources/VFX relative to this test file
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoStageApp = thisFile
            .deletingLastPathComponent() // OrcaPetStageCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // stage-app
        let vfxDir = repoStageApp
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent("OrcaPetStageCore", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("VFX", isDirectory: true)

        for key in StardewVFXAssetKey.allCases {
            let diskURL = vfxDir.appendingPathComponent(key.filename, isDirectory: false)
            #expect(FileManager.default.fileExists(atPath: diskURL.path), "Missing disk PNG \(key.filename)")
            let diskData = try Data(contentsOf: diskURL)
            let embeddedData = StardewVFXEmbeddedAssets.pngData(forKey: key.rawValue)
            #expect(embeddedData == diskData, "Embedded data diverges from Resources/VFX/\(key.filename)")

            let digest = SHA256.hash(data: diskData).map { String(format: "%02x", $0) }.joined()
            #expect(StardewVFXEmbeddedAssets.sha256ByKey[key.rawValue] == digest)
        }
    }

    @Test("All 19 StageParticleKind cases map to valid Stardew VFX frames and stay strictly within view bounds")
    func testAllParticleKindsLayoutAndBounds() {
        let viewBounds = CGRect(x: 0, y: 0, width: 132, height: 140)
        let baseRect = CGRect(x: 18, y: 10, width: 96, height: 104)

        for kind in StageParticleKind.allCases {
            let frames = StardewVFXAssetKey.frames(for: kind)
            #expect(!frames.isEmpty, "No frames mapped for \(kind.rawValue)")

            for hasAct in [false, true] {
                for hasCount in [false, true] {
                    for mirrored in [false, true] {
                        let layers = StardewVFXLayoutPlanner.planLayers(
                            kind: kind,
                            baseRect: baseRect,
                            viewBounds: viewBounds,
                            hasActivityBadge: hasAct,
                            hasSessionCountBadge: hasCount,
                            facingMirrored: mirrored,
                            now: 12.34
                        )
                        #expect(!layers.isEmpty, "Empty VFX layout for \(kind.rawValue)")
                        for layer in layers {
                            #expect(layer.rect.width >= 10 && layer.rect.height >= 10)
                            #expect(layer.rect.minX >= viewBounds.minX)
                            #expect(layer.rect.minY >= viewBounds.minY)
                            #expect(layer.rect.maxX <= viewBounds.maxX)
                            #expect(layer.rect.maxY <= viewBounds.maxY)
                            #expect(layer.alpha > 0.0 && layer.alpha <= 1.0)
                            #expect(StardewVFXAssetStore.shared.image(for: layer.asset) != nil)
                        }
                    }
                }
            }
        }
    }

    @Test("Cross-bot interaction timing delivers parcel cleanly at 68% and blooms receiver starburst")
    func testInteractionTwoPhaseTiming() {
        let launch = StardewInteractionTiming.evaluate(overallProgress: 0.12)
        #expect(launch.senderBurst > 0.5)
        #expect(launch.flightProgress > 0.0 && launch.flightProgress < 0.25)
        #expect(launch.receiverBurst == 0.0)
        #expect(launch.parcelAlpha == 1.0)

        let midFlight = StardewInteractionTiming.evaluate(overallProgress: 0.40)
        #expect(midFlight.flightProgress > 0.45 && midFlight.flightProgress < 0.65)
        #expect(midFlight.receiverBurst == 0.0)
        #expect(midFlight.parcelAlpha == 1.0)

        let arrival = StardewInteractionTiming.evaluate(overallProgress: 0.68)
        #expect(arrival.flightProgress == 1.0)
        #expect(arrival.receiverBurst > 0.25)
        #expect(arrival.parcelAlpha == 1.0)

        let peakBloom = StardewInteractionTiming.evaluate(overallProgress: 0.80)
        #expect(peakBloom.flightProgress == 1.0)
        #expect(peakBloom.receiverBurst > 0.95)
        #expect(peakBloom.receiverBurstPhase >= 0.48)
        #expect(peakBloom.parcelAlpha == 0.0)
    }

    @Test("Offscreen CoreGraphics compositing of Stardew VFX succeeds on both light and dark canvases")
    func testDualBackgroundCompositeSmoke() {
        let cs = CGColorSpaceCreateDeviceRGB()
        for bg: [CGFloat] in [[0.95, 0.94, 0.91, 1.0], [0.10, 0.11, 0.15, 1.0]] {
            guard let ctx = CGContext(
                data: nil,
                width: 160,
                height: 160,
                bitsPerComponent: 8,
                bytesPerRow: 160 * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                Issue.record("Failed to allocate offscreen CGContext")
                return
            }
            ctx.setFillColor(CGColor(srgbRed: bg[0], green: bg[1], blue: bg[2], alpha: bg[3]))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
            let layers = StardewVFXLayoutPlanner.planLayers(
                kind: .proud,
                baseRect: CGRect(x: 32, y: 16, width: 96, height: 104),
                viewBounds: CGRect(x: 0, y: 0, width: 160, height: 160),
                hasActivityBadge: true,
                hasSessionCountBadge: true,
                facingMirrored: false,
                now: 1.25
            )
            for layer in layers {
                guard let img = StardewVFXAssetStore.shared.image(for: layer.asset) else {
                    Issue.record("Missing image for \(layer.asset.rawValue)")
                    return
                }
                ctx.draw(img, in: layer.rect)
            }
            #expect(ctx.makeImage() != nil)
        }
    }

    @Test("Walking and dashing dust spawn behind the bot heel and flip horizontally with movement direction")
    func testDustDirectionFollowsBotMovement() {
        let viewBounds = CGRect(x: 0, y: 0, width: 132, height: 140)
        let baseRect = CGRect(x: 18, y: 10, width: 96, height: 104)

        for kind in [StageParticleKind.walkDust, StageParticleKind.dashDust] {
            let movingLeftEarly = StardewVFXLayoutPlanner.planLayers(
                kind: kind,
                baseRect: baseRect,
                viewBounds: viewBounds,
                hasActivityBadge: false,
                hasSessionCountBadge: false,
                facingMirrored: false,
                facingLeft: true,
                activityLevel: .high,
                now: 0.05
            )
            let movingLeftLate = StardewVFXLayoutPlanner.planLayers(
                kind: kind,
                baseRect: baseRect,
                viewBounds: viewBounds,
                hasActivityBadge: false,
                hasSessionCountBadge: false,
                facingMirrored: false,
                facingLeft: true,
                activityLevel: .high,
                now: 0.30
            )
            let movingRightEarly = StardewVFXLayoutPlanner.planLayers(
                kind: kind,
                baseRect: baseRect,
                viewBounds: viewBounds,
                hasActivityBadge: false,
                hasSessionCountBadge: false,
                facingMirrored: false,
                facingLeft: false,
                activityLevel: .high,
                now: 0.05
            )
            let movingRightLate = StardewVFXLayoutPlanner.planLayers(
                kind: kind,
                baseRect: baseRect,
                viewBounds: viewBounds,
                hasActivityBadge: false,
                hasSessionCountBadge: false,
                facingMirrored: false,
                facingLeft: false,
                activityLevel: .high,
                now: 0.30
            )

            #expect(movingLeftEarly.count == 1 && movingRightEarly.count == 1)
            // Moving LEFT: dust spawns at RIGHT heel (midX > baseRect.midX), drifts further right, unmirrored (tail right).
            #expect(movingLeftEarly[0].rect.midX > baseRect.midX)
            #expect(movingLeftLate[0].rect.midX >= movingLeftEarly[0].rect.midX)
            #expect(movingLeftEarly[0].mirrored == false)

            // Moving RIGHT: dust spawns at LEFT heel (midX < baseRect.midX), drifts further left, mirrored (tail left).
            #expect(movingRightEarly[0].rect.midX < baseRect.midX)
            #expect(movingRightLate[0].rect.midX <= movingRightEarly[0].rect.midX)
            #expect(movingRightEarly[0].mirrored == true)
        }
    }

    @Test("All tail-bearing emote bubbles (thought, waiting, asking) strictly point toward the bot across all badge states")
    func testEmoteBubbleTailsPointTowardBot() {
        let viewBounds = CGRect(x: 0, y: 0, width: 132, height: 140)
        let baseRect = CGRect(x: 18, y: 10, width: 96, height: 104)

        for hasAct in [false, true] {
            for hasCount in [false, true] {
                for kind in [StageParticleKind.thought, .waiting] {
                    let layers = StardewVFXLayoutPlanner.planLayers(
                        kind: kind,
                        baseRect: baseRect,
                        viewBounds: viewBounds,
                        hasActivityBadge: hasAct,
                        hasSessionCountBadge: hasCount,
                        facingMirrored: false,
                        now: 2.0
                    )
                    #expect(layers.count == 1)
                    let layer = layers[0]
                    // Native tail is bottom-left (↙):
                    // - Left of bot (`midX < baseRect.midX`) MUST mirror (`mirrored == true`) so tail points ↘ at bot.
                    // - Right of bot (`midX >= baseRect.midX`) MUST NOT mirror (`mirrored == false`) so tail points ↙ at bot.
                    if layer.rect.midX < baseRect.midX {
                        #expect(layer.mirrored == true, "\(kind.rawValue) on left must mirror so tail points at bot")
                    } else {
                        #expect(layer.mirrored == false, "\(kind.rawValue) on right must keep unmirrored tail pointing at bot")
                    }
                }

                // `emote_asking` has an asymmetric `?` glyph + bottom-left tail (↙):
                // MUST always stay unmirrored AND sit on the right side so `?` is upright and tail points ↙ at bot.
                let askingLayers = StardewVFXLayoutPlanner.planLayers(
                    kind: .asking,
                    baseRect: baseRect,
                    viewBounds: viewBounds,
                    hasActivityBadge: hasAct,
                    hasSessionCountBadge: hasCount,
                    facingMirrored: false,
                    now: 2.0
                )
                #expect(askingLayers.count == 1)
                #expect(askingLayers[0].mirrored == false)
                #expect(askingLayers[0].rect.midX >= baseRect.midX)
            }
        }
    }

    @Test("Cross-bot StageHelper --handoff / POST /interaction preserves orca: namespace and drives live two-phase choreography")
    func testCrossBotOrcaNamespaceHandoffEndToEnd() throws {
        // 1. HookAdapterParser preserves `orca:sakiko` & `orca:mutsumi`, defaults source to `orca`, rejects equivalent self-handoff.
        let parsed = HookAdapterParser.parse(
            arguments: ["--handoff", "orca:sakiko", "orca:mutsumi", "handoff", "交给你跟进"],
            environment: [:]
        )
        guard case .success(.handoff(let handoffArgs)) = parsed else {
            Issue.record("Expected --handoff with orca: endpoints to parse")
            return
        }
        #expect(handoffArgs.fromBot == "orca:sakiko")
        #expect(handoffArgs.toBot == "orca:mutsumi")
        #expect(handoffArgs.source == "orca")
        #expect(handoffArgs.kind == .handoff)

        #expect(HookAdapterParser.parse(arguments: ["--handoff", "orca:sakiko", "sakiko"], environment: [:]) == .failure(.invalidHandoff))

        // 2. StageRouteDispatcher POST /interaction + SessionStore preserve `orca:sakiko` / `orca:mutsumi` (never flatten to `orca-sakiko`).
        let clock = ManualSessionClock(wallMs: 60_000_000, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-live-ix", hookWrittenAtMs: 59_999_000)
        for (bot, sid) in [("sakiko", "sess-sakiko"), ("mutsumi", "sess-mutsumi")] {
            _ = store.ingest(
                event: Event(
                    source: .orca,
                    harness: .orca,
                    eventId: "evt-\(bot)-work",
                    occurredAtMs: 60_000_000,
                    state: .working,
                    sessionId: sid,
                    activity: .coding,
                    connectionId: "orca-live-ix",
                    bot: bot,
                    displayName: bot.capitalized
                ),
                context: .default
            )
        }

        let token = String(repeating: "a", count: 32)
        let dispatcher = StageRouteDispatcher(
            port: 19882,
            authToken: token,
            version: "1.0.0",
            sessionStore: store,
            snapshotContextProvider: { .default },
            onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            nowProvider: { 60_000.0 }
        )

        let body = try JSONSerialization.data(withJSONObject: [
            "fromBot": "orca:sakiko",
            "toBot": "orca:mutsumi",
            "kind": "handoff",
            "summary": "交给你跟进",
            "durationSec": 6.0
        ])
        let resp = dispatcher.handle(ParsedHTTPRequest(
            method: "POST",
            path: "/interaction",
            headers: [
                "host": "127.0.0.1:19882",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: body
        ))
        #expect(resp.statusCode == 200)

        let snap = store.snapshot()
        #expect(snap.activeInteractions.count == 1)
        #expect(snap.activeInteractions[0].fromBot == "orca:sakiko")
        #expect(snap.activeInteractions[0].toBot == "orca:mutsumi")

        // 3. StageStateMachine matches live `orca:sakiko` & `orca:mutsumi` directly (zero phantom `orca:orca-*` bots)
        //    and plays sender handoff + receiver Stage 1 waving -> Stage 2 reply at 68%.
        var t = 60_000.0
        let sm = StageStateMachine(config: .default, stageWidth: 1200.0)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        sm.applySnapshot(snap, now: t)

        #expect(sm.bots["orca:orca-sakiko"] == nil)
        #expect(sm.bots["orca:orca-mutsumi"] == nil)
        let activeIx = sm.activeInteractions(now: t)
        #expect(activeIx.count == 1)
        #expect(activeIx[0].fromBot == "orca:sakiko")
        #expect(activeIx[0].toBot == "orca:mutsumi")
        #expect(sm.bots["orca:sakiko"]?.interactionRole == .sender)
        #expect(sm.bots["orca:sakiko"]?.preferredExtendedKey == "handoff")
        #expect(sm.bots["orca:mutsumi"]?.interactionRole == .receiver)
        #expect(sm.bots["orca:mutsumi"]?.animation == .waving)
        #expect(sm.bots["orca:mutsumi"]?.preferredExtendedKey == nil)

        // Advance past 68% arrival (6.0 * 0.68 = 4.08s) -> Mutsumi enters reply pose without fabricated text.
        for _ in 0..<42 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["orca:mutsumi"]?.preferredExtendedKey == "reply")
        #expect(sm.bots["orca:mutsumi"]?.bubble == nil)
    }

    @Test("AnimationActivityLevel defaults to calm medium, scales cadence across tiers, and off freezes pets statically in place")
    func testAnimationActivityLevelsAndStaticOffMode() throws {
        // Default tier is calmer than high, and low is calmer than medium.
        #expect(StageConfig.default.animationActivity == .medium)
        #expect(AnimationActivityLevel.low.cadenceScale < AnimationActivityLevel.medium.cadenceScale)
        #expect(AnimationActivityLevel.medium.cadenceScale < AnimationActivityLevel.high.cadenceScale)
        #expect(AnimationActivityLevel.low.strollPauseMultiplier > AnimationActivityLevel.medium.strollPauseMultiplier)
        #expect(AnimationActivityLevel.medium.strollPauseMultiplier > AnimationActivityLevel.high.strollPauseMultiplier)
        #expect(AnimationActivityLevel.off.isStaticOff == true)

        // Legacy config without animationActivity decodes cleanly to `.medium`; snake_case & camelCase round-trip.
        let legacyJSON = #"{"schemaVersion":2,"displayMode":"follow"}"#.data(using: .utf8)!
        let legacyCfg = try JSONDecoder().decode(StageConfig.self, from: legacyJSON)
        #expect(legacyCfg.animationActivity == .medium)

        let snakeJSON = #"{"schemaVersion":2,"animation_activity":"off"}"#.data(using: .utf8)!
        let snakeCfg = try JSONDecoder().decode(StageConfig.self, from: snakeJSON)
        #expect(snakeCfg.animationActivity == .off)

        let patchRes = StageConfigPatch.fromHTTPJSONObject([
            "animation_activity": "low"
        ], allowedPackIds: [])
        #expect(!patchRes.hasRejections)
        #expect(patchRes.patch.animationActivity == .low)

        // VFX planner returns empty layers & bucket 0 when animationActivity == .off.
        let viewBounds = CGRect(x: 0, y: 0, width: 132, height: 140)
        let baseRect = CGRect(x: 18, y: 10, width: 96, height: 104)
        #expect(StardewVFXLayoutPlanner.animationBucket(for: .thought, now: 12.5, activityLevel: .off) == 0)
        #expect(StardewVFXLayoutPlanner.planLayers(
            kind: .thought,
            baseRect: baseRect,
            viewBounds: viewBounds,
            hasActivityBadge: false,
            hasSessionCountBadge: false,
            facingMirrored: false,
            activityLevel: .off,
            now: 12.5
        ).isEmpty)

        // StageStateMachine under `.off`: freezes frame 0, disables strolling & click hops, neutral secondary motion, zero 60fps spin.
        var offCfg = StageConfig.default
        offCfg.animationActivity = .off
        let sm = StageStateMachine(config: offCfg, stageWidth: 1200.0)
        sm.setFrameDurationsProvider { _, _ in [0.1, 0.1, 0.1, 0.1] }

        var t: Double = 50_000.0
        sm.handleEvent(bot: "codex", state: .working, activity: .coding, now: t)
        sm.tick(dt: 0.1, now: t + 0.1)
        let startX = try #require(sm.bots["codex"]?.x)

        // Click should show a bubble without starting hop/wave animation.
        _ = sm.handlePetClicked(botId: "codex", now: t + 0.2)
        #expect(sm.bots["codex"]?.clickReactionStartedAt == nil)
        #expect(sm.bots["codex"]?.clickReactionEndsAt == nil)

        // Advance 30 seconds: zero horizontal displacement, frozen at frame 0, neutral secondary motion, no 60fps spin.
        for _ in 0..<60 {
            t += 0.5
            sm.tick(dt: 0.5, now: t)
        }
        let bot = try #require(sm.bots["codex"])
        #expect(bot.x == startX)
        #expect(bot.isMoving == false)
        #expect(bot.frameIndex == 0)
        #expect(sm.secondaryMotionProfile(for: "codex", now: t) == .neutral)
        #expect(sm.needsHighRefreshRate(now: t) == false)
    }
}
