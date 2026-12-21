import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Integration Wiring: Preview Lifecycle, BubbleStyle Guards & Multi-Track Regression")
struct IntegrationWiringTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-int-\(UUID().uuidString)", isDirectory: true)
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
            "name": name,
            "avatarColor": "#6C9BD2",
            "agent": "synthetic-ignored-model"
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
        ctx.setFillColor(CGColor(srgbRed: 0.4, green: 0.7, blue: 0.5, alpha: 1.0))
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

    private func makeHTTPRequest(
        method: String = "POST",
        path: String,
        port: UInt16 = 29888,
        token: String = "0123456789abcdef0123456789abcdef",
        bodyObject: [String: Any]
    ) throws -> ParsedHTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: bodyObject)
        return ParsedHTTPRequest(
            method: method,
            path: path,
            headers: [
                "host": "127.0.0.1:\(port)",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: body
        )
    }

    // MARK: - 1. HTTP BubbleStyle Write Validation & Field Docs

    @Test("HTTP routes and EventDecoder reject forged bubbleStyle / bubble_style keys with 403 while Field Docs documents bubbleStyle")
    func testBubbleStyleHTTPRejectionAndFieldDocs() throws {
        let port: UInt16 = 29888
        let token = String(repeating: "a", count: 32)
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let dispatcher = StageRouteDispatcher(
            port: port,
            authToken: token,
            sessionStore: store,
            snapshotContextProvider: { .default },
            onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            nowProvider: { Double(clock.now().wallMs) / 1000.0 }
        )

        for key in ["bubbleStyle", "bubble_style"] {
            // /config always 403
            let cfgReq = try makeHTTPRequest(path: "/config", port: port, token: token, bodyObject: [key: "orange"])
            #expect(dispatcher.handle(cfgReq).statusCode == 403)

            // /event v2 rejects forged config key
            let ev2Req = try makeHTTPRequest(path: "/event", port: port, token: token, bodyObject: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "codex",
                "event_id": "evt-\(key)",
                "occurred_at_ms": clock.now().wallMs,
                "state": "working",
                key: "orange"
            ])
            #expect(dispatcher.handle(ev2Req).statusCode == 403)

            // /orca/presentation rejects smuggled bubbleStyle
            let presReq = try makeHTTPRequest(path: "/orca/presentation", port: port, token: token, bodyObject: [
                "orca_split_named_bots": true,
                key: "orange"
            ])
            #expect(dispatcher.handle(presReq).statusCode == 403)

            // /bubble rejects smuggled bubbleStyle
            let bubbleReq = try makeHTTPRequest(path: "/bubble", port: port, token: token, bodyObject: [
                "bot": "codex",
                "text": "Hello",
                key: "orange"
            ])
            #expect(dispatcher.handle(bubbleReq).statusCode == 403)

            // /interaction rejects smuggled bubbleStyle
            let ixReq = try makeHTTPRequest(path: "/interaction", port: port, token: token, bodyObject: [
                "from_bot": "alpha",
                "to_bot": "beta",
                "kind": "handoff",
                key: "orange"
            ])
            #expect(dispatcher.handle(ixReq).statusCode == 403)
        }

        let enFields = SettingsConfigFieldDoc.allFields(language: .en)
        let zhFields = SettingsConfigFieldDoc.allFields(language: .zh)
        #expect(enFields.contains(where: { $0.key == "bubbleStyle" && $0.defaultText == "orange" }))
        #expect(zhFields.contains(where: { $0.key == "bubbleStyle" && $0.defaultText == "orange" }))
    }

    // MARK: - 2. Preview Lifecycle: Save, Cancel, Esc, Window Close, Idle Try-On, Rapid Switch & Auto Override

    @Test("Preview lifecycle handles idle try-on, rapid switching including Auto, cancel/Esc/window-close zero-write restore, and save commit")
    func testPreviewLifecycleEndToEnd() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        let petsDir = tmp.appendingPathComponent("pets", isDirectory: true)
        let cfgURL = tmp.appendingPathComponent("config.json")
        try writeBotManifest(in: botsDir, slug: "alpha", name: "Alpha")
        try writePetPack(in: petsDir, dirName: "alpha-auto.codex-pet", id: "alpha-auto", displayName: "Alpha Auto")
        try writePetPack(in: petsDir, dirName: "pack-b.codex-pet", id: "pack-b", displayName: "Pack B")
        try writePetPack(in: petsDir, dirName: "pack-c.codex-pet", id: "pack-c", displayName: "Pack C")

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let resolver = PetResolver(discovery: PetAssetLoader.discoverAll(in: [petsDir]))
        let store = ConfigStore(fileURL: cfgURL)
        let initialWrite = try store.write(
            StageConfig.default.settingOrcaBotPet(for: "orca:alpha", to: "pack-b"),
            expectation: .any
        )
        let initialRev = initialWrite.revision

        let coordinator = StagePreviewCoordinator()
        var viewState = SettingsViewState()
        let options = SettingsReducer.buildOrcaBotSkinOptions(
            selectedPackId: "pack-b",
            autoResolvedPetName: "Alpha Auto",
            discoveredPacks: resolver.availableSkinOptions(for: nil).map {
                SettingsSkinDescriptor(id: $0.selectionId, displayName: $0.manifest.displayName, isPreinstalled: $0.isPreinstalled)
            },
            language: .en
        )

        // Open picker for idle bot "alpha" (currently bound to "pack-b").
        _ = SettingsReducer.reduce(
            state: &viewState,
            action: .openOrcaBotSkinPicker(botId: "alpha", displayName: "Alpha", selectedPackId: "pack-b", options: options)
        )
        #expect(viewState.skinPicker?.originalPackId == "pack-b")

        // Rapid switch: pack-c -> Auto (nil) -> __procedural__ -> pack-c
        let now = 1000.0
        var lastGen: UInt64 = 0
        for (idx, candidate) in ["pack-c", nil, PetResolver.proceduralPackToken, "pack-c"].enumerated() {
            let effects = SettingsReducer.reduce(state: &viewState, action: .previewSkinOption(packId: candidate))
            #expect(effects == [.previewSkin(target: .orcaBot(botId: "alpha"), packId: candidate)])

            let req = StagePetPreviewRequest(target: .orcaBot(botId: "alpha"), petPackId: candidate)
            let began = coordinator.beginPreview(request: req, hasLiveStageBot: false, now: now + Double(idx) * 0.1)
            #expect(began.state.generation > lastGen)
            lastGen = began.state.generation

            // Verify previewConfig clears explicit saved pack when previewing Auto (nil).
            let previewCfg = StagePreviewCoordinator.previewConfig(
                base: store.loadResult().config,
                target: .orcaBot(botId: "alpha"),
                petPackId: candidate
            )
            let resolved = resolver.resolvePack(for: registry.profile(for: "orca:alpha", config: previewCfg), config: previewCfg)
            if candidate == nil {
                #expect(resolved.id == "alpha-auto")
            } else if candidate == PetResolver.proceduralPackToken {
                #expect(resolved.isProcedural)
            } else {
                #expect(resolved.id == "pack-c")
            }
        }

        // Window close / Esc cancels active picker and clears preview with ZERO disk write.
        let closeDecision = SettingsWindowClosePolicy.evaluate(windowIsVisible: { false }, onShouldClose: { false })
        #expect(closeDecision.shouldRemoveKeyMonitor)
        let cancelEffects = SettingsReducer.reduce(state: &viewState, action: .cancelSkinPicker)
        #expect(cancelEffects == [.cancelSkinPreview(target: .orcaBot(botId: "alpha"), restorePackId: "pack-b")])
        #expect(viewState.skinPicker == nil)
        #expect(coordinator.cancelPreview(target: .orcaBot(botId: "alpha")) != nil)
        #expect(coordinator.activePreview(at: now + 1.0) == nil)
        #expect(store.loadResult().revision == initialRev)
        #expect(store.loadResult().config.selectedOrcaBotPet(for: "orca:alpha") == "pack-b")

        // Reopen -> preview pack-c -> Confirm -> persists without altering bubbleStyle or other bots.
        _ = SettingsReducer.reduce(
            state: &viewState,
            action: .openOrcaBotSkinPicker(botId: "alpha", displayName: "Alpha", selectedPackId: "pack-b", options: options)
        )
        _ = SettingsReducer.reduce(state: &viewState, action: .previewSkinOption(packId: "pack-c"))
        _ = coordinator.beginPreview(
            request: StagePetPreviewRequest(target: .orcaBot(botId: "alpha"), petPackId: "pack-c"),
            hasLiveStageBot: false,
            now: now + 2.0
        )
        let confirmEffects = SettingsReducer.reduce(state: &viewState, action: .confirmSkinPicker)
        #expect(confirmEffects == [.commitSkin(target: .orcaBot(botId: "alpha"), packId: "pack-c")])
        _ = try store.update { cfg in
            cfg = cfg.settingOrcaBotPet(for: "orca:alpha", to: "pack-c")
        }
        _ = coordinator.reset()
        _ = SettingsReducer.reduce(state: &viewState, action: .skinSaveSucceeded(target: .orcaBot(botId: "alpha"), packId: "pack-c"))
        #expect(viewState.skinPicker == nil)
        #expect(coordinator.activePreview(at: now + 2.1) == nil)
        #expect(store.loadResult().config.selectedOrcaBotPet(for: "orca:alpha") == "pack-c")
        #expect(store.loadResult().config.bubbleStyle == .orange)
    }

    // MARK: - 3. Real-Task Recovery After Preview & BubbleStyle Round-Trip Across Tools/Bots

    @Test("Real live task stays intact through preview/cancel and BubbleStyle round-trip survives skin edits and restart")
    func testRealTaskRecoveryAndBubbleStyleRoundTrip() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfgURL = tmp.appendingPathComponent("config.json")
        let store1 = ConfigStore(fileURL: cfgURL)
        // Clean config defaults to unified .orange
        #expect(store1.loadResult().config.bubbleStyle == .orange)

        // Setting .orange stays .orange
        _ = try store1.update { $0.bubbleStyle = .orange }
        // Change skins on both a non-Orca harness (codex) and a named Orca bot (alpha) -> must NOT alter bubbleStyle
        _ = try store1.update { cfg in
            cfg = cfg.settingHarnessPet(for: .codex, to: PetResolver.proceduralPackToken)
            cfg = cfg.settingOrcaBotPet(for: "orca:alpha", to: PetResolver.proceduralPackToken)
        }
        // Simulated restart with fresh ConfigStore
        let store2 = ConfigStore(fileURL: cfgURL)
        let restarted = store2.loadResult().config
        #expect(restarted.bubbleStyle == .orange)
        #expect(restarted.selectedHarnessPet(for: .codex) == PetResolver.proceduralPackToken)
        #expect(restarted.selectedOrcaBotPet(for: "orca:alpha") == PetResolver.proceduralPackToken)

        // Legacy `.default` assignment remains unified `.orange` across reload
        _ = try store2.update { $0.bubbleStyle = .default }
        #expect(ConfigStore(fileURL: cfgURL).loadResult().config.bubbleStyle == .orange)

        // Real live asking task on StageStateMachine survives ephemeral preview + cancel untouched.
        let clock = ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 100_000)
        let sessionStore = SessionStore(clock: clock)
        _ = sessionStore.beginPendingHandshake(harness: .orca, connectionId: "orca-live", hookWrittenAtMs: 1_766_179_000_000)
        let askingEvent = Event(
            source: .orca,
            harness: .orca,
            eventId: "evt-asking-1",
            occurredAtMs: 1_766_179_001_000,
            state: .asking,
            sessionId: "sess-1",
            activity: .asking,
            hostBundle: WindowTrackerCore.orcaBundleID,
            connectionId: "orca-live",
            bot: "alpha",
            displayName: "Alpha"
        )
        let ingest = sessionStore.ingest(event: askingEvent, provenance: .authenticatedOrcaPlugin)
        #expect(ingest.isAccepted)

        let sm = StageStateMachine(config: restarted, stageWidth: 1280, registry: BotRegistry(scanImmediately: false))
        let now = Double(clock.now().wallMs) / 1000.0
        _ = sm.applySnapshot(ingest.snapshot, displayDecision: nil, emitSoundAlerts: false, now: now)
        #expect(sm.bots["orca:alpha"]?.urgency == .asking)
        #expect(sm.bots["orca:alpha"]?.bubble?.kind == .asking)

        let coordinator = StagePreviewCoordinator()
        _ = coordinator.beginPreview(
            request: StagePetPreviewRequest(target: .orcaBot(botId: "alpha"), petPackId: "temp-skin"),
            hasLiveStageBot: true,
            now: now
        )
        #expect(coordinator.overridePetPackId(for: "orca:alpha", now: now + 0.5) == (true, "temp-skin"))
        _ = coordinator.cancelPreview(target: .orcaBot(botId: "alpha"))
        #expect(coordinator.overridePetPackId(for: "orca:alpha", now: now + 0.6) == (false, nil))
        // Live asking session & bubble untouched
        #expect(sm.bots["orca:alpha"]?.urgency == .asking)
        #expect(sm.bots["orca:alpha"]?.bubble?.kind == .asking)
    }

    // MARK: - 4. Diagnostics: Roster vs Active Named Bots (Idle / Active / Exited / Zero-Orca)

    @Test("Diagnostics distinguishes roster_bots from active_named_bots across idle, active, exited, and zero-Orca states without leaking bot identities")
    func testDiagnosticsRosterVsActiveNamedBotsLifecycleAndZeroOrca() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let botsDir = tmp.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: botsDir, withIntermediateDirectories: true)
        for (slug, name) in [("alpha", "Alpha Helper"), ("beta", "Beta Coder"), ("gamma", "Gamma Writer")] {
            let botDir = botsDir.appendingPathComponent(slug, isDirectory: true)
            try FileManager.default.createDirectory(at: botDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: ["name": name, "avatarColor": "#4A78D8"])
            try data.write(to: botDir.appendingPathComponent("bot.json"))
            #expect(chmod(botDir.path, 0o755) == 0)
            #expect(chmod(botDir.appendingPathComponent("bot.json").path, 0o644) == 0)
        }
        #expect(chmod(botsDir.path, 0o755) == 0)

        let registry = BotRegistry(botsDirectory: botsDir, scanImmediately: true)
        let cfg = StageConfig.default.settingOrcaBotPet(for: "orca:alpha", to: "custom-alpha-pack")
        let rosterProfiles = registry.orcaNamedBotProfiles(config: cfg)
        #expect(rosterProfiles.count == 3)

        let clock = ManualSessionClock(wallMs: 1_766_180_000_000, continuousMs: 200_000)
        let sessionStore = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = sessionStore.beginPendingHandshake(harness: .orca, connectionId: "orca-diag-1", hookWrittenAtMs: 1_766_180_000_000)

        let orcaContext = SnapshotContext(
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            detectedHarnesses: [.orca],
            orcaBotDisplayNames: ["alpha": "Alpha Helper", "beta": "Beta Coder", "gamma": "Gamma Writer"],
            orcaBotAssignedPacks: [
                "alpha": PetPackAssignment(packId: "custom-alpha-pack", displayName: "Custom Alpha", isProcedural: false)
            ]
        )

        // 1) Active task triggers handshake + named bot appearance on demand
        let workEv = Event(
            source: .orca,
            harness: .orca,
            eventId: "diag-evt-work",
            occurredAtMs: 1_766_180_001_000,
            state: .working,
            sessionId: "diag-sess-1",
            activity: .coding,
            hostBundle: WindowTrackerCore.orcaBundleID,
            connectionId: "orca-diag-1",
            bot: "alpha",
            displayName: "Alpha Helper"
        )
        let activeRes = sessionStore.ingest(event: workEv, provenance: .authenticatedOrcaPlugin, context: orcaContext)
        #expect(activeRes.isAccepted)
        let activeDiag = SettingsDiagnosticsFormatter.format(
            snapshot: activeRes.snapshot,
            statuses: [:],
            language: .en,
            voiceMode: .custom,
            customTTSConfigured: true,
            ttsCommandConfirmed: false,
            launchAtLoginState: .notFound,
            orcaRosterCount: rosterProfiles.count
        )
        #expect(activeDiag.contains("active_sessions: 1"))
        #expect(activeDiag.contains("  - orca: detected=true state=connected verified=true split=true roster_bots=3 active_named_bots=1 named_bots=1"))
        #expect(!activeDiag.contains("Alpha Helper"))
        #expect(!activeDiag.contains("alpha"))

        let sm = StageStateMachine(config: cfg, stageWidth: 1280, registry: registry)
        sm.updateBehaviorPolicy(StageBehaviorRuntimePolicy(maxVisiblePets: 3, defaultKeepVisibleWhileWorking: false, defaultLingerSeconds: 0.0))
        _ = sm.applySnapshot(activeRes.snapshot, displayDecision: nil, emitSoundAlerts: false, now: 1_766_180_001.0)
        #expect(sm.orderedVisibleBots.map { $0.botId } == ["orca:alpha"])
        #expect(cfg.selectedOrcaBotPet(for: "alpha") == "custom-alpha-pack")

        // 2) Exited / idle: active_sessions & active_named_bots drop to 0, while roster_bots stays 3 and binding remains intact
        let idleEv = Event(
            source: .orca,
            harness: .orca,
            eventId: "diag-evt-idle",
            occurredAtMs: 1_766_180_005_000,
            state: .idle,
            sessionId: "diag-sess-1",
            hostBundle: WindowTrackerCore.orcaBundleID,
            connectionId: "orca-diag-1",
            bot: "alpha"
        )
        let idleRes = sessionStore.ingest(event: idleEv, provenance: .authenticatedOrcaPlugin, context: orcaContext)
        #expect(idleRes.isAccepted)
        let idleDiag = SettingsDiagnosticsFormatter.format(
            snapshot: idleRes.snapshot,
            statuses: [:],
            language: .en,
            voiceMode: .custom,
            customTTSConfigured: true,
            ttsCommandConfirmed: false,
            launchAtLoginState: .notFound,
            orcaRosterCount: rosterProfiles.count
        )
        #expect(idleDiag.contains("active_sessions: 0"))
        #expect(idleDiag.contains("  - orca: detected=true state=connected verified=true split=true roster_bots=3 active_named_bots=0 named_bots=0"))

        _ = sm.applySnapshot(idleRes.snapshot, displayDecision: nil, emitSoundAlerts: false, now: 1_766_180_005.0)
        // Advance leaving animation frames until the idle bot completes exit cleanly.
        for step in 1...40 {
            _ = sm.tick(dt: 0.1, now: 1_766_180_005.0 + Double(step) * 0.1)
        }
        #expect(sm.orderedVisibleBots.isEmpty)
        #expect(cfg.selectedOrcaBotPet(for: "alpha") == "custom-alpha-pack")

        // 3) Legacy caller omitting orcaRosterCount preserves named_bots= compatibility without fabricating roster_bots
        let legacyDiag = SettingsDiagnosticsFormatter.format(
            snapshot: idleRes.snapshot,
            statuses: [:],
            language: .en,
            voiceMode: .off,
            customTTSConfigured: false,
            ttsCommandConfirmed: false,
            launchAtLoginState: .disabled
        )
        #expect(legacyDiag.contains("active_named_bots=0 named_bots=0"))
        #expect(!legacyDiag.contains("roster_bots="))

        // 4) Zero Orca (not detected, unverified, 0 roster, 0 active): omits - orca line completely
        let zeroStore = SessionStore(clock: clock)
        let zeroSnap = zeroStore.snapshot(context: SnapshotContext(detectedHarnesses: []))
        let zeroDiag = SettingsDiagnosticsFormatter.format(
            snapshot: zeroSnap,
            statuses: [:],
            language: .en,
            voiceMode: .off,
            customTTSConfigured: false,
            ttsCommandConfirmed: false,
            launchAtLoginState: .disabled,
            orcaRosterCount: 0
        )
        #expect(!zeroDiag.contains("  - orca:"))
    }
}
