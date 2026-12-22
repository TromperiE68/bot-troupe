import CoreGraphics
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Home Chat Visibility Fixes & Runtime Behavior Policy Tests")
struct StageBehaviorRuntimeTests {

    private func makeCandidate(
        pid: Int32,
        bundleId: String,
        appName: String,
        isRegularApp: Bool = true,
        isHidden: Bool = false
    ) -> HostProcessCandidate {
        HostProcessCandidate(
            pid: pid,
            uid: 501,
            bundleId: bundleId,
            infoPlistBundleId: bundleId,
            appName: appName,
            executablePath: "/Applications/\(appName).app/Contents/MacOS/\(appName)",
            startedAtMs: 1_700_000_000_000,
            isRegularApp: isRegularApp,
            isHidden: isHidden,
            isTerminated: false
        )
    }

    private func makeWindow(
        ownerName: String,
        pid: Int32,
        bundleId: String?,
        bounds: CGRect,
        windowNumber: Int
    ) -> CGWindowSnapshot {
        CGWindowSnapshot(
            ownerName: ownerName,
            ownerPID: pid,
            layer: 0,
            alpha: 1.0,
            cgBounds: bounds,
            windowNumber: windowNumber,
            ownerBundleId: bundleId
        )
    }

    // MARK: - 1. Home Chat Fix #1: Own Settings Window Frontmost Next To Host App

    @Test("When own Settings app is frontmost after idle, WindowTrackerCore looks through to the topmost regular window in z-order")
    func testOwnAppFrontmostLooksThroughToTopmostHostOrNonHost() {
        let stagePid: Int32 = 9001
        let orcaPid: Int32 = 44458
        let safariPid: Int32 = 77777
        let nowMs: Int64 = 1_766_200_000_000

        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-home", hookWrittenAtMs: nowMs - 1_000)
        let ingest = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "home-evt-1",
                occurredAtMs: nowMs,
                state: .working,
                sessionId: "home-sess-1",
                activity: .thinking,
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-home",
                bot: "alpha",
                displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        )
        #expect(ingest.isAccepted)

        let stageCandidate = makeCandidate(pid: stagePid, bundleId: "com.local.orca-pet-stage", appName: "AI Pet Stage", isRegularApp: false)
        let orcaCandidate = makeCandidate(pid: orcaPid, bundleId: WindowTrackerCore.orcaBundleID, appName: "Orca", isRegularApp: true)
        let safariCandidate = makeCandidate(pid: safariPid, bundleId: "com.apple.Safari", appName: "Safari", isRegularApp: true)

