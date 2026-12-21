import CoreGraphics
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Stage Preview Coordinator, Collab Visibility & Pipeline Alignment Tests")
struct StagePreviewAndPipelineTests {

    private func makeHostCandidate(
        pid: Int32 = 4242,
        bundleId: String = WindowTrackerCore.orcaBundleID,
        appName: String = "Orca",
        execPath: String = "/Applications/Orca.app/Contents/MacOS/Orca",
        startedAtMs: Int64 = 1_700_000_000_000
    ) -> HostProcessCandidate {
        HostProcessCandidate(
            pid: pid,
            uid: 501,
            bundleId: bundleId,
            infoPlistBundleId: bundleId,
            appName: appName,
            executablePath: execPath,
            startedAtMs: startedAtMs,
            isRegularApp: true,
            isHidden: false,
            isTerminated: false
        )
    }

    private func makeOrcaWindow(pid: Int32 = 4242) -> CGWindowSnapshot {
        CGWindowSnapshot(
            ownerName: "Orca",
            ownerPID: pid,
            layer: 0,
            alpha: 1.0,
            cgBounds: CGRect(x: 80, y: 60, width: 1280, height: 760),
            windowNumber: 1,
            ownerBundleId: WindowTrackerCore.orcaBundleID
        )
    }

    private func makeDiagnostics() -> DiagnosticsSummary {
        DiagnosticsSummary(
            port: StageProtocol.defaultPort,
            tokenHealth: .ok,
            uptimeSec: 12.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
    }

    // MARK: - Unified IDs & SnapshotContext Bare-Slug Key Alignment

    @Test("StagePreviewCoordinator aligns canonical PetTarget IDs and unwraps orca:<slug> for SessionStore context")
    func testUnifiedEntityIdsAndOrcaContextSlug() {
        #expect(StagePreviewCoordinator.canonicalEntityId(for: .orcaBot(botId: "alpha")) == "orca:alpha")
        #expect(StagePreviewCoordinator.canonicalEntityId(for: .orcaBot(botId: "orca:alpha")) == "orca:alpha")
        #expect(StagePreviewCoordinator.canonicalEntityId(for: .harness(.claudeCode)) == "claude-code")
        #expect(StagePreviewCoordinator.canonicalEntityId(for: .harness(.orca)) == "orca")

        #expect(StagePreviewCoordinator.resolveTarget(from: "orca:alpha") == .orcaBot(botId: "alpha"))
        #expect(StagePreviewCoordinator.resolveTarget(from: "alpha") == .orcaBot(botId: "alpha"))
        #expect(StagePreviewCoordinator.resolveTarget(from: "claude") == .harness(.claudeCode))
        #expect(StagePreviewCoordinator.resolveTarget(from: "orca") == .harness(.orca))
        #expect(StagePreviewCoordinator.resolveTarget(from: "stage-guide") == nil)
        #expect(StagePreviewCoordinator.resolveTarget(from: "   ") == nil)

        // SessionStore indexes SnapshotContext.orcaBot* dictionaries by bare slug, never "orca:<slug>".
        #expect(StagePreviewCoordinator.orcaSnapshotContextKey(forProfileId: "orca:alpha") == "alpha")
        #expect(StagePreviewCoordinator.orcaSnapshotContextKey(forProfileId: "alpha") == "alpha")
        #expect(StagePreviewCoordinator.orcaSnapshotContextKey(forProfileId: "orca:anon-99") == "anon-99")
    }

    @Test("Ephemeral try-on preview slot avoids overlapping live visible pets")
    func testEphemeralPreviewSlotAvoidsLiveVisiblePets() {
        let stageMinX = 0.0
        let stageWidth = 1920.0
        let spriteWidth = 96.0
        let minSep = max(72.0, spriteWidth * 0.82)

        let slotWithOneLive = StagePreviewCoordinator.resolvePreviewSlotX(
            entityId: "orca:gamma",
            occupiedScreenCenters: ["orca:alpha": 1844.0],
            stageMinX: stageMinX,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: .auto
        )
        #expect(abs(slotWithOneLive - 1844.0) >= minSep)

        let slotWithTwoLive = StagePreviewCoordinator.resolvePreviewSlotX(
            entityId: "orca:gamma",
            occupiedScreenCenters: ["orca:alpha": 1844.0, "orca:beta": 1732.0],
            stageMinX: stageMinX,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: .auto
        )
        #expect(abs(slotWithTwoLive - 1844.0) >= minSep)
        #expect(abs(slotWithTwoLive - 1732.0) >= minSep)

        // Offset secondary display coordinates convert back cleanly to stage-relative space.
        let slotSecondaryScreen = StagePreviewCoordinator.resolvePreviewSlotX(
            entityId: "orca:gamma",
            occupiedScreenCenters: ["orca:alpha": 1920.0 + 1844.0],
            stageMinX: 1920.0,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: .auto
        )
        #expect(abs(slotSecondaryScreen - 1844.0) >= minSep)
    }

    @Test("SessionStore resolves assigned Orca named bot pet pack when SnapshotContext uses bare slug keys")
    func testSessionStoreMatchesBareSlugPackAssignment() {
        let store = SessionStore(initialOrcaSplitNamedBots: true)
        let nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-gen-1", hookWrittenAtMs: nowMs - 1_000)

        let profile = BotProfile(id: "orca:alpha", displayName: "Atlas", accentColorHex: "#DF7B95", source: "filesystem")
        let slug = StagePreviewCoordinator.orcaSnapshotContextKey(forProfileId: profile.id)
        let ctx = SnapshotContext(
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            detectedHarnesses: [.orca],
            orcaBotDisplayNames: [slug: profile.displayName],
            orcaBotAccentColors: [slug: profile.accentColorHex],
            orcaBotAssignedPacks: [
                slug: PetPackAssignment(packId: "model:demo-pixel", displayName: "Demo Pixel", isProcedural: false)
            ],
            diagnostics: makeDiagnostics()
        )

        let ev = Event(
            source: .orca,
            harness: .orca,
            eventId: "evt-alpha-1",
            occurredAtMs: nowMs,
            state: .working,
            sessionId: "sess-alpha-1",
            hostBundle: WindowTrackerCore.orcaBundleID,
            connectionId: "orca-gen-1",
            bot: "alpha",
            displayName: "Atlas"
        )
        let res = store.ingest(event: ev, provenance: EventProvenance(isAuthenticated: true, transport: .loopbackHTTP), context: ctx)
        #expect(res.isAccepted)

        let orcaSnap = res.snapshot.harnesses.first { $0.harness == .orca }
        let alpha = orcaSnap?.namedBots.first { $0.botId == "alpha" }
        #expect(alpha != nil)
        #expect(alpha?.assignedPetPackId == "model:demo-pixel")
        #expect(alpha?.assignedPetName == "Demo Pixel")
        #expect(alpha?.isProcedural == false)
        #expect(alpha?.accentColorHex == "#DF7B95")
    }

    @Test("settingOrcaBotPet and selectedOrcaBotPet stay isolated from harness keys and support preview override without mutation")
    func testOrcaBotBindingIsolationWithPreview() {
        var cfg = StageConfig.default
        cfg = cfg.settingHarnessPet(for: .codex, to: "model:codex-skin")
        cfg = cfg.settingOrcaBotPet(for: "orca:alpha", to: "model:alpha-skin")
        cfg = cfg.settingOrcaBotPet(for: "beta", to: "model:beta-skin")
        cfg = cfg.settingOrcaBotPet(for: "orca:codex", to: "model:orca-codex-skin")

        #expect(cfg.selectedOrcaBotPet(for: "alpha") == "model:alpha-skin")
        #expect(cfg.selectedOrcaBotPet(for: "orca:alpha") == "model:alpha-skin")
        #expect(cfg.selectedOrcaBotPet(for: "beta") == "model:beta-skin")
        #expect(cfg.selectedOrcaBotPet(for: "orca:codex") == "model:orca-codex-skin")
        #expect(cfg.selectedHarnessPet(for: .codex) == "model:codex-skin")

        // Previewing another skin for alpha does not mutate cfg.
        let coord = StagePreviewCoordinator()
        _ = coord.beginPreview(
            request: StagePetPreviewRequest(target: .orcaBot(botId: "alpha"), petPackId: "model:temp-tryon", durationSec: 4.0),
            hasLiveStageBot: false,
            now: 10.0
        )
        #expect(coord.overridePetPackId(for: "orca:alpha", now: 11.0) == (true, "model:temp-tryon"))
        #expect(cfg.selectedOrcaBotPet(for: "alpha") == "model:alpha-skin")
        coord.cancelPreview(target: .orcaBot(botId: "alpha"))
        #expect(coord.overridePetPackId(for: "orca:alpha", now: 11.5) == (false, nil))
        #expect(cfg.selectedOrcaBotPet(for: "alpha") == "model:alpha-skin")
    }

    // MARK: - Ephemeral Preview / Try-On Lifecycle & Rapid Switching (Including Built-in & Non-Orca Tools)

    @Test("Preview supports no-session bots, non-Orca tools, auto-expiry, cancel, and stale timer protection")
    func testPreviewLifecycleAndRapidSwitching() {
        let coord = StagePreviewCoordinator()
        let configBefore = StageConfig.default

        // Built-in procedural / no-session Orca bot preview.
        let r1 = coord.beginPreview(
            request: StagePetPreviewRequest(target: .orcaBot(botId: "beta"), petPackId: "model:beta-v1", durationSec: 4.0),
            hasLiveStageBot: false,
            now: 100.0
        )
        #expect(r1.replaced == nil)
        #expect(r1.state.entityId == "orca:beta")
        #expect(r1.state.isEphemeralWindow == true)
        #expect(r1.state.expiresAt == 104.0)
        #expect(coord.overridePetPackId(for: "orca:beta", now: 101.0) == (true, "model:beta-v1"))
        #expect(coord.overridePetPackId(for: "orca:alpha", now: 101.0) == (false, nil))

        // Rapid switch replaces cleanly with zero leftovers.
        let r2 = coord.beginPreview(
            request: StagePetPreviewRequest(target: .orcaBot(botId: "alpha"), petPackId: "model:alpha-alt", durationSec: 0.2),
            hasLiveStageBot: true,
            now: 101.0
        )
        #expect(r2.replaced?.entityId == "orca:beta")
        #expect(r2.state.generation > r1.state.generation)
        #expect(r2.state.isEphemeralWindow == false)
        #expect(r2.state.expiresAt == 102.0) // clamped minDurationSec = 1.0
        #expect(coord.overridePetPackId(for: "orca:beta", now: 101.2) == (false, nil))
        #expect(coord.overridePetPackId(for: "orca:alpha", now: 101.2) == (true, "model:alpha-alt"))

        // Stale timer from r1 must NOT cancel r2.
        #expect(coord.cancelPreview(target: nil, generation: r1.state.generation) == nil)
        #expect(coord.activePreview(at: 101.5)?.entityId == "orca:alpha")

        // Cancel targeting another bot must NOT cancel r2.
        #expect(coord.cancelPreview(target: .orcaBot(botId: "beta"), generation: nil) == nil)
        #expect(coord.activePreview(at: 101.5)?.entityId == "orca:alpha")

        // Auto-expiry clears r2 cleanly.
        #expect(coord.expireIfNeeded(now: 101.9) == nil)
        let expired = coord.expireIfNeeded(now: 102.1)
        #expect(expired?.entityId == "orca:alpha")
        #expect(coord.activePreview == nil)

        // Non-Orca tool preview with default built-in fallback (petPackId: nil).
        let r3 = coord.beginPreview(
            request: StagePetPreviewRequest(target: .harness(.claudeCode), petPackId: nil, durationSec: 999.0),
            hasLiveStageBot: false,
            now: 200.0
        )
        #expect(r3.state.expiresAt == 215.0) // clamped maxDurationSec = 15.0
        #expect(r3.state.isEphemeralWindow == true)
        let override = coord.overridePetPackId(for: "claude-code", now: 201.0)
        #expect(override.hasOverride == true)
        #expect(override.petPackId == nil)
        #expect(coord.cancelPreview(target: .harness(.claudeCode))?.generation == r3.state.generation)
        #expect(coord.activePreview == nil)

        #expect(StageConfig.default == configBefore)
    }

    // MARK: - Standard Install (Zero Personal Config / Zero Private Assets) & Procedural Fallback

    @Test("Standard install resolves built-in procedural sprites for both Orca bots and non-Orca tools with zero custom packs")
    func testStandardInstallProceduralFallback() {
        let emptyDiscovery = PetDiscoveryResult(packs: [], preinstalledByHarness: [:], modelPacksByAssetId: [:], scannedDirectories: [], errors: [:])
        let resolver = PetResolver(discovery: emptyDiscovery)
        let cfg = StageConfig.default

        let claude = resolver.resolveHarness(for: .claudeCode, config: cfg)
        #expect(claude.isProcedural == true)
        #expect(claude.pack.frame(for: .idle, index: 0) != nil)

        let alpha = BotProfile(id: "orca:alpha", displayName: "Atlas", source: "orca-named")
        let alphaPack = resolver.resolvePack(for: alpha, config: cfg)
        #expect(alphaPack.isProcedural == true)
        #expect(alphaPack.frame(for: .idle, index: 0) != nil)
    }

    // MARK: - Follow vs Desktop, Background Collaboration Entrance/Exit, and Drag/Position Preservation

    @Test("Background collaboration surfaces idle participants on demand and exits cleanly when expired while preserving hidden/gate rules")
    func testBackgroundCollaborationEntranceAndExit() {
        let nowMs: Int64 = 1_700_000_050_000
        let orcaConn = HarnessConnectionSnapshot(
            state: .connected,
            connectionId: "orca-1",
            hookWrittenAtMs: nowMs - 2_000,
            lastHandshakeAtMs: nowMs - 1_000,
            lastEventAtMs: nowMs
        )
        let activeSession = SessionSnapshot(
            key: SessionKey(harness: .orca, sessionId: "s-alpha", botNamespace: "alpha"),
            state: .working,
            urgency: .working,
            activity: .coding,
            lastEventId: "e-1",
            occurredAtMs: nowMs,
            expiresAtMs: nowMs + 180_000,
            hostBinding: HostBinding(bundleId: WindowTrackerCore.orcaBundleID, confidence: .bundleOnly, verified: true)
        )
        let orcaHarness = HarnessSnapshot(
            harness: .orca,
            displayName: "Orca",
            detected: true,
            connection: orcaConn,
            urgency: .working,
            activeSessionCount: 1,
            badgeCount: 1,
            sessions: [activeSession],
            namedBots: [
                NamedBotSnapshot(
                    botId: "alpha",
                    displayName: "Atlas",
                    accentColorHex: "#DF7B95",
                    urgency: .working,
                    activity: .coding,
                    badgeCount: 1,
                    sessions: [activeSession],
                    assignedPetPackId: "__procedural__:orca:alpha",
                    assignedPetName: "Atlas",
                    isProcedural: true
                ),
                NamedBotSnapshot(
                    botId: "beta",
                    displayName: "Nova",
                    accentColorHex: "#68AD7D",
                    urgency: .idle,
                    badgeCount: 0,
                    sessions: [],
                    assignedPetPackId: "__procedural__:orca:beta",
                    assignedPetName: "Nova",
                    isProcedural: true
                )
            ],
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Orca",
            isProcedural: true
        )
        let handoff = InteractionSummary(
            id: "ix-1",
            fromBot: "alpha",
            toBot: "beta",
            kind: .handoff,
            summary: "Reviewing diff",
            startedAtMs: nowMs,
            expiresAtMs: nowMs + 6_000
        )
        let snapWithCollab = Snapshot(
            generatedAtMs: nowMs,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .en,
            harnesses: [orcaHarness],
            activeInteractions: [handoff],
            orcaSplitNamedBots: true,
            diagnostics: makeDiagnostics()
        )
        let snapAfterExpiry = Snapshot(
            generatedAtMs: nowMs + 7_000,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .en,
            harnesses: [orcaHarness],
            activeInteractions: [],
            orcaSplitNamedBots: true,
            diagnostics: makeDiagnostics()
        )

        let ctxDesktop = StageDisplayContext(
            displayMode: .desktop,
            enabled: true,
            frontmost: makeHostCandidate(pid: 9999, bundleId: "com.apple.Safari", appName: "Safari", execPath: "/Applications/Safari.app/Contents/MacOS/Safari"),
            runningCandidates: [makeHostCandidate()],
            windows: [makeOrcaWindow()],
            ownPID: 7777,
            currentUID: 501
        )
        let dCollab = WindowTrackerCore.evaluateDisplay(snapshot: snapWithCollab, context: ctxDesktop)
        #expect(dCollab.visible == true)
        #expect(dCollab.visibleEntityIds.contains("orca:alpha"))
        #expect(dCollab.visibleEntityIds.contains("orca:beta"))
        #expect(dCollab.entities.first { $0.entityId == "orca:beta" }?.reason == "interaction")

        // When interaction expires, idle beta exits while working alpha stays.
        let dAfter = WindowTrackerCore.evaluateDisplay(snapshot: snapAfterExpiry, context: ctxDesktop)
        #expect(dAfter.visibleEntityIds.contains("orca:alpha"))
        #expect(!dAfter.visibleEntityIds.contains("orca:beta"))

        // Follow mode when Safari is frontmost: working alpha is hidden (`host_not_frontmost`).
        let ctxFollowSafari = StageDisplayContext(
            displayMode: .follow,
            enabled: true,
            frontmost: makeHostCandidate(pid: 9999, bundleId: "com.apple.Safari", appName: "Safari", execPath: "/Applications/Safari.app/Contents/MacOS/Safari"),
            runningCandidates: [makeHostCandidate()],
            windows: [makeOrcaWindow()],
            ownPID: 7777,
            currentUID: 501
        )
        let dFollowSafari = WindowTrackerCore.evaluateDisplay(snapshot: snapAfterExpiry, context: ctxFollowSafari)
        #expect(dFollowSafari.visible == false)
        #expect(dFollowSafari.reason == "host_not_frontmost")

        // Screen lock still suppresses even with active collaboration.
        let ctxFollowLocked = StageDisplayContext(
            displayMode: .follow,
            enabled: true,
            frontmost: makeHostCandidate(),
            runningCandidates: [makeHostCandidate()],
            windows: [makeOrcaWindow()],
            ownPID: 7777,
            currentUID: 501,
            isScreenLocked: true
        )
        let dLocked = WindowTrackerCore.evaluateDisplay(snapshot: snapWithCollab, context: ctxFollowLocked)
        #expect(dLocked.visible == false)
        #expect(dLocked.reason == "screen_locked")
    }

    @Test("StageStateMachine handles real work, TTS speaking, collab appearance, idle exit, deduplication, and anchor persistence")
    func testWorkSpeakCollabAndPositionPreservation() {
        let now: Double = 1_700_000_100.0
        let nowMs = Int64((now * 1000.0).rounded())
        let cfg = StageConfig(displayMode: .desktop, languageOverride: .en)
        let sm = StageStateMachine(config: cfg, stageWidth: 1280.0)

        let orcaConn = HarnessConnectionSnapshot(
            state: .connected,
            connectionId: "orca-1",
            hookWrittenAtMs: nowMs - 2_000,
            lastHandshakeAtMs: nowMs - 1_000,
            lastEventAtMs: nowMs
        )
        let alphaSession = SessionSnapshot(
            key: SessionKey(harness: .orca, sessionId: "s-alpha", botNamespace: "alpha"),
            state: .working,
            urgency: .working,
            activity: .coding,
            lastEventId: "evt-1",
            occurredAtMs: nowMs,
            expiresAtMs: nowMs + 180_000,
            hostBinding: HostBinding(bundleId: WindowTrackerCore.orcaBundleID, confidence: .bundleOnly, verified: true)
        )
        let snap1 = Snapshot(
            generatedAtMs: nowMs,
            runtimeState: .running,
            visible: true,
            visibilityReason: "desktop",
            language: .en,
            harnesses: [
                HarnessSnapshot(
                    harness: .orca,
                    displayName: "Orca",
                    detected: true,
                    connection: orcaConn,
                    urgency: .working,
                    activeSessionCount: 1,
                    badgeCount: 1,
                    sessions: [alphaSession],
                    namedBots: [
                        NamedBotSnapshot(botId: "alpha", displayName: "Atlas", accentColorHex: "#DF7B95", urgency: .working, activity: .coding, badgeCount: 1, sessions: [alphaSession], assignedPetPackId: "__procedural__:orca:alpha", assignedPetName: "Atlas", isProcedural: true),
                        NamedBotSnapshot(botId: "beta", displayName: "Nova", accentColorHex: "#68AD7D", urgency: .idle, badgeCount: 0, sessions: [], assignedPetPackId: "__procedural__:orca:beta", assignedPetName: "Nova", isProcedural: true)
                    ],
                    assignedPetPackId: "__procedural__:orca",
                    assignedPetName: "Orca",
                    isProcedural: true
                )
            ],
            activeInteractions: [
                InteractionSummary(id: "ix-bg-1", fromBot: "alpha", toBot: "beta", kind: .handoff, summary: "Sync task", startedAtMs: nowMs, expiresAtMs: nowMs + 6_000)
            ],
            orcaSplitNamedBots: true,
            diagnostics: makeDiagnostics()
        )
        let ctx = StageDisplayContext(
            displayMode: .desktop,
            enabled: true,
            frontmost: nil,
            runningCandidates: [makeHostCandidate()],
            windows: [makeOrcaWindow()],
            ownPID: 7777,
            currentUID: 501
        )
        let decision1 = WindowTrackerCore.evaluateDisplay(snapshot: snap1, context: ctx)
        let r1 = sm.applySnapshot(snap1, displayDecision: decision1, now: now)
        #expect(r1.visible == true)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:beta"] != nil)
        // Deduplication: re-applying identical snapshot creates zero duplicate bots.
        let r1Dup = sm.applySnapshot(snap1, displayDecision: decision1, now: now + 0.1)
        #expect(r1Dup.enteredEntityIds.isEmpty)
        #expect(sm.bots.count == 2)

        // Preserve drag/anchor preference across updates.
        sm.beginDrag(botId: "orca:alpha", screenCenterX: 600, screenBottomY: 220, now: now + 0.2)
        sm.endDrag(botId: "orca:alpha", screenCenterX: 640, screenBottomY: 240, now: now + 0.3)
        let savedPlacement = sm.placements["orca:alpha"]
        #expect(savedPlacement != nil)

        // Speaking overlay attaches cleanly without disturbing anchor.
        sm.handleTTSStatus(
            TTSStatusPayload(
                playing: true,
                current: TTSRawItem(
                    bot: "orca:alpha",
                    text: "Task completed successfully",
                    source: "tts",
                    groupId: "g-1",
                    chunkIndex: 0,
                    at: now + 0.5
                )
            ),
            now: now + 0.5
        )
        #expect(sm.bots["orca:alpha"]?.bubble?.isFromTTS == true)
        #expect(sm.bots["orca-alpha"] == nil) // Must never spawn a colon-stripped duplicate ghost!
        #expect(sm.placements["orca:alpha"] == savedPlacement)

        // Exit to idle once work & interaction clear.
        let snapIdle = Snapshot(
            generatedAtMs: nowMs + 10_000,
            runtimeState: .running,
            visible: false,
            visibilityReason: "stage_idle",
            language: .en,
            harnesses: [
                HarnessSnapshot(
                    harness: .orca,
                    displayName: "Orca",
                    detected: true,
                    connection: orcaConn,
                    urgency: .idle,
                    activeSessionCount: 0,
                    badgeCount: 0,
                    sessions: [],
                    namedBots: [
                        NamedBotSnapshot(botId: "alpha", displayName: "Atlas", accentColorHex: "#DF7B95", urgency: .idle, badgeCount: 0, sessions: [], assignedPetPackId: "__procedural__:orca:alpha", assignedPetName: "Atlas", isProcedural: true),
                        NamedBotSnapshot(botId: "beta", displayName: "Nova", accentColorHex: "#68AD7D", urgency: .idle, badgeCount: 0, sessions: [], assignedPetPackId: "__procedural__:orca:beta", assignedPetName: "Nova", isProcedural: true)
                    ],
                    assignedPetPackId: "__procedural__:orca",
                    assignedPetName: "Orca",
                    isProcedural: true
                )
            ],
            activeInteractions: [],
            orcaSplitNamedBots: true,
            diagnostics: makeDiagnostics()
        )
        let decisionIdle = WindowTrackerCore.evaluateDisplay(snapshot: snapIdle, context: ctx)
        let rIdle = sm.applySnapshot(snapIdle, displayDecision: decisionIdle, immediateExit: true, now: now + 10.0)
        #expect(rIdle.visible == false)
        #expect(sm.orderedVisibleBots.isEmpty)
        #expect(sm.placements["orca:alpha"] == savedPlacement)
    }

    @Test("Desktop baseline inset uses clean bottom offset instead of 156pt composer inset")
    func testDesktopBaselineUsesCleanBottomInset() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 860)
        let y = SlotAllocator.desktopBaselineY(
            visibleFrame: visibleFrame,
            inset: StagePreviewCoordinator.desktopBottomInsetPt
        )
        #expect(y == 44.0)
        #expect(StagePreviewCoordinator.desktopBottomInsetPt < StageConfig.default.bottomSafeInset)
    }

    @Test("StageConfig.bubbleStyle stays unified .orange even when legacy .default is supplied")
    func testStageConfigBubbleStyleLiveUpdate() {
        let now: Double = 1_700_000_200.0
        let sm = StageStateMachine(config: StageConfig(displayMode: .desktop, bubbleStyle: .default), stageWidth: 1280.0)
        #expect(sm.config.bubbleStyle == .orange)

        var orangeCfg = sm.config
        orangeCfg.bubbleStyle = .orange
        sm.updateConfig(orangeCfg, now: now + 1.0)
        #expect(sm.config.bubbleStyle == .orange)

        var backToDefault = sm.config
        backToDefault.bubbleStyle = .default
        sm.updateConfig(backToDefault, now: now + 2.0)
        #expect(sm.config.bubbleStyle == .orange)
    }
}