        // Case A: Settings open side-by-side in front of Orca, with wasHostFrontmost=false & previousActiveHostPID=nil
        // (exact state when Settings was opened while Stage was idle).
        let windowsOrcaTop = [
            makeWindow(ownerName: "AI Pet Stage", pid: stagePid, bundleId: "com.local.orca-pet-stage", bounds: CGRect(x: 1036, y: 163, width: 760, height: 648), windowNumber: 1),
            makeWindow(ownerName: "Orca", pid: orcaPid, bundleId: WindowTrackerCore.orcaBundleID, bounds: CGRect(x: 52, y: 30, width: 961, height: 1050), windowNumber: 2),
            makeWindow(ownerName: "Safari", pid: safariPid, bundleId: "com.apple.Safari", bounds: CGRect(x: 200, y: 100, width: 1000, height: 700), windowNumber: 3)
        ]
        let ctxOrcaTop = StageDisplayContext(
            displayMode: .follow,
            enabled: true,
            frontmost: stageCandidate,
            runningCandidates: [stageCandidate, orcaCandidate, safariCandidate],
            windows: windowsOrcaTop,
            ownPID: stagePid,
            currentUID: 501,
            primaryScreenHeight: 1080,
            activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1050),
            wasHostFrontmost: false,
            previousActiveHostPID: nil
        )
        let decOrcaTop = WindowTrackerCore.evaluateDisplay(snapshot: ingest.snapshot, context: ctxOrcaTop)
        #expect(decOrcaTop.visible == true)
        #expect(decOrcaTop.visibleEntityIds == ["orca:alpha"])
        #expect(decOrcaTop.reason == "ok")

        // Case B: Safari is topmost regular window behind Settings (not a bound host) -> follow mode stays properly hidden.
        let windowsSafariTop = [
            makeWindow(ownerName: "AI Pet Stage", pid: stagePid, bundleId: "com.local.orca-pet-stage", bounds: CGRect(x: 1036, y: 163, width: 760, height: 648), windowNumber: 1),
            makeWindow(ownerName: "Safari", pid: safariPid, bundleId: "com.apple.Safari", bounds: CGRect(x: 200, y: 100, width: 1000, height: 700), windowNumber: 3),
            makeWindow(ownerName: "Orca", pid: orcaPid, bundleId: WindowTrackerCore.orcaBundleID, bounds: CGRect(x: 52, y: 30, width: 961, height: 1050), windowNumber: 2)
        ]
        let ctxSafariTop = StageDisplayContext(
            displayMode: .follow,
            enabled: true,
            frontmost: stageCandidate,
            runningCandidates: [stageCandidate, orcaCandidate, safariCandidate],
            windows: windowsSafariTop,
            ownPID: stagePid,
            currentUID: 501,
            primaryScreenHeight: 1080,
            activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1050),
            wasHostFrontmost: false,
            previousActiveHostPID: nil
        )
        let decSafariTop = WindowTrackerCore.evaluateDisplay(snapshot: ingest.snapshot, context: ctxSafariTop)
        #expect(decSafariTop.visible == false)
        #expect(decSafariTop.reason == "host_not_frontmost")
    }

    // MARK: - 2. Home Chat Fix #2: Legacy Flat state.json Placement Resolution

    @Test("StageStateMachine resolves legacy flat state.json placements for orca:<slug> without colliding with harness IDs")
    func testLegacyFlatPlacementLookupForOrcaNamedBot() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("orca-placement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateURL = tmp.appendingPathComponent("state.json")
        let stateStore = PetStateStore(fileURL: stateURL)
        let legacyPlacement = PetPlacement(
            anchorX: 240,
            anchorY: 12,
            roamRadius: 75,
            relativeEdge: "left",
            relativeOffsetX: 188,
            relativeOffsetY: 12,
            isRelativeToOrca: true
        )
        let codexPlacement = PetPlacement(anchorX: 600, anchorY: 20, roamRadius: 75)
        stateStore.save(PersistedStageState(
            schemaVersion: 2,
            placements: ["alpha": legacyPlacement, "codex": codexPlacement],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let sm = StageStateMachine(config: .default, stageWidth: 961, stateStore: stateStore)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1920, height: 1050)])
        sm.updateOrcaFrame(CGRect(x: 52, y: 0, width: 961, height: 1050))

        #expect(sm.rawPlacement(for: "orca:alpha") == legacyPlacement)
        // Must NEVER cross-wire harness flat key "codex" into an Orca bot named "orca:codex".
        #expect(sm.rawPlacement(for: "orca:codex") == nil)
        #expect(sm.rawPlacement(for: "codex") == codexPlacement)
    }

    // MARK: - 3. Long-Running Work Heartbeat (No Truncation by Last-Message Timeout)

    @Test("SessionStore applySync extends active generation-bound working TTL past 180s without mutating connectionId or asking, and still expires on abnormal termination")
    func testSyncRefreshesLongRunningWorkingSessionWithoutTruncating() {
        let clock = ManualSessionClock(wallMs: 1_766_200_000_000, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-long", hookWrittenAtMs: 1_766_200_000_000)

        let startRes = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "long-work-1",
                occurredAtMs: 1_766_200_001_000,
                state: .working,
                sessionId: "sess-long",
                activity: .coding,
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-long",
                bot: "alpha",
                displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin
        )
        #expect(startRes.isAccepted)

        // Advance 120s (still < 180s), Orca sync confirms sess-long is still working -> extends expiry!
        clock.advance(ms: 120_000)
        _ = store.applySync(LegacySyncPayload(entries: [
            LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-long", occurredAtMs: clock.now().wallMs)
        ]))

        // Advance another 120s (total 240s > original 180s TTL!) -> session MUST still be active & keep original coding activity!
        clock.advance(ms: 120_000)
        let stillAlive = store.sweep().snapshot
        #expect(stillAlive.totalActiveSessions == 1)
        let alphaBot = stillAlive.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }
        #expect(alphaBot?.urgency == .working)
        #expect(alphaBot?.activity == .coding)

        // Simulate abnormal termination (sync stops confirming): after 180s without heartbeat, watchdog cleans it up.
        clock.advance(ms: 190_000)
        let expiredSnap = store.sweep().snapshot
        #expect(expiredSnap.totalActiveSessions == 0)
    }

    // MARK: - 4. Keep Visible While Working Across App Switches + Unique-Bot Cap Priority

    @Test("keepVisibleWhileWorking stays visible across app switches while working, yields to manual hide/pause/fullscreen, and maxVisiblePets counts unique Bots with deterministic priority")
    func testKeepVisibleWhileWorkingAndUniqueBotCapPriority() {
        let stagePid: Int32 = 9001
        let orcaPid: Int32 = 44458
        let safariPid: Int32 = 77777
        let nowMs: Int64 = 1_766_200_000_000

        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-cap", hookWrittenAtMs: nowMs - 1_000)

        // Bot alpha has 3 concurrent sessions (must count as ONE unique Bot, not 3!).
        for i in 1...3 {
            _ = store.ingest(
                event: Event(
                    source: .orca,
                    harness: .orca,
                    eventId: "a-\(i)",
                    occurredAtMs: nowMs + Int64(i * 100),
                    state: .working,
                    sessionId: "a-sess-\(i)",
                    hostBundle: WindowTrackerCore.orcaBundleID,
                    connectionId: "orca-cap",
                    bot: "alpha",
                    displayName: "Alpha"
                ),
                provenance: .authenticatedOrcaPlugin
            )
        }
        // Bot beta is asking (highest priority).
        _ = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "b-1",
                occurredAtMs: nowMs + 50,
                state: .asking,
                sessionId: "b-sess-1",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-cap",
                bot: "beta",
                displayName: "Beta"
            ),
            provenance: .authenticatedOrcaPlugin
        )
        // Bot gamma is working (normal on-demand, newer than alpha).
        let snap = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "g-1",
                occurredAtMs: nowMs + 500,
                state: .working,
                sessionId: "g-sess-1",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-cap",
                bot: "gamma",
                displayName: "Gamma"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot

        let policy = StageBehaviorRuntimePolicy(
            maxVisiblePets: 2,
            defaultKeepVisibleWhileWorking: false,
            defaultLingerSeconds: 6.0,
            botKeepVisibleWhileWorking: ["orca:alpha": true]
        )
        let keepSet = policy.keepVisibleWhileWorkingEntityIds(in: snap)
        #expect(keepSet == ["orca:alpha"])

        let orcaCandidate = makeCandidate(pid: orcaPid, bundleId: WindowTrackerCore.orcaBundleID, appName: "Orca")
        let safariCandidate = makeCandidate(pid: safariPid, bundleId: "com.apple.Safari", appName: "Safari")
        let orcaWin = makeWindow(ownerName: "Orca", pid: orcaPid, bundleId: WindowTrackerCore.orcaBundleID, bounds: CGRect(x: 52, y: 30, width: 961, height: 1050), windowNumber: 2)
        let safariWin = makeWindow(ownerName: "Safari", pid: safariPid, bundleId: "com.apple.Safari", bounds: CGRect(x: 100, y: 50, width: 1200, height: 800), windowNumber: 3)

        // 1) User switched to Safari (Orca not frontmost): ONLY alpha (keepVisibleWhileWorking=true) stays visible!
        let decSwitched = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                enabled: true,
                frontmost: safariCandidate,
                runningCandidates: [orcaCandidate, safariCandidate],
                windows: [safariWin, orcaWin],
                ownPID: stagePid,
                currentUID: 501,
                primaryScreenHeight: 1080,
                activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1050),
                keepVisibleWhileWorkingEntityIds: keepSet,
                maxVisiblePets: policy.maxVisiblePets
            )
        )
        #expect(decSwitched.visible == true)
        #expect(decSwitched.visibleEntityIds == ["orca:alpha"])
        #expect(decSwitched.reason == "working_keep_visible")

        // 2) Fullscreen / disabled / paused / manual hide MUST override keepVisibleWhileWorking!
        let decFullscreen = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                enabled: true,
                frontmost: safariCandidate,
                runningCandidates: [orcaCandidate, safariCandidate],
                windows: [safariWin, orcaWin],
                ownPID: stagePid,
                currentUID: 501,
                primaryScreenHeight: 1080,
                isFullscreenOccluded: true,
                keepVisibleWhileWorkingEntityIds: keepSet,
                maxVisiblePets: policy.maxVisiblePets
            )
        )
        #expect(decFullscreen.visible == false)
        #expect(decFullscreen.reason == "fullscreen_occluded")

        // 3) Orca frontmost with 3 unique active Bots & maxVisiblePets=2:
        // Priority selects beta (asking) + alpha (keepVisibleWhileWorking, even though alpha has 3 sessions and gamma is newer)!
        let decCapped = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                enabled: true,
                frontmost: orcaCandidate,
                runningCandidates: [orcaCandidate, safariCandidate],
                windows: [orcaWin, safariWin],
                ownPID: stagePid,
                currentUID: 501,
                primaryScreenHeight: 1080,
                activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1050),
                keepVisibleWhileWorkingEntityIds: keepSet,
                maxVisiblePets: 2
            )
        )
        #expect(decCapped.visible == true)
        #expect(Set(decCapped.visibleEntityIds) == Set(["orca:beta", "orca:alpha"]))
        let gammaEnt = decCapped.entities.first { $0.entityId == "orca:gamma" }
        #expect(gammaEnt?.visible == false)
        #expect(gammaEnt?.reason == "max_visible_pets_cap")
    }

    // MARK: - 5. Post-Task Linger (Last-Task-End, 0s Immediate, Re-Entry, Duplicate Events, Hide)

    @Test("StageBotLingerTracker starts only after last task ends, supports 0s immediate exit, cancels on re-entry, ignores duplicate terminals, and clears on hide")
    func testLingerTrackerMultiTaskReentryDuplicatesAndImmediateExit() {
        var tracker = StageBotLingerTracker()

        // 1) Ongoing work -> activeWork
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .working, lingerSeconds: 10.0, isHidden: false, now: 100.0) == .activeWork)
        // 2) Last task finishes (done) -> starts linger ONCE until 110.0
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .done, lingerSeconds: 10.0, isHidden: false, now: 100.0) == .lingering(until: 110.0))
        // 3) Duplicate terminal event at t=104 must NOT extend deadline beyond 110.0!
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .done, lingerSeconds: 10.0, isHidden: false, now: 104.0) == .lingering(until: 110.0))
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .idle, lingerSeconds: 10.0, isHidden: false, now: 106.0) == .lingering(until: 110.0))
        // 4) Re-entry at t=108 cancels linger cleanly
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .working, lingerSeconds: 10.0, isHidden: false, now: 108.0) == .activeWork)
        #expect(tracker.isLingering(entityId: "orca:alpha", at: 109.0) == false)
        // 5) Second task ends cleanly (done) at t=120 with 5s linger -> deadline 125.0, survives idle at t=122, expires cleanly at 125.1
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .done, lingerSeconds: 5.0, isHidden: false, now: 120.0) == .lingering(until: 125.0))
        #expect(tracker.evaluate(entityId: "orca:alpha", urgency: .idle, lingerSeconds: 5.0, isHidden: false, now: 122.0) == .lingering(until: 125.0))
        #expect(tracker.pruneExpired(now: 124.9).isEmpty)
        #expect(tracker.pruneExpired(now: 125.1) == ["orca:alpha"])

        // 5b) Direct working -> idle (cancellation / abnormal termination) exits immediately with zero linger
        #expect(tracker.evaluate(entityId: "orca:delta", urgency: .working, lingerSeconds: 30.0, isHidden: false, now: 150.0) == .activeWork)
        #expect(tracker.evaluate(entityId: "orca:delta", urgency: .idle, lingerSeconds: 30.0, isHidden: false, now: 151.0) == .none)
        #expect(tracker.isLingering(entityId: "orca:delta", at: 151.5) == false)

        // 6) 0s immediate exit after work ends
        #expect(tracker.evaluate(entityId: "orca:beta", urgency: .working, lingerSeconds: 0.0, isHidden: false, now: 200.0) == .activeWork)
        #expect(tracker.evaluate(entityId: "orca:beta", urgency: .done, lingerSeconds: 0.0, isHidden: false, now: 201.0) == .forceImmediateExit)
        // Duplicate done stays forceImmediateExit
        #expect(tracker.evaluate(entityId: "orca:beta", urgency: .done, lingerSeconds: 0.0, isHidden: false, now: 202.0) == .forceImmediateExit)

        // 7) Explicit hide clears linger immediately
        #expect(tracker.evaluate(entityId: "orca:gamma", urgency: .working, lingerSeconds: 30.0, isHidden: false, now: 300.0) == .activeWork)
        #expect(tracker.evaluate(entityId: "orca:gamma", urgency: .done, lingerSeconds: 30.0, isHidden: false, now: 301.0) == .lingering(until: 331.0))
        #expect(tracker.evaluate(entityId: "orca:gamma", urgency: .idle, lingerSeconds: 30.0, isHidden: true, now: 302.0) == .none)
        #expect(tracker.isLingering(entityId: "orca:gamma", at: 302.0) == false)
    }

    // MARK: - 6. Click Identity Consistency & Anti-Fallback-Bot Hijack

    @Test("Clicking a pet unwraps bare slug for TTS, never summons a fallback bot when TTS echoes click phrase, and still allows legitimate non-click speech")
    func testPetClickIdentityAndAntiFallbackBotSummon() {
        let now: Double = 5_000.0
        let clock = ManualSessionClock(wallMs: Int64(now * 1000.0), continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-click", hookWrittenAtMs: Int64((now - 1.0) * 1000.0))

        let ingest = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "click-work-1",
                occurredAtMs: Int64(now * 1000.0),
                state: .working,
                sessionId: "sess-alpha",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-click",
                bot: "alpha",
                displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        )

        var cfg = StageConfig.default
        cfg.ttsSpeakEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        _ = sm.applySnapshot(ingest.snapshot, displayDecision: nil, emitSoundAlerts: false, now: now)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:beta"] == nil)

        // 1) User clicks orca:alpha; TTS slug unwraps cleanly to bare "alpha"
        let clickRes = sm.handlePetClicked(botId: "orca:alpha", now: now + 1.0)
        #expect(clickRes != nil)
        #expect(clickRes?.botId == "orca:alpha")
        #expect(HarnessIdNormalizer.orcaNamedBotSlug(from: clickRes!.botId) == "alpha")

        // 2) Simulate an external TTS server that stripped `source="pet-click"` and fell back to `default_bot: "beta"`
        //    playing the exact same click phrase -> MUST NOT summon beta or orca:beta!
        let fallbackStatus = TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            state: "playing",
            current: TTSRawItem(
                bot: "beta",
                text: clickRes!.phrase,
                source: "http",
                at: now + 1.2
            )
        )
        sm.handleTTSStatus(fallbackStatus, now: now + 1.2)
        #expect(sm.bots["beta"] == nil)
        #expect(sm.bots["orca:beta"] == nil)

        // 3) Legitimate unrelated non-click speech from beta DOES summon canonical "orca:beta" on demand!
        let realSpeech = TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            state: "playing",
            current: TTSRawItem(
                bot: "beta",
                text: "Independent real voice update from beta",
                source: "orca",
                at: now + 3.0
            )
        )
        sm.handleTTSStatus(realSpeech, now: now + 3.0)
        #expect(sm.bots["orca:beta"] != nil)
        #expect(sm.bots["beta"] == nil)
    }

    @Test("Rapid clicks, dropped-source default_bot echoes, user_click source, and independent mcp:<bot> same-text speech behave strictly by source and click history")
    func testClickEchoHistorySourceIsolationAndOnscreenHijackGuard() {
        let now: Double = 8_000.0
        let clock = ManualSessionClock(wallMs: Int64(now * 1000.0), continuousMs: 200_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-echo", hookWrittenAtMs: Int64((now - 1.0) * 1000.0))

        let ingest = store.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "echo-alpha-1",
                occurredAtMs: Int64(now * 1000.0),
                state: .working,
                sessionId: "sess-a",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-echo",
                bot: "alpha",
                displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        )

        var cfg = StageConfig.default
        cfg.ttsSpeakEnabled = true
        cfg.clickCooldownSec = 0.5
        cfg.botClickPhrases["orca:alpha"] = ["phrase-one", "phrase-two"]
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        _ = sm.applySnapshot(ingest.snapshot, displayDecision: nil, emitSoundAlerts: false, now: now)

        // Click 1 -> phrase-one, Click 2 -> phrase-two
        let click1 = sm.handlePetClicked(botId: "orca:alpha", now: now + 0.5)
        let click2 = sm.handlePetClicked(botId: "orca:alpha", now: now + 2.0)
        #expect(click1?.phrase == "phrase-one")
        #expect(click2?.phrase == "phrase-two")

        // 1) Explicit user_click echo routed to wrong bot must NEVER summon beta.
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok",
                playing: true,
                state: "playing",
                current: TTSRawItem(bot: "beta", text: "phrase-one", source: "user_click", at: now + 2.2)
            ),
            now: now + 2.2
        )
        #expect(sm.bots["orca:beta"] == nil)
        #expect(sm.bots["beta"] == nil)

        // 2) Late dropped-source (source: nil -> "tts") default_bot echo of phrase-one MUST NOT summon beta
        //    even though phrase-two was clicked more recently.
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok",
                playing: true,
                state: "playing",
                current: TTSRawItem(bot: "beta", text: "phrase-one", source: nil, at: now + 2.5)
            ),
            now: now + 2.5
        )
        #expect(sm.bots["orca:beta"] == nil)
        #expect(sm.bots["beta"] == nil)

        // 3) Independent non-click speech (`mcp:beta`) with identical text "phrase-one" MUST NOT be swallowed.
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok",
                playing: true,
                state: "playing",
                current: TTSRawItem(bot: "beta", text: "phrase-one", source: "mcp:beta", at: now + 3.0)
            ),
            now: now + 3.0
        )
        #expect(sm.bots["orca:beta"] != nil)
        #expect(sm.bots["orca:beta"]?.bubble?.text == "phrase-one")

        // 4) Dropped-source echo of phrase-two while orca:beta IS already onscreen MUST NOT hijack beta's bubble.
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok",
                playing: true,
                state: "playing",
                current: TTSRawItem(bot: "beta", text: "phrase-two", source: nil, at: now + 3.5)
            ),
            now: now + 3.5
        )
        #expect(sm.bots["orca:beta"]?.bubble?.text != "phrase-two")

        // 5) Real work event for beta is unaffected, and alpha's own user_click echo renews alpha's click bubble.
        let alphaExpBefore = sm.bots["orca:alpha"]?.bubble?.expiresAt ?? 0
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok",
                playing: true,
                state: "playing",
                current: TTSRawItem(bot: "alpha", text: "phrase-two", source: "user_click", at: now + 4.0)
            ),
            now: now + 4.0
        )
        #expect((sm.bots["orca:alpha"]?.bubble?.expiresAt ?? 0) >= alphaExpBefore)
    }

    // MARK: - 7. StageConfig -> Runtime Wiring, Short Fractional Linger, & Concurrent Swap Identity Integrity

    @Test("StageBehaviorRuntimePolicy.fromConfig wires real 1-20/0-300 bounds, short fractional linger resists stale done snapshots, and concurrency swaps never mix bot identities")
    func testConfigRuntimeWiringShortFractionalLingerAndConcurrentIdentityIntegrity() {
        // 1) Default policy matches StageConfig single source of truth (3 pets, 6.0s linger, keepVisible false)
        let defaultPolicy = StageBehaviorRuntimePolicy.fromConfig(StageConfig.default)
        #expect(defaultPolicy.maxVisiblePets == 3)
        #expect(defaultPolicy.defaultKeepVisibleWhileWorking == false)
        #expect(defaultPolicy.defaultLingerSeconds == 6.0)

        // 2) Bounds & per-Bot override + inheritance restore via StageConfig
        var cfg = StageConfig.default
        cfg.maxConcurrentPets = 99
        cfg.lingerSeconds = 1.5
        cfg.keepVisibleWhileWorking = false
        cfg = cfg.settingBotKeepVisibleWhileWorking(true, for: "orca:alpha")
        cfg = cfg.settingBotLingerSeconds(0.0, for: "orca:beta")
        cfg = cfg.settingBotLingerSeconds(12.5, for: "orca:gamma")
        let wired = StageBehaviorRuntimePolicy.fromConfig(cfg)
        #expect(wired.maxVisiblePets == 20)
        #expect(wired.defaultLingerSeconds == 1.5)
        #expect(wired.effectiveKeepVisibleWhileWorking(for: "orca:alpha") == true)
        #expect(wired.effectiveKeepVisibleWhileWorking(for: "orca:beta") == false)
        #expect(wired.effectiveLingerSeconds(for: "orca:beta") == 0.0)
        #expect(wired.effectiveLingerSeconds(for: "orca:gamma") == 12.5)
        #expect(wired.effectiveLingerSeconds(for: "orca:alpha") == 1.5)

        // Restore inheritance via nil
        cfg = cfg.settingBotKeepVisibleWhileWorking(nil, for: "orca:alpha")
        cfg = cfg.settingBotLingerSeconds(nil, for: "orca:beta")
        let inherited = StageBehaviorRuntimePolicy.fromConfig(cfg)
        #expect(inherited.effectiveKeepVisibleWhileWorking(for: "orca:alpha") == false)
        #expect(inherited.effectiveLingerSeconds(for: "orca:beta") == 1.5)

        // 3) Short fractional linger (1.5s < doneTTLSec 6.0s): expires at t+1.5s, stale .done snapshot at t+2.0s
        //    must NOT re-summon the bot, while fresh .working re-entry at t+2.5s re-summons cleanly.
        let baseWall: Int64 = 1_780_000_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-linger", hookWrittenAtMs: baseWall - 1000)

        var smCfg = StageConfig.default
        smCfg.displayMode = .desktop
        smCfg.maxConcurrentPets = 2
        smCfg.lingerSeconds = 1.5
        smCfg = smCfg.settingBotKeepVisibleWhileWorking(true, for: "orca:alpha")
        smCfg = smCfg.settingBotLingerSeconds(15.0, for: "orca:gamma")
        let sm = StageStateMachine(config: smCfg, stageWidth: 1280)

        let t0: Double = 1000.0
        let sWork = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "l-work-1", occurredAtMs: baseWall,
                state: .working, sessionId: "sess-a", hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-linger", bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(sWork, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.bots["orca:alpha"]?.displayName == "Alpha")

        clock.advance(ms: 1000)
        let sDone = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "l-done-1", occurredAtMs: baseWall + 1000,
                state: .done, sessionId: "sess-a", hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-linger", bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(sDone, displayDecision: nil, emitSoundAlerts: false, now: t0 + 1.0)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:alpha"]?.phase != .leaving)

        // Advance past 1.5s linger (t0 + 2.6): tick expires linger and triggers leaving
        _ = sm.tick(dt: 0.1, now: t0 + 2.6)
        #expect(sm.bots["orca:alpha"]?.phase == .leaving || sm.bots["orca:alpha"] == nil)

        // Stale .done snapshot at t0 + 2.8 (still inside 6.0s doneTTLSec!) must NOT re-summon alpha!
        _ = sm.applySnapshot(sDone, displayDecision: nil, emitSoundAlerts: false, now: t0 + 2.8)
        #expect(sm.bots["orca:alpha"]?.phase == .leaving || sm.bots["orca:alpha"] == nil)

        // Fresh .working re-entry at t0 + 3.0 cleanly brings alpha back
        clock.advance(ms: 2000)
        let sReenter = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "l-work-2", occurredAtMs: baseWall + 3000,
                state: .working, sessionId: "sess-a2", hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-linger", bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(sReenter, displayDecision: nil, emitSoundAlerts: false, now: t0 + 3.0)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:alpha"]?.phase != .leaving)
        #expect(sm.bots["orca:alpha"]?.displayName == "Alpha")

        // 4) Concurrent swap under maxVisiblePets = 2 across 3 unique bots never mixes botId/displayName
        let sBeta = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "l-beta-1", occurredAtMs: baseWall + 3500,
                state: .working, sessionId: "sess-b", hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-linger", bot: "beta", displayName: "Beta"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(sBeta, displayDecision: nil, emitSoundAlerts: false, now: t0 + 3.5)

        let sGammaAsk = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "l-gamma-1", occurredAtMs: baseWall + 4000,
                state: .asking, sessionId: "sess-g", hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-linger", bot: "gamma", displayName: "Gamma"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        let capReport = sm.applySnapshot(sGammaAsk, displayDecision: nil, emitSoundAlerts: false, now: t0 + 4.0)
        #expect(capReport.visibleEntityIds.count == 2)
        // Priority: gamma (asking) + alpha (keepVisibleWhileWorking) beat beta (plain working)
        #expect(Set(capReport.visibleEntityIds) == Set(["orca:gamma", "orca:alpha"]))
        #expect(sm.bots["orca:alpha"]?.botId == "orca:alpha")
        #expect(sm.bots["orca:alpha"]?.displayName == "Alpha")
        #expect(sm.bots["orca:gamma"]?.botId == "orca:gamma")
        #expect(sm.bots["orca:gamma"]?.displayName == "Gamma")
        #expect(sm.bots["orca:beta"]?.botId == "orca:beta")
        #expect(sm.bots["orca:beta"]?.displayName == "Beta")
        #expect(sm.bots["orca:beta"]?.isVisibleOnStage == false)
        #expect(sm.bots["orca:beta"]?.visibilityReason == "max_visible_pets_cap")
    }

    // MARK: - 8. Strict Visible-Window Cap Across Enter/Exit/Backfill & Neighboring Anchor Conflict Isolation

    @Test("Sequential 3 working bots under maxVisiblePets=2 never exceed 2 visible bots across enter/leaving/backfill, and mixed/neighboring placements isolate conflicts with zero window overlap")
    func testStrictCapAcrossTransitionsAndMixedNeighboringPlacements() throws {
        let baseWall: Int64 = 1_790_000_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 200_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-cap", hookWrittenAtMs: baseWall - 1000)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pet050-mixed-placements-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let stateStore = PetStateStore(fileURL: tmpDir.appendingPathComponent("state.json"))
        let seededState = PersistedStageState(
            schemaVersion: 2,
            placements: [
                // Conflict case: canonical + stale bare key -> canonical MUST win!
                "orca:alpha": PetPlacement(anchorX: 136, anchorY: 4, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 84, relativeOffsetY: 4, isRelativeToOrca: true),
                "alpha": PetPlacement(anchorX: 500, anchorY: 4, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 448, relativeOffsetY: 4, isRelativeToOrca: true),
                // Legacy bare keys only 3pt apart (neighboring anchors)
                "beta": PetPlacement(anchorX: 188, anchorY: 4, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 136, relativeOffsetY: 4, isRelativeToOrca: true),
                "gamma": PetPlacement(anchorX: 191, anchorY: 4, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 139, relativeOffsetY: 4, isRelativeToOrca: true),
                // Harness ID key MUST NOT leak into orca:codex
                "codex": PetPlacement(anchorX: 700, anchorY: 4, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 648, relativeOffsetY: 4, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        )
        stateStore.save(seededState)

        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        cfg.maxConcurrentPets = 2
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, stateStore: stateStore)

        // 1) Canonical priority & conflict isolation
        #expect(sm.rawPlacement(for: "orca:alpha")?.anchorX == 136)
        #expect(sm.rawPlacement(for: "orca:beta")?.anchorX == 188)
        #expect(sm.rawPlacement(for: "orca:gamma")?.anchorX == 191)
        #expect(sm.rawPlacement(for: "orca:codex") == nil)
        #expect(sm.rawPlacement(for: "codex")?.anchorX == 700)

        // 2) Sequential 3 working bots (plus 2 sessions on alpha counting as 1 unique Bot) under cap=2
        let t0: Double = 2000.0
        _ = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-a1", occurredAtMs: baseWall, state: .working, sessionId: "s-a1", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "alpha", displayName: "Alpha"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        )
        let snapA2 = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-a2", occurredAtMs: baseWall + 50, state: .working, sessionId: "s-a2", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "alpha", displayName: "Alpha"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(snapA2, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.orderedVisibleBots.count == 1)

        let snapAB = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-b1", occurredAtMs: baseWall + 100, state: .working, sessionId: "s-b1", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "beta", displayName: "Beta"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(snapAB, displayDecision: nil, emitSoundAlerts: false, now: t0 + 0.5)
        #expect(sm.orderedVisibleBots.count == 2)

        // Third working bot arrives -> visible count MUST NEVER exceed 2 (including any leaving bots)!
        let snapABC = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-g1", occurredAtMs: baseWall + 200, state: .working, sessionId: "s-g1", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "gamma", displayName: "Gamma"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(snapABC, displayDecision: nil, emitSoundAlerts: false, now: t0 + 1.0)
        #expect(sm.orderedVisibleBots.count <= 2)
        _ = sm.tick(dt: 0.1, now: t0 + 1.1)
        #expect(sm.orderedVisibleBots.count <= 2)

        // Finish both alpha sessions -> alpha exits and queued beta/gamma cleanly backfill within cap=2!
        _ = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-a1-end", occurredAtMs: baseWall + 300, state: .idle, sessionId: "s-a1", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "alpha", displayName: "Alpha"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        )
        let snapBackfill = store.ingest(
            event: Event(source: .orca, harness: .orca, eventId: "c-a2-end", occurredAtMs: baseWall + 310, state: .idle, sessionId: "s-a2", hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-cap", bot: "alpha", displayName: "Alpha"),
            provenance: .authenticatedOrcaPlugin,
            context: SnapshotContext(detectedHarnesses: [.orca])
        ).snapshot
        _ = sm.applySnapshot(snapBackfill, displayDecision: nil, emitSoundAlerts: false, now: t0 + 1.5)
        #expect(sm.orderedVisibleBots.count <= 2)
        let visibleAfterBackfill = Set(sm.orderedVisibleBots.map(\.botId))
        #expect(visibleAfterBackfill == Set(["orca:beta", "orca:gamma"]))

        // 3) Neighboring anchors (3pt apart) stay at their exact saved coordinates without render-time separation or mutating state.json
        let preserved = SlotAllocator.resolveNonOverlappingScreenPositions(
            candidates: [
                .init(botId: "orca:beta", position: CGPoint(x: 188, y: 40), priorityRank: 100),
                .init(botId: "orca:gamma", position: CGPoint(x: 191, y: 40), priorityRank: 100)
            ],
            windowWidth: 122,
            windowHeight: 133,
            minHorizontalGap: 6,
            screenFrames: [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        )
        let bx = try #require(preserved["orca:beta"]?.x)
        let gx = try #require(preserved["orca:gamma"]?.x)
        #expect(bx == 188.0)
        #expect(gx == 191.0)

        // Single pet stays at exact saved anchor (no unnecessary nudge)
        let singlePos = SlotAllocator.resolveNonOverlappingScreenPositions(
            candidates: [.init(botId: "orca:beta", position: CGPoint(x: 188, y: 40), priorityRank: 100)],
            windowWidth: 122,
            windowHeight: 133,
            minHorizontalGap: 6,
            screenFrames: [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        )
        #expect(singlePos["orca:beta"]?.x == 188)

        // 4) Restart preserves user's persisted placements intact
        let smReloaded = StageStateMachine(config: cfg, stageWidth: 1280, stateStore: stateStore)
        #expect(smReloaded.rawPlacement(for: "orca:alpha")?.anchorX == 136)
        #expect(smReloaded.rawPlacement(for: "orca:beta")?.anchorX == 188)
        #expect(smReloaded.rawPlacement(for: "orca:gamma")?.anchorX == 191)
    }

    // MARK: - 7. Sync Reconciliation vs Lost Completion, Fault Tolerance, Long Tasks & Same-Bot Multi-Session

    @Test("applySync reconciles lost done after 2 distinct post-grace sync misses while preserving 6s linger on normal done, transient fault tolerance, long tasks with fixed stateStartedAt, same-Bot multi-session, asking, and structured workers")
    func testSyncReconcilesLostDoneWhilePreservingFaultToleranceLongTasksAndMultiSession() {
        let baseWall: Int64 = 1_766_300_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let ctx = SnapshotContext(detectedHarnesses: [.orca])
        let cfg = StageConfig(maxConcurrentPets: 4, keepVisibleWhileWorking: false, lingerSeconds: 6.0)
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)

        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-sync-rec", hookWrittenAtMs: baseWall)

        // A) Normal completion path: `working` -> `done` respects user's 6s lingerSeconds and exits cleanly (never stuck 180s).
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "norm-w1",
                occurredAtMs: baseWall + 1_000, state: .working, sessionId: "sess-normal",
                activity: .thinking, hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "gamma", displayName: "Gamma"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = sm.applySnapshot(store.snapshot(context: ctx), displayDecision: nil, emitSoundAlerts: false, now: 1001.0)
        clock.advance(ms: 4_000)
        let doneRes = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "norm-d1",
                occurredAtMs: baseWall + 5_000, state: .done, sessionId: "sess-normal",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "gamma", displayName: "Gamma"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = sm.applySnapshot(doneRes.snapshot, displayDecision: nil, emitSoundAlerts: false, now: 1005.0)
        #expect(sm.bots["orca:gamma"]?.phase != .leaving)
        // At +5.0s (< 6.0s linger) still lingering; at +6.5s (> 6.0s linger) leaving!
        _ = sm.applySnapshot(store.sweep().snapshot, displayDecision: nil, emitSoundAlerts: false, now: 1010.0)
        #expect(sm.bots["orca:gamma"]?.phase != .leaving)
        clock.advance(ms: 6_500)
        _ = sm.applySnapshot(store.sweep().snapshot, displayDecision: nil, emitSoundAlerts: false, now: 1011.5)
        #expect(sm.bots["orca:gamma"] == nil || sm.bots["orca:gamma"]?.phase == .leaving)

        // B) Lost completion (`done` missed) vs transient fault tolerance + same-Bot multi-session + asking + structured worker:
        let tStart = clock.now().wallMs
        // Bot alpha has TWO concurrent ordinary sessions (`sess-a1` will miss `done`, `sess-a2` stays working)
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "a1-w",
                occurredAtMs: tStart, state: .working, sessionId: "sess-a1",
                activity: .coding, hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "a2-w",
                occurredAtMs: tStart, state: .working, sessionId: "sess-a2",
                activity: .coding, hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        // Bot beta has ONE ordinary session (`sess-b1` settles silently with missed `done`)
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "b1-w",
                occurredAtMs: tStart, state: .working, sessionId: "sess-b1",
                activity: .thinking, hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "beta", displayName: "Beta"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        // Bot delta has an `asking` session (MUST NEVER be pruned by sync)
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "d1-ask",
                occurredAtMs: tStart, state: .asking, sessionId: "sess-d1",
                activity: .asking, hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "delta", displayName: "Delta"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        // Bot epsilon has a structured worker (`worker:*`, MUST NEVER be pruned by sync)
        _ = store.reconcileStructuredOrcaWorkers(
            activeWorkers: [
                OrcaStructuredWorkerRecord(
                    dispatchId: "ctx-eps-1", botId: "epsilon",
                    sessionId: "sess-eps-1", occurredAtMs: tStart
                )
            ],
            context: ctx
        )

        // 1) Within grace (<10s): empty/partial sync MUST NOT count as a miss or prune anything.
        clock.advance(ms: 4_000)
        _ = store.applySync(LegacySyncPayload(
            source: .orca,
            entries: [LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-a2", occurredAtMs: tStart)],
            occurredAtMs: clock.now().wallMs,
            provenance: .authenticatedOrcaPlugin
        ), context: ctx)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-b1", botNamespace: "beta"))?.urgency == .working)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a1", botNamespace: "alpha"))?.urgency == .working)

        // 2) At +12s (past 10s grace): first sync omission = miss #1 (transient `agents.list` fault tolerance -> STILL alive!).
        clock.advance(ms: 8_000)
        _ = store.applySync(LegacySyncPayload(
            source: .orca,
            entries: [LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-a2", occurredAtMs: tStart)],
            occurredAtMs: clock.now().wallMs,
            provenance: .authenticatedOrcaPlugin
        ), context: ctx)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-b1", botNamespace: "beta"))?.urgency == .working)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a1", botNamespace: "alpha"))?.urgency == .working)

        // 3) Back-to-back sync only +3s later (<8s min spacing): MUST NOT double-count as miss #2!
        clock.advance(ms: 3_000)
        _ = store.applySync(LegacySyncPayload(
            source: .orca,
            entries: [LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-a2", occurredAtMs: tStart)],
            occurredAtMs: clock.now().wallMs,
            provenance: .authenticatedOrcaPlugin
        ), context: ctx)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-b1", botNamespace: "beta"))?.urgency == .working)

        // 4) Second distinct sync (+10s after miss #1, >=8s spacing) still omitting `sess-b1` and `sess-a1`:
        //    - `sess-b1` (beta) and `sess-a1` (alpha finished sibling) are cleanly reconciled (~22s instead of 180s)!
        //    - `sess-a2` (alpha still working) stays active without interrupting alpha!
        //    - `sess-d1` (`asking`) and `worker:ctx-eps-1` (structured worker) remain untouched!
        clock.advance(ms: 7_000)
        let afterReconcile = store.applySync(LegacySyncPayload(
            source: .orca,
            entries: [LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-a2", occurredAtMs: tStart)],
            occurredAtMs: clock.now().wallMs,
            provenance: .authenticatedOrcaPlugin
        ), context: ctx)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-b1", botNamespace: "beta")) == nil)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a1", botNamespace: "alpha")) == nil)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a2", botNamespace: "alpha"))?.urgency == .working)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-d1", botNamespace: "delta"))?.urgency == .asking)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-eps-1", botNamespace: "epsilon"))?.urgency == .working)

        let alphaBot = afterReconcile.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }
        #expect(alphaBot?.urgency == .working)
        #expect(alphaBot?.sessions.count == 1)

        // 5) Reusing the same `sessionId` ("sess-b1") for a genuinely NEW turn (occurredAtMs > old turn) is accepted immediately,
        //    while an older stale replay (occurredAtMs <= tStart) is rejected!
        let staleReplay = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "b1-stale-replay",
                occurredAtMs: tStart, state: .working, sessionId: "sess-b1",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "beta", displayName: "Beta"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        #expect(!staleReplay.isAccepted)

        let newTurn = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "b1-new-turn",
                occurredAtMs: clock.now().wallMs, state: .working, sessionId: "sess-b1",
                hostBundle: WindowTrackerCore.orcaBundleID,
                connectionId: "orca-sync-rec", bot: "beta", displayName: "Beta"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        #expect(newTurn.isAccepted)

        // C) Long-running task (>180s and >650s) with fixed `entry.occurredAtMs = tStart` (real `worker.ts` stateStartedAt):
        //    Periodic sync keeps `sess-a2` alive past 650s (> maxEventAgeMs 600s) and preserves `.coding` activity!
        for _ in 0..<7 {
            clock.advance(ms: 100_000) // +700s total
            _ = store.applySync(LegacySyncPayload(
                source: .orca,
                entries: [LegacySyncEntry(bot: "alpha", displayName: "Alpha", state: .working, sessionId: "sess-a2", occurredAtMs: tStart)],
                occurredAtMs: nil, // live plugin omits top-level occurred_at_ms on `type: "sync"`
                provenance: .authenticatedOrcaPlugin
            ), context: ctx)
            let a2 = store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a2", botNamespace: "alpha"))
            #expect(a2?.urgency == .working)
            #expect(a2?.activity == .coding)
        }

        // D) When `sync` stops arriving completely (e.g. plugin offline), 180s safety watchdog TTL remains intact (not shortened!):
        clock.advance(ms: 120_000) // 120s without sync -> still alive (< 180s watchdog)
        #expect(store.sweep(context: ctx).snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }?.urgency == .working)
        clock.advance(ms: 70_000) // 190s without sync -> watchdog cleans it up on sweep!
        _ = store.sweep(context: ctx)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-a2", botNamespace: "alpha")) == nil)
    }

    // MARK: - 8. Multi-Pet Drag Isolation & Avoidance-Free Drop

    @Test("Dragging one pet across stationary or overlapping pets causes zero displacement, and drop preserves exact position")
    func testMultiPetDragAndDropPreservesExactPositionsWithoutAvoidance() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let winW: CGFloat = 124.0
        let winH: CGFloat = 132.0
        let gap: CGFloat = 6.0

        // (a) Two originally overlapping pets (sakiko=324, soyo=333, 9pt apart) plus third stationary pet (tomori=136).
        //     While dragging sakiko right across tomori and soyo, stationary pets stay at 0 offset across every drag step.
        let dragSweeps: [CGPoint] = [
            CGPoint(x: 324, y: 13),
            CGPoint(x: 220, y: 10),
            CGPoint(x: 136, y: 4),  // directly on top of tomori
            CGPoint(x: 333, y: 4),  // directly on top of soyo
            CGPoint(x: 600, y: 40)
        ]
        for dragPos in dragSweeps {
            let resolved = SlotAllocator.resolveNonOverlappingScreenPositions(
                candidates: [
                    .init(botId: "orca:sakiko", position: dragPos, isDragging: true, priorityRank: 100),
                    .init(botId: "orca:soyo", position: CGPoint(x: 333, y: 4), isDragging: false, priorityRank: 100),
                    .init(botId: "orca:tomori", position: CGPoint(x: 136, y: 4), isDragging: false, priorityRank: 100)
                ],
                windowWidth: winW,
                windowHeight: winH,
                minHorizontalGap: gap,
                screenFrames: screens
            )
            #expect(resolved["orca:sakiko"] == dragPos)
            #expect(resolved["orca:soyo"] == CGPoint(x: 333, y: 4))
            #expect(resolved["orca:tomori"] == CGPoint(x: 136, y: 4))
        }

        // (b) Dropping directly on top of a stationary pet preserves the exact dropped coordinate (no avoidance nudge).
        let stationary = [CGPoint(x: 136, y: 4), CGPoint(x: 333, y: 4)]
        let dropOnSoyo = SlotAllocator.resolveDropPosition(
            droppedPosition: CGPoint(x: 340, y: 8),
            stationaryPositions: stationary,
            windowWidth: winW,
            windowHeight: winH,
            minHorizontalGap: gap,
            screenFrames: screens
        )
        #expect(dropOnSoyo == CGPoint(x: 340, y: 8))

        // (c) Dropping in open space preserves exact drop coordinate.
        let openDrop = SlotAllocator.resolveDropPosition(
            droppedPosition: CGPoint(x: 920, y: 120),
            stationaryPositions: stationary,
            windowWidth: winW,
            windowHeight: winH,
            minHorizontalGap: gap,
            screenFrames: screens
        )
        #expect(openDrop == CGPoint(x: 920, y: 120))

        // (d) Screen edge drop clamps within screen bounds without disturbing stationary pets.
        let narrowScreen = [CGRect(x: 0, y: 0, width: 420, height: 800)]
        let crowdedStationary = [CGPoint(x: 120, y: 20), CGPoint(x: 260, y: 20)]
        let edgeDrop = SlotAllocator.resolveDropPosition(
            droppedPosition: CGPoint(x: 80, y: 20),
            stationaryPositions: crowdedStationary,
            windowWidth: winW,
            windowHeight: winH,
            minHorizontalGap: gap,
            screenFrames: narrowScreen
        )
        let halfW = winW * 0.5
        let loX = narrowScreen[0].minX + halfW + 4.0
        let hiX = narrowScreen[0].maxX - halfW - 4.0
        #expect(edgeDrop.x >= loX && edgeDrop.x <= hiX)
        #expect(edgeDrop.y == 20)
        // Stationary pets remain untouched when resolving post-drop positions.
        let afterDrop = SlotAllocator.resolveNonOverlappingScreenPositions(
            candidates: [
                .init(botId: "orca:a", position: crowdedStationary[0], priorityRank: 100),
                .init(botId: "orca:b", position: crowdedStationary[1], priorityRank: 100),
                .init(botId: "orca:c", position: edgeDrop, priorityRank: 100)
            ],
            windowWidth: winW,
            windowHeight: winH,
            minHorizontalGap: gap,
            screenFrames: narrowScreen
        )
        #expect(afterDrop["orca:a"] == crowdedStationary[0])
        #expect(afterDrop["orca:b"] == crowdedStationary[1])
        #expect(afterDrop["orca:c"] == edgeDrop)
    }

    // MARK: - 10. Active-Work Stroll, Activity Alternation, Badge Visibility & Cross-Bot Interaction Fixes

    @Test("Working pet strolls within roamRadius after initial buffer without peer avoidance")
    func testWorkingStrollWithinRoamRadiusWithoutPeerAvoidance() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 75.0
        cfg.showDiscoveredBots = false

        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        var t: Double = 10_000.0
        sm.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        sm.handleEvent(bot: "tomori", state: .working, origin: .orca, activity: .reading, now: t)
        // Drop both pets 14pt apart (much closer than minSep = spriteWidth * 0.8 = 76.8pt).
        sm.beginDrag(botId: "sakiko", screenCenterX: 300, screenBottomY: 20, now: t)
        sm.endDrag(botId: "sakiko", screenCenterX: 300, screenBottomY: 20, now: t + 0.1)
        sm.beginDrag(botId: "tomori", screenCenterX: 314, screenBottomY: 20, now: t + 0.2)
        sm.endDrag(botId: "tomori", screenCenterX: 314, screenBottomY: 20, now: t + 0.3)

        let sakikoDropX = try #require(sm.bots["sakiko"]?.anchoredX)
        // Right after drop (within 4s buffer), anchoredX stays at drop position.
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(abs((sm.bots["sakiko"]?.anchoredX ?? 0) - sakikoDropX) < 1.0)

        // Advance past the 6-14s active stroll pause and verify both pets move within their roamRadius and separate.
        for _ in 0..<180 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let sakikoAfter = try #require(sm.bots["sakiko"])
        let tomoriAfter = try #require(sm.bots["tomori"])
        let sakikoMoved = abs(sakikoAfter.anchoredX - sakikoDropX)
        let tomoriMoved = abs(tomoriAfter.anchoredX - 314.0)
        #expect(sakikoMoved > 5.0 || tomoriMoved > 5.0)
        #expect(abs(sakikoAfter.anchoredX - (sakikoAfter.placement?.anchorX ?? 0)) <= 75.5)
        #expect(abs(tomoriAfter.anchoredX - (tomoriAfter.placement?.anchorX ?? 0)) <= 75.5)
    }

    @Test("Working without explicit activity alternates idle and thinking, and v04/v05 packs retain top-right activity badge")
    func testWorkingIdleThinkingAlternationAndBadgeRetention() throws {
        let cfg = StageConfig.default
        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0)
        var t: Double = 20_000.0
        sm.handleEvent(bot: "soyo", state: .working, origin: .orca, activity: nil, now: t)

        // Settle from entering -> steady .working
        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let settledAt = try #require(sm.bots["soyo"]?.phaseEnteredAt)
        #expect(sm.bots["soyo"]?.phase == .working)

        // 14s cycle: [0, 2) idle, [2, 9) thinking, [9, 13) running, [13, 14) idle
        sm.tick(dt: 0.1, now: settledAt + 1.0)
        #expect(sm.displayActivity(for: "soyo", now: settledAt + 1.0) == nil)
        #expect(sm.preferredExtendedKey(for: "soyo") == nil)

        // [2, 9) thinking window (settledAt + 5.0)
        sm.tick(dt: 0.1, now: settledAt + 5.0)
        #expect(sm.displayActivity(for: "soyo", now: settledAt + 5.0) == .thinking)
        #expect(sm.preferredExtendedKey(for: "soyo") == "thinking")

        // [9, 13) running window (settledAt + 9.5) -> Row 7 base `.running` with nil extended key
        sm.tick(dt: 0.1, now: settledAt + 9.5)
        #expect(sm.displayActivity(for: "soyo", now: settledAt + 9.5) == .running)
        #expect(sm.bots["soyo"]?.animation == .running)
        #expect(sm.preferredExtendedKey(for: "soyo") == nil)

        // [13, 14) tail idle window (settledAt + 13.5)
        sm.tick(dt: 0.1, now: settledAt + 13.5)
        #expect(sm.displayActivity(for: "soyo", now: settledAt + 13.5) == nil)

        // v04/v05 badge retention policy keeps badge even when usedExtended == true
        #expect(ActivityBadgePolicy.shouldShowBadge(activity: .coding, usedExtended: true) == true)
        #expect(ActivityBadgePolicy.shouldShowBadge(activity: .thinking, usedExtended: true) == true)
        #expect(ActivityBadgePolicy.shouldShowBadge(activity: nil, usedExtended: true) == false)
    }

    @Test("StageAnimationPolicy maps handoff, dispatch, and worker_done to extended keys while keeping baseAnimation .idle")
    func testInteractionExtendedAnimationMapping() {
        let handoff = StageAnimationPolicy.resolve(phase: .working, activity: .coding, deltaX: 0.0, activeInteractionKind: .handoff)
        #expect(handoff.baseAnimation == .idle)
        #expect(handoff.preferredExtendedKey == "handoff")

        let dispatch = StageAnimationPolicy.resolve(phase: .working, activity: nil, deltaX: 0.0, activeInteractionKind: .dispatch)
        #expect(dispatch.baseAnimation == .idle)
        #expect(dispatch.preferredExtendedKey == "dispatch")

        let workerDone = StageAnimationPolicy.resolve(phase: .reviewing, activity: nil, deltaX: 0.0, activeInteractionKind: .worker_done)
        #expect(workerDone.baseAnimation == .idle)
        #expect(workerDone.preferredExtendedKey == "worker_done")
    }

    @Test("v2 syncSnapshotInteractions summons absent partner temporarily, never invents a reply, nudges anchored bots without mutating anchorX, and cleans up")
    func testV2SnapshotInteractionSummonWithoutFakeReplyAndAnchoredNudge() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        cfg.lingerSeconds = 2.0
        cfg.roamRadiusPt = 75.0

        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        // Pre-anchor sakiko at 200 and soyo at 350
        store.save(PersistedStageState(
            placements: [
                "orca:sakiko": PetPlacement(anchorX: 200, anchorY: 10, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 200, relativeOffsetY: 10, isRelativeToOrca: true),
                "orca:soyo": PetPlacement(anchorX: 350, anchorY: 10, roamRadius: 75, relativeEdge: "left", relativeOffsetX: 350, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let clock = ManualSessionClock(wallMs: 30_000_000, continuousMs: 10_000)
        let sessionStore = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = sessionStore.beginPendingHandshake(harness: .orca, connectionId: "orca-ix", hookWrittenAtMs: 29_999_000)

        // Only sakiko is active; soyo has NO active session.
        _ = sessionStore.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "ix-sakiko-1",
                occurredAtMs: 30_000_000,
                state: .working,
                sessionId: "sess-sakiko",
                activity: .coding,
                connectionId: "orca-ix",
                bot: "sakiko",
                displayName: "Sakiko"
            ),
            context: .default
        )

        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        var t: Double = 30_000.0
        sm.applySnapshot(sessionStore.snapshot(), now: t)
        #expect(sm.bots["orca:sakiko"] != nil)
        #expect(sm.bots["orca:soyo"] == nil)

        // Send handoff from sakiko -> soyo while soyo is absent.
        let snapWithIx = sessionStore.applyHandoff(
            id: "ix-handoff-1",
            fromBot: "sakiko",
            toBot: "soyo",
            kind: .handoff,
            summary: "Please review",
            durationSec: 6.0
        )
        sm.applySnapshot(snapWithIx, now: t)
        // Re-applying the same snapshot must not duplicate reply scheduling.
        sm.applySnapshot(snapWithIx, now: t + 0.2)

        #expect(sm.bots["orca:soyo"] != nil)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .interaction)
        #expect(sm.bots["orca:sakiko"]?.preferredExtendedKey == "handoff")
        // Receiver Stage 1 (approach / send / inFlight): waving ready pose with nil extended key
        #expect(sm.bots["orca:soyo"]?.animation == .waving)
        #expect(sm.bots["orca:soyo"]?.preferredExtendedKey == nil)
        // Anchored anchorX must never be mutated, while anchoredTargetX nudged closer.
        #expect(sm.bots["orca:sakiko"]?.placement?.anchorX == 200.0)
        #expect(sm.bots["orca:soyo"]?.placement?.anchorX == 350.0)

        // Advance past p = 0.66 (6.0 * 0.66 = 3.96s) -> soyo switches to reply pose, without inventing a reply bubble.
        for _ in 0..<41 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["orca:soyo"]?.preferredExtendedKey == "reply")
        #expect(sm.bots["orca:soyo"]?.bubble == nil)
        #expect((sm.bots["orca:soyo"]?.interactionProtectionUntil ?? 0.0) > t)
        #expect(sm.bots["orca:sakiko"]?.placement?.anchorX == 200.0)
        #expect(sm.bots["orca:soyo"]?.placement?.anchorX == 350.0)

        // Advance past interaction expiry (6s) + linger -> soyo exits cleanly without staying permanent.
        clock.advance(ms: 6_000)
        t += 6.0
        sm.applySnapshot(sessionStore.snapshot(), now: t)
        for _ in 0..<100 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["orca:soyo"] == nil)
        #expect(sm.config.showDiscoveredBots == false)
    }

    // MARK: - 11. Targeted Audit Fixes (P1-1, P1-2, P2-1..P2-4)

    @Test("P1-1: Anchored pet entering .asking mid-stroll stops at current X with needsHighRefreshRate == false")
    func testAskingStopsAnchoredStrollAndAvoids60fpsSpin() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = StageConfig.default
        cfg.roamRadiusPt = 120.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "orca:sakiko": PetPlacement(anchorX: 300, anchorY: 10, roamRadius: 120, relativeEdge: "left", relativeOffsetX: 300, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let clock = ManualSessionClock(wallMs: 40_000_000, continuousMs: 20_000)
        let sessionStore = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = sessionStore.beginPendingHandshake(harness: .orca, connectionId: "orca-p1-1", hookWrittenAtMs: 39_999_000)
        _ = sessionStore.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "p1-1-work",
                occurredAtMs: 40_000_000,
                state: .working,
                sessionId: "sess-p1-1",
                activity: .coding,
                connectionId: "orca-p1-1",
                bot: "sakiko",
                displayName: "Sakiko"
            ),
            context: .default
        )

        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        var t: Double = 40_000.0
        sm.applySnapshot(sessionStore.snapshot(), now: t)

        // Advance until pet is actively mid-stroll (anchoredTargetX != anchoredX).
        var caughtMidStroll = false
        for _ in 0..<200 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            if let st = sm.bots["orca:sakiko"], abs(st.anchoredTargetX - st.anchoredX) > 10.0 {
                caughtMidStroll = true
                break
            }
        }
        #expect(caughtMidStroll == true)

        // Switch into .asking while mid-stroll.
        clock.advance(ms: 1_000)
        t += 1.0
        let askingSnap = sessionStore.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "p1-1-ask",
                occurredAtMs: clock.now().wallMs,
                state: .asking,
                sessionId: "sess-p1-1",
                activity: .asking,
                connectionId: "orca-p1-1",
                bot: "sakiko",
                displayName: "Sakiko"
            ),
            context: .default
        )
        sm.applySnapshot(askingSnap.snapshot, now: t)
        // Advance past bubble pop-in (0.15s + 0.05s) so only movement could keep 60fps alive.
        t += 0.5
        sm.tick(dt: 0.1, now: t)

        let askingBot = try #require(sm.bots["orca:sakiko"])
        #expect(askingBot.anchoredTargetX == askingBot.anchoredX)
        #expect(sm.needsHighRefreshRate(now: t) == false)
    }

    @Test("P1-2: Dual-anchored interaction with large roamRadius preserves >= 130pt spacing, left/right order, and facing")
    func testDualAnchoredInteractionSymmetricSpacingNoCrossing() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = StageConfig.default
        cfg.roamRadiusPt = 240.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "orca:sakiko": PetPlacement(anchorX: 200, anchorY: 10, roamRadius: 240, relativeEdge: "left", relativeOffsetX: 200, relativeOffsetY: 10, isRelativeToOrca: true),
                "orca:soyo": PetPlacement(anchorX: 600, anchorY: 10, roamRadius: 240, relativeEdge: "left", relativeOffsetX: 600, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        var t: Double = 50_000.0
        sm.handleEvent(bot: "orca:sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        sm.handleEvent(bot: "orca:soyo", state: .working, origin: .orca, activity: .reading, now: t)
        _ = sm.handleInteraction(fromBot: "orca:sakiko", toBot: "orca:soyo", kind: .handoff, summary: "Sync", durationSec: 8.0, now: t)

        let sakikoTarget = try #require(sm.bots["orca:sakiko"]?.anchoredTargetX)
        let soyoTarget = try #require(sm.bots["orca:soyo"]?.anchoredTargetX)
        #expect(sakikoTarget < soyoTarget)
        #expect((soyoTarget - sakikoTarget) >= 130.0)
        #expect(sm.bots["orca:sakiko"]?.facingOverride == true)
        #expect(sm.bots["orca:soyo"]?.facingOverride == false)
        #expect(sm.bots["orca:sakiko"]?.placement?.anchorX == 200.0)
        #expect(sm.bots["orca:soyo"]?.placement?.anchorX == 600.0)

        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let sAfter = try #require(sm.bots["orca:sakiko"])
        let yAfter = try #require(sm.bots["orca:soyo"])
        #expect(sAfter.anchoredX < yAfter.anchoredX)
        #expect((yAfter.anchoredX - sAfter.anchoredX) >= 130.0)

        // Close-starting dual-anchored pair (200 vs 260, roam 240) also pulls cleanly to >= 130pt without reversing.
        store.save(PersistedStageState(
            placements: [
                "orca:sakiko": PetPlacement(anchorX: 200, anchorY: 10, roamRadius: 240, relativeEdge: "left", relativeOffsetX: 200, relativeOffsetY: 10, isRelativeToOrca: true),
                "orca:soyo": PetPlacement(anchorX: 260, anchorY: 10, roamRadius: 240, relativeEdge: "left", relativeOffsetX: 260, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))
        let smClose = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        smClose.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        smClose.handleEvent(bot: "orca:sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        smClose.handleEvent(bot: "orca:soyo", state: .working, origin: .orca, activity: .reading, now: t)
        _ = smClose.handleInteraction(fromBot: "orca:sakiko", toBot: "orca:soyo", kind: .handoff, summary: "Close sync", durationSec: 8.0, now: t)
        let closeL = try #require(smClose.bots["orca:sakiko"]?.anchoredTargetX)
        let closeR = try #require(smClose.bots["orca:soyo"]?.anchoredTargetX)
        #expect(closeL < closeR)
        #expect((closeR - closeL) >= 130.0)
        #expect(smClose.bots["orca:sakiko"]?.facingOverride == true)
        #expect(smClose.bots["orca:soyo"]?.facingOverride == false)
    }

    @Test("P2-1, P2-2, P2-3, P2-4: Done keeps interaction bubble, follow hides solo summoned bot, drop respects boundingRect, mixed facing uses global X, and reviewing returns to anchor")
    func testP2TargetedRegressions() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = StageConfig.default
        cfg.displayMode = .follow
        cfg.showDiscoveredBots = false
        cfg.roamRadiusPt = 160.0

        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "orca:sakiko": PetPlacement(anchorX: 600, anchorY: 10, roamRadius: 160, relativeEdge: "left", relativeOffsetX: 200, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let clock = ManualSessionClock(wallMs: 60_000_000, continuousMs: 30_000)
        let sessionStore = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = sessionStore.beginPendingHandshake(harness: .orca, connectionId: "orca-p2", hookWrittenAtMs: 59_999_000)
        _ = sessionStore.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "p2-sakiko-work",
                occurredAtMs: 60_000_000,
                state: .working,
                sessionId: "sess-p2",
                activity: .coding,
                connectionId: "orca-p2",
                bot: "sakiko",
                displayName: "Sakiko"
            ),
            context: .default
        )

        let sm = StageStateMachine(config: cfg, stageWidth: 1000.0, stateStore: store)
        // Non-zero Orca frame minX (400) tests global vs local facing math (P2-4).
        sm.updateOrcaFrame(CGRect(x: 400, y: 0, width: 1000, height: 800))

        var t: Double = 60_000.0
        let ixSnap = sessionStore.applyHandoff(
            id: "ix-p2-1",
            fromBot: "sakiko",
            toBot: "soyo",
            kind: .worker_done,
            summary: "Worker finished",
            durationSec: 6.0
        )

        // P2-2: In follow mode when Orca partner is hidden (even if globalVisible == true for another host),
        // a summoned Orca partner must NOT appear solo.
        let hiddenSakikoEntity = EntityDisplayState(
            entityId: "orca:sakiko",
            target: .orcaBot(botId: "sakiko"),
            harness: .orca,
            urgency: .working,
            activity: .coding,
            badgeCount: 1,
            winningSessionKey: nil,
            winningHostBinding: nil,
            visible: false,
            temporarilyVisibleUnbound: false,
            matchedHostPID: nil,
            matchedHostBundleId: nil,
            hostHintMessage: nil,
            reason: "host_inactive"
        )
        let hiddenDecision = StageDisplayDecision(
            visible: true,
            visibleEntityIds: [],
            entities: [hiddenSakikoEntity],
            windowDecision: WindowTrackDecision(
                visible: true,
                orcaFrontmost: false,
                orcaAppKitFrame: CGRect(x: 400, y: 0, width: 1000, height: 800),
                stageAppKitFrame: CGRect(x: 400, y: 0, width: 1000, height: 800),
                reason: "ok"
            ),
            unrecognizedHostHints: [:],
            reason: "ok"
        )
        sm.applySnapshot(ixSnap, displayDecision: hiddenDecision, now: t)
        #expect(sm.bots["orca:soyo"]?.isVisibleOnStage == false)

        // Now bring Orca to foreground -> both visible, facing uses global X (sakiko at 600 vs soyo local slot + 400).
        let visibleSakikoEntity = EntityDisplayState(
            entityId: "orca:sakiko",
            target: .orcaBot(botId: "sakiko"),
            harness: .orca,
            urgency: .working,
            activity: .coding,
            badgeCount: 1,
            winningSessionKey: nil,
            winningHostBinding: nil,
            visible: true,
            temporarilyVisibleUnbound: false,
            matchedHostPID: nil,
            matchedHostBundleId: nil,
            hostHintMessage: nil,
            reason: "ok"
        )
        let visibleDecision = StageDisplayDecision(
            visible: true,
            visibleEntityIds: ["orca:sakiko"],
            entities: [visibleSakikoEntity],
            windowDecision: WindowTrackDecision(
                visible: true,
                orcaFrontmost: true,
                orcaAppKitFrame: CGRect(x: 400, y: 0, width: 1000, height: 800),
                stageAppKitFrame: CGRect(x: 400, y: 0, width: 1000, height: 800),
                reason: "ok"
            ),
            unrecognizedHostHints: [:],
            reason: "ok"
        )
        sm.applySnapshot(ixSnap, displayDecision: visibleDecision, now: t)
        let sakiko = try #require(sm.bots["orca:sakiko"])
        let soyo = try #require(sm.bots["orca:soyo"])
        #expect(soyo.isVisibleOnStage == true)
        let orcaMinX = 400.0
        let soyoGlobalX = soyo.isAnchored ? soyo.anchoredX : (orcaMinX + soyo.targetX)
        let sakikoExpectedRight = (sakiko.anchoredX < soyoGlobalX) || (sakiko.anchoredX == soyoGlobalX && "orca:sakiko" < "orca:soyo")
        #expect(sakiko.facingOverride == sakikoExpectedRight)
        #expect(soyo.facingOverride == !sakikoExpectedRight)

        // P2-1: .done snapshot refresh must NOT overwrite active .interaction bubble.
        clock.advance(ms: 500)
        t += 0.5
        let doneSnap = sessionStore.ingest(
            event: Event(
                source: .orca,
                harness: .orca,
                eventId: "p2-sakiko-done",
                occurredAtMs: clock.now().wallMs,
                state: .done,
                sessionId: "sess-p2",
                connectionId: "orca-p2",
                bot: "sakiko",
                displayName: "Sakiko",
                outcome: .success
            ),
            context: .default
        )
        sm.applySnapshot(doneSnap.snapshot, displayDecision: visibleDecision, now: t)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .interaction)
        #expect(sm.bots["orca:sakiko"]?.bubble?.text == "Worker finished")

        // P2-4: After interaction expires while sakiko is in .reviewing, sakiko walks back to anchorX=600 and stops cleanly.
        clock.advance(ms: 7_000)
        t += 7.0
        sm.applySnapshot(sessionStore.snapshot(), displayDecision: visibleDecision, now: t)
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        if let revSakiko = sm.bots["orca:sakiko"] {
            #expect(abs(revSakiko.anchoredX - 600.0) <= 1.0)
            #expect(abs(revSakiko.anchoredTargetX - revSakiko.anchoredX) <= 1.0)
            #expect(sm.needsHighRefreshRate(now: t) == false)
        }

        // P2-3: resolveDropPosition clamps to non-fullscreen boundingRect without nudging away from stationary peers.
        let nonFullscreenOrca = CGRect(x: 200, y: 100, width: 500, height: 600)
        let dropped = SlotAllocator.resolveDropPosition(
            droppedPosition: CGPoint(x: 680, y: 120),
            stationaryPositions: [CGPoint(x: 620, y: 120)],
            windowWidth: 122,
            windowHeight: 133,
            minHorizontalGap: 6.0,
            screenFrames: [CGRect(x: 0, y: 0, width: 1920, height: 1080)],
            boundingRect: nonFullscreenOrca
        )
        #expect(dropped.x >= nonFullscreenOrca.minX + 65.0)
        #expect(dropped.x <= nonFullscreenOrca.maxX - 65.0)
        #expect(dropped.x == nonFullscreenOrca.maxX - 65.0)

        // P2-3 follow-up: dropping > 40pt outside a non-fullscreen Orca window must NOT attach/clamp back inside Orca.
        let outsideDrop = CGPoint(x: 900, y: 120)
        let outsideBoundingRect: CGRect? = (nonFullscreenOrca.width >= 320.0 && nonFullscreenOrca.height >= 200.0 && nonFullscreenOrca.insetBy(dx: -40.0, dy: -40.0).contains(outsideDrop))
            ? nonFullscreenOrca
            : nil
        let resolvedOutside = SlotAllocator.resolveDropPosition(
            droppedPosition: outsideDrop,
            stationaryPositions: [CGPoint(x: 620, y: 120)],
            windowWidth: 122,
            windowHeight: 133,
            minHorizontalGap: 6.0,
            screenFrames: [CGRect(x: 0, y: 0, width: 1920, height: 1080)],
            boundingRect: outsideBoundingRect
        )
        #expect(outsideBoundingRect == nil)
        #expect(resolvedOutside.x == 900.0)
    }

    @Test("Disabling bot-to-bot avoidance keeps overlapping pets in place while preserving cross-bot collab convergence")
    func testDisabledAvoidanceKeepsOverlappingPetsInPlaceAndPreservesCollab() throws {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let exactOverlap = SlotAllocator.resolveNonOverlappingScreenPositions(
            candidates: [
                .init(botId: "orca:sakiko", position: CGPoint(x: 420, y: 24), priorityRank: 100),
                .init(botId: "orca:soyo", position: CGPoint(x: 420, y: 24), priorityRank: 100)
            ],
            windowWidth: 124,
            windowHeight: 132,
            minHorizontalGap: 6,
            screenFrames: screens
        )
        #expect(exactOverlap["orca:sakiko"] == CGPoint(x: 420, y: 24))
        #expect(exactOverlap["orca:soyo"] == CGPoint(x: 420, y: 24))

        let droppedOnPeer = SlotAllocator.resolveDropPosition(
            droppedPosition: CGPoint(x: 420, y: 24),
            stationaryPositions: [CGPoint(x: 420, y: 24)],
            windowWidth: 124,
            windowHeight: 132,
            minHorizontalGap: 6,
            screenFrames: screens
        )
        #expect(droppedOnPeer == CGPoint(x: 420, y: 24))

        // Cross-bot collaboration still brings two distant bots closer together facing each other.
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.showDiscoveredBots = false
        let stateStore = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: stateStore)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 90_000.0
        sm.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        sm.handleEvent(bot: "soyo", state: .working, origin: .orca, activity: .reading, now: t)
        sm.beginDrag(botId: "sakiko", screenCenterX: 160, screenBottomY: 24, now: t)
        sm.endDrag(botId: "sakiko", screenCenterX: 160, screenBottomY: 24, now: t + 0.1)
        sm.beginDrag(botId: "soyo", screenCenterX: 980, screenBottomY: 24, now: t + 0.2)
        sm.endDrag(botId: "soyo", screenCenterX: 980, screenBottomY: 24, now: t + 0.3)

        t += 1.0
        sm.handleInteraction(fromBot: "sakiko", toBot: "soyo", kind: .handoff, summary: "Please check", now: t)
        for _ in 0..<80 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let sAfter = try #require(sm.bots["sakiko"])
        let yAfter = try #require(sm.bots["soyo"])
        #expect(abs(sAfter.anchoredX - yAfter.anchoredX) < 820.0)
        #expect(sAfter.anchoredX < yAfter.anchoredX)
    }

    @Test("Normalizes orca_session_id prefix and UUID case across SessionKey, structured workers, sync, and nested parent folding")
    func testOrcaSessionIdNormalizationDeduplicationAndParentFolding() {
        let tStart: Int64 = 1_766_186_000_000
        let clock = ManualSessionClock(wallMs: tStart, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let ctx = SnapshotContext(runtimeState: .running, visible: true, language: .zh)
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "orca-norm-1", hookWrittenAtMs: tStart - 5_000))
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "codex-norm-1", hookWrittenAtMs: tStart - 5_000))

        let upperUUID = "B2C3D4E5-F6A7-4890-ABCD-1234567890EF"
        let lowerUUID = upperUUID.lowercased()

        // 1. Plugin emits uppercase prefixed session_id; structured worker uses bare lowercase UUID.
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "norm-orca-1",
                occurredAtMs: tStart, state: .working,
                sessionId: "ORCA_SESSION_ID:\(upperUUID)",
                connectionId: "orca-norm-1", bot: "sakiko", displayName: "Sakiko"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = store.reconcileStructuredOrcaWorkers(
            activeWorkers: [
                OrcaStructuredWorkerRecord(
                    dispatchId: "ctx-norm-1",
                    botId: "sakiko",
                    sessionId: lowerUUID,
                    occurredAtMs: tStart + 50
                )
            ],
            context: ctx
        )
        // 2. Sync arrives with lowercase prefixed session_id.
        _ = store.applySync(
            LegacySyncPayload(
                source: .orca,
                entries: [LegacySyncEntry(bot: "sakiko", displayName: "Sakiko", state: .working, sessionId: "orca_session_id:\(lowerUUID)", occurredAtMs: tStart)],
                occurredAtMs: tStart + 100,
                provenance: .authenticatedOrcaPlugin
            ),
            context: ctx
        )
        // 3. Nested codex child arrives with prefixed uppercase parent_session_id.
        let childRes = store.ingest(
            event: Event(
                source: .hook, harness: .codex, eventId: "norm-codex-1",
                occurredAtMs: tStart + 150, state: .working,
                sessionId: "codex-child-1",
                connectionId: "codex-norm-1",
                parentSessionId: "ORCA_SESSION_ID:\(upperUUID)",
                bot: "sakiko"
            ),
            provenance: .authenticatedHookHTTP,
            context: ctx
        )
        if case .acceptedFolded = childRes.outcome {
            // Expected folded under normalized Orca parent.
        } else {
            Issue.record("Expected codex child to fold into normalized Orca parent, got \(String(describing: childRes.outcome))")
        }

        let snap = store.snapshot(context: ctx)
        let orcaBot = snap.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "sakiko" }
        #expect(orcaBot?.badgeCount == 1)
        #expect(orcaBot?.sessions.count == 1)
        #expect(orcaBot?.sessions.first?.key.sessionId == lowerUUID)
        let codexSnap = snap.harnesses.first { $0.harness == .codex }
        #expect(codexSnap?.badgeCount == 0)
    }

    @Test("applySync reconciles disappeared ghost asking sessions after 60s grace + 3 misses while preserving active asking and sibling renewal")
    func testApplySyncReconcilesStaleGhostAskingWithoutHurtingActiveAskingOrSiblings() {
        let tStart: Int64 = 1_766_187_000_000
        let clock = ManualSessionClock(wallMs: tStart, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let ctx = SnapshotContext(runtimeState: .running, visible: true, language: .zh)
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "orca-ask-rec", hookWrittenAtMs: tStart - 5_000))

        // Bot alpha has:
        // - sess-ghost-ask: an orphaned `asking` session (never appears in sync)
        // - sess-live-ask: a genuinely waiting `asking` session (kept alive in sync)
        // - sess-live-work: a sibling `working` session (must still be renewed by sync despite asking on same bot)
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "ask-ghost",
                occurredAtMs: tStart, state: .asking, sessionId: "sess-ghost-ask",
                activity: .asking, connectionId: "orca-ask-rec", bot: "alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "ask-live",
                occurredAtMs: tStart, state: .asking, sessionId: "sess-live-ask",
                activity: .asking, connectionId: "orca-ask-rec", bot: "alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "work-live",
                occurredAtMs: tStart, state: .working, sessionId: "sess-live-work",
                activity: .thinking, connectionId: "orca-ask-rec", bot: "alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )

        // Within 60s grace (e.g. +20s, +30s, +40s): ghost asking MUST NOT be pruned yet.
        for delta in [20_000 as Int64, 10_000, 10_000] {
            clock.advance(ms: delta)
            _ = store.applySync(
                LegacySyncPayload(
                    source: .orca,
                    entries: [
                        LegacySyncEntry(bot: "alpha", state: .waiting, sessionId: "sess-live-ask", occurredAtMs: tStart),
                        LegacySyncEntry(bot: "alpha", state: .working, sessionId: "sess-live-work", occurredAtMs: tStart)
                    ],
                    occurredAtMs: clock.now().wallMs,
                    provenance: .authenticatedOrcaPlugin
                ),
                context: ctx
            )
        }
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-ghost-ask", botNamespace: "alpha"))?.urgency == .asking)

        // Past 60s grace (+65s, +75s -> 2 misses): still alive until 3rd distinct miss.
        clock.advance(ms: 25_000) // +65s total
        _ = store.applySync(
            LegacySyncPayload(
                source: .orca,
                entries: [
                    LegacySyncEntry(bot: "alpha", state: .waiting, sessionId: "sess-live-ask", occurredAtMs: tStart),
                    LegacySyncEntry(bot: "alpha", state: .working, sessionId: "sess-live-work", occurredAtMs: tStart)
                ],
                occurredAtMs: clock.now().wallMs,
                provenance: .authenticatedOrcaPlugin
            ),
            context: ctx
        )
        clock.advance(ms: 10_000) // +75s total (miss #2)
        _ = store.applySync(
            LegacySyncPayload(
                source: .orca,
                entries: [
                    LegacySyncEntry(bot: "alpha", state: .waiting, sessionId: "sess-live-ask", occurredAtMs: tStart),
                    LegacySyncEntry(bot: "alpha", state: .working, sessionId: "sess-live-work", occurredAtMs: tStart)
                ],
                occurredAtMs: clock.now().wallMs,
                provenance: .authenticatedOrcaPlugin
            ),
            context: ctx
        )
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-ghost-ask", botNamespace: "alpha"))?.urgency == .asking)

        // 3rd distinct miss (+85s total): ghost asking is pruned, while active asking & sibling working stay!
        clock.advance(ms: 10_000) // +85s total (miss #3)
        let afterPrune = store.applySync(
            LegacySyncPayload(
                source: .orca,
                entries: [
                    LegacySyncEntry(bot: "alpha", state: .waiting, sessionId: "sess-live-ask", occurredAtMs: tStart),
                    LegacySyncEntry(bot: "alpha", state: .working, sessionId: "sess-live-work", occurredAtMs: tStart)
                ],
                occurredAtMs: clock.now().wallMs,
                provenance: .authenticatedOrcaPlugin
            ),
            context: ctx
        )
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-ghost-ask", botNamespace: "alpha")) == nil)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-live-ask", botNamespace: "alpha"))?.urgency == .asking)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .orca, sessionId: "sess-live-work", botNamespace: "alpha"))?.urgency == .working)

        let alphaBot = afterPrune.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }
        #expect(alphaBot?.badgeCount == 2)
    }
}
