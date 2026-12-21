import Foundation
import SQLite3
import Testing
@testable import OrcaPetStageCore

@Suite("Orca Structured Worker Tracking, Attribution, Lifecycle & Click-Dedup Coexistence Tests")
struct OrcaStructuredWorkerTests {

    private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "rc=\(rc)"
            if let errPtr { sqlite3_free(errPtr) }
            throw NSError(domain: "SQLiteTest", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func createFixtureDatabases(
        in dir: URL,
        orchSQL: String,
        asdSQL: String
    ) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let orchURL = dir.appendingPathComponent("orchestration.db")
        let asdURL = dir.appendingPathComponent("agent-session-domain.db")

        var db1: OpaquePointer? = nil
        #expect(sqlite3_open(orchURL.path, &db1) == SQLITE_OK)
        defer { if let db1 { sqlite3_close(db1) } }
        try execSQL(db1!, """
            CREATE TABLE runs (
              id TEXT PRIMARY KEY,
              coordinator_orca_session_id TEXT
            );
            CREATE TABLE dispatch_contexts (
              id TEXT PRIMARY KEY,
              run_id TEXT NOT NULL,
              assignee_orca_session_id TEXT,
              creator_dispatch_id TEXT,
              creator_orca_session_id TEXT,
              status TEXT NOT NULL,
              dispatched_at TEXT,
              completed_at TEXT
            );
            CREATE TABLE worker_dispatches (
              dispatch_id TEXT PRIMARY KEY,
              state TEXT NOT NULL,
              stage TEXT NOT NULL,
              updated_at TEXT
            );
            CREATE TABLE worker_presence (
              dispatch_id TEXT PRIMARY KEY,
              presence TEXT NOT NULL,
              updated_at TEXT
            );
            CREATE TABLE worker_dock_facts (
              dispatch_id TEXT PRIMARY KEY,
              state TEXT NOT NULL,
              settlement TEXT,
              changed_at INTEGER
            );
            """)
        if !orchSQL.isEmpty {
            try execSQL(db1!, orchSQL)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: orchURL.path)

        var db2: OpaquePointer? = nil
        #expect(sqlite3_open(asdURL.path, &db2) == SQLITE_OK)
        defer { if let db2 { sqlite3_close(db2) } }
        try execSQL(db2!, """
            CREATE TABLE agent_session_records (
              session_id TEXT PRIMARY KEY,
              record_json TEXT NOT NULL
            );
            """)
        if !asdSQL.isEmpty {
            try execSQL(db2!, asdSQL)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: asdURL.path)
    }

    private func createBotDir(botsDir: URL, slug: String, name: String) throws {
        let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = "{\"id\":\"\(slug)\",\"name\":\"\(name)\",\"avatarColor\":\"#4A90E2\"}"
        let file = dir.appendingPathComponent("bot.json")
        try Data(json.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    }

    @Test("Reader attributes direct and nested active workers strictly to dispatching Bots, ignoring idle/settled/historical/non-Bot/expired/group rows")
    func testReaderAttributionAndStrictFiltering() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-worker-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("orca-data", isDirectory: true)
        let botsDir = root.appendingPathComponent("bots", isDirectory: true)
        try createBotDir(botsDir: botsDir, slug: "alpha", name: "Alpha")
        try createBotDir(botsDir: botsDir, slug: "beta", name: "Beta")
        try createBotDir(botsDir: botsDir, slug: "group-team", name: "Team")

        let nowMs: Int64 = 1_800_000_000_000
        let liveDeadline = nowMs + 25_000
        let expiredDeadline = nowMs - 60_000

        let alphaDir = botsDir.appendingPathComponent("alpha").path
        let betaDir = botsDir.appendingPathComponent("beta").path
        let groupDir = botsDir.appendingPathComponent("group-team").path
        let humanRepoDir = root.appendingPathComponent("normal-repo").path

        let orchSQL = """
            INSERT INTO runs VALUES ('run-a', 'coord-alpha');
            INSERT INTO runs VALUES ('run-b', 'coord-beta');
            INSERT INTO runs VALUES ('run-h', 'coord-human');
            INSERT INTO runs VALUES ('run-g', 'coord-group');

            -- 1) Active direct worker for alpha (VALID)
            INSERT INTO dispatch_contexts VALUES ('ctx-a1', 'run-a', 'sess-w-a1', NULL, 'coord-alpha', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-a1', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-a1', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-a1', 'ready', NULL, \(nowMs - 2000));

            -- 2) Active nested sub-worker spawned by ctx-b-parent under beta (VALID -> walks chain to coord-beta)
            INSERT INTO dispatch_contexts VALUES ('ctx-b-parent', 'run-b', 'sess-w-b0', NULL, 'coord-beta', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO dispatch_contexts VALUES ('ctx-b-child', 'run-b', 'sess-w-b1', 'ctx-b-parent', 'sess-w-b0', 'dispatched', '2026-12-20 12:00:01', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-b-child', 'ready', 'input_accepted', '2026-12-20T12:00:01.000Z');
            INSERT INTO worker_presence VALUES ('ctx-b-child', 'working', '2026-12-20 12:00:01');
            INSERT INTO worker_dock_facts VALUES ('ctx-b-child', 'ready', NULL, \(nowMs - 1000));

            -- 3) Historical completed worker whose presence still says 'working' (MUST IGNORE)
            INSERT INTO dispatch_contexts VALUES ('ctx-hist', 'run-a', 'sess-w-hist', NULL, 'coord-alpha', 'completed', '2026-12-20 11:00:00', '2026-12-20 11:05:00');
            INSERT INTO worker_dispatches VALUES ('ctx-hist', 'succeeded', 'settled', '2026-12-20T11:05:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-hist', 'working', '2026-12-20 11:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-hist', 'succeeded', NULL, \(nowMs - 300_000));

            -- 4) Dispatched worker sitting idle waiting for input (lastTurn.state = 'settled', unclosed terminal -> MUST IGNORE)
            INSERT INTO dispatch_contexts VALUES ('ctx-idle-wait', 'run-a', 'sess-w-idle', NULL, 'coord-alpha', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-idle-wait', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-idle-wait', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-idle-wait', 'ready', NULL, \(nowMs - 3000));

            -- 5) Dispatched worker with expired lease (crashed without updating DB -> MUST IGNORE)
            INSERT INTO dispatch_contexts VALUES ('ctx-expired', 'run-a', 'sess-w-exp', NULL, 'coord-alpha', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-expired', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-expired', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-expired', 'ready', NULL, \(nowMs - 3000));

            -- 6) Resting / stopped / failed / abandoned rows (MUST IGNORE)
            INSERT INTO dispatch_contexts VALUES ('ctx-rest', 'run-a', 'sess-w-rest', NULL, 'coord-alpha', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-rest', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-rest', 'resting', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-rest', 'ready', NULL, \(nowMs - 3000));

            INSERT INTO dispatch_contexts VALUES ('ctx-stopped', 'run-a', 'sess-w-stop', NULL, 'coord-alpha', 'failed', '2026-12-20 11:00:00', '2026-12-20 11:01:00');
            INSERT INTO worker_dispatches VALUES ('ctx-stopped', 'stopped', 'process_stopped', '2026-12-20T11:01:00.000Z');
            INSERT INTO worker_dock_facts VALUES ('ctx-stopped', 'stopped', 'stopped:now', \(nowMs - 5000));

            INSERT INTO dispatch_contexts VALUES ('ctx-failed', 'run-a', 'sess-w-fail', NULL, 'coord-alpha', 'failed', '2026-12-20 11:00:00', '2026-12-20 11:01:00');
            INSERT INTO worker_dispatches VALUES ('ctx-failed', 'failed', 'settled', '2026-12-20T11:01:00.000Z');
            INSERT INTO worker_dock_facts VALUES ('ctx-failed', 'failed', NULL, \(nowMs - 5000));

            -- 7) Non-Bot human repo coordinator and group-* coordinator (MUST IGNORE)
            INSERT INTO dispatch_contexts VALUES ('ctx-human', 'run-h', 'sess-w-human', NULL, 'coord-human', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-human', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-human', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-human', 'ready', NULL, \(nowMs - 1000));

            INSERT INTO dispatch_contexts VALUES ('ctx-group', 'run-g', 'sess-w-group', NULL, 'coord-group', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-group', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-group', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-group', 'ready', NULL, \(nowMs - 1000));
            """

        let asdSQL = """
            INSERT INTO agent_session_records VALUES ('coord-alpha', '{"launchDirectory":"\(alphaDir)","options":{"model":"secret-model"},"lastTurn":{"state":"settled","prompt":"private"}}');
            INSERT INTO agent_session_records VALUES ('coord-beta', '{"launchDirectory":"\(betaDir)","lastTurn":{"state":"settled"}}');
            INSERT INTO agent_session_records VALUES ('coord-human', '{"launchDirectory":"\(humanRepoDir)","lastTurn":{"state":"settled"}}');
            INSERT INTO agent_session_records VALUES ('coord-group', '{"launchDirectory":"\(groupDir)","lastTurn":{"state":"settled"}}');

            INSERT INTO agent_session_records VALUES ('sess-w-a1', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(liveDeadline)},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-w-b1', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(liveDeadline)},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-w-idle', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(liveDeadline)},"lastTurn":{"state":"settled"}}');
            INSERT INTO agent_session_records VALUES ('sess-w-exp', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(expiredDeadline)},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-w-human', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(liveDeadline)},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-w-group', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(liveDeadline)},"lastTurn":{"state":"open"}}');
            """

        try createFixtureDatabases(in: dataDir, orchSQL: orchSQL, asdSQL: asdSQL)

        let reader = OrcaStructuredWorkerReader(orcaDataDir: dataDir, botsDir: botsDir)
        let result = reader.poll(
            previouslyTrackedDispatchIds: ["ctx-hist", "ctx-stopped", "ctx-failed", "ctx-rest"],
            nowWallMs: nowMs
        )

        #expect(result.transientReadError == false)
        #expect(result.activeWorkers.count == 2)
        #expect(result.activeWorkers[0].dispatchId == "ctx-a1")
        #expect(result.activeWorkers[0].botId == "alpha")
        #expect(result.activeWorkers[0].sessionId == "sess-w-a1")
        #expect(result.activeWorkers[1].dispatchId == "ctx-b-child")
        #expect(result.activeWorkers[1].botId == "beta")
        #expect(result.activeWorkers[1].sessionId == "sess-w-b1")

        #expect(result.terminalOutcomesByDispatchId["ctx-hist"] == .succeeded)
        #expect(result.terminalOutcomesByDispatchId["ctx-stopped"] == .cancelledOrStopped)
        #expect(result.terminalOutcomesByDispatchId["ctx-failed"] == .failed)
        #expect(result.terminalOutcomesByDispatchId["ctx-rest"] == .cancelledOrStopped)

        // Security hygiene: world-writable DB fails closed!
        let orchURL = dataDir.appendingPathComponent("orchestration.db")
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: orchURL.path)
        let rejected = reader.poll(previouslyTrackedDispatchIds: ["ctx-a1"], nowWallMs: nowMs)
        #expect(rejected.activeWorkers.isEmpty)
        #expect(rejected.terminalOutcomesByDispatchId["ctx-a1"] == .cancelledOrStopped)
    }

    @Test("Home Chat finishing first keeps Bot visible while workers run, deduplicates multi-worker and nested tool, starts linger only on last task end, and never forges handshake")
    func testStructuredWorkerLifecycleCoexistenceAndLinger() {
        let baseWall: Int64 = 1_800_100_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-conn-1", hookWrittenAtMs: baseWall - 1000)

        var cfg = StageConfig.default
        cfg.displayMode = .follow
        cfg.keepVisibleWhileWorking = false
        cfg.lingerSeconds = 3.0
        cfg = cfg.settingBotKeepVisibleWhileWorking(true, for: "orca:alpha")
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        let ctx = SnapshotContext(
            detectedHarnesses: [.orca, .codex],
            orcaBotDisplayNames: ["orca:alpha": "Alpha", "orca:beta": "Beta"]
        )

        // 1) Reconcile 2 active workers on alpha + 1 on beta BEFORE plugin handshake:
        //    MUST NOT forge Orca plugin handshake!
        let wA1 = OrcaStructuredWorkerRecord(dispatchId: "ctx-a1", botId: "alpha", sessionId: "sess-w-a1", occurredAtMs: baseWall)
        let wA2 = OrcaStructuredWorkerRecord(dispatchId: "ctx-a2", botId: "alpha", sessionId: "sess-w-a2", occurredAtMs: baseWall + 50)
        let wB1 = OrcaStructuredWorkerRecord(dispatchId: "ctx-b1", botId: "beta", sessionId: "sess-w-b1", occurredAtMs: baseWall + 80)
        let r1 = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA1, wA2, wB1], context: ctx)
        #expect(r1.changed == true)
        let orcaSnap1 = r1.snapshot.harnesses.first { $0.harness == .orca }
        #expect(orcaSnap1?.connection.state == .pendingHandshake)
        #expect(r1.snapshot.connectedHarnessCount == 0)

        // Same Bot multi-worker counts as 1 unique Bot with 2 active sessions; cross-Bot isolated cleanly.
        let alphaBot1 = orcaSnap1?.namedBots.first { $0.botId == "alpha" }
        let betaBot1 = orcaSnap1?.namedBots.first { $0.botId == "beta" }
        #expect(alphaBot1?.urgency == .working)
        #expect(alphaBot1?.sessions.count == 2)
        #expect(betaBot1?.urgency == .working)
        #expect(betaBot1?.sessions.count == 1)

        // 2) Nested underlying tool (codex) with parentSessionId == sess-w-a1 is automatically folded/suppressed!
        let activeOrcaIds = WindowTrackerCore.activeOrcaSessionIds(in: r1.snapshot)
        #expect(activeOrcaIds.contains("sess-w-a1"))
        #expect(activeOrcaIds.contains("sess-w-a2"))
        #expect(activeOrcaIds.contains("sess-w-b1"))

        let nestedCodex = store.ingest(
            event: Event(
                source: .hook, harness: .codex, eventId: "codex-nested-1",
                occurredAtMs: baseWall + 100, state: .working, sessionId: "codex-inner-1",
                hostBundle: WindowTrackerCore.orcaBundleID, parentSessionId: "sess-w-a1"
            ),
            provenance: .authenticatedHookHTTP,
            context: ctx
        )
        let codexSnap = nestedCodex.snapshot.harnesses.first { $0.harness == .codex }
        #expect(codexSnap?.sessions.isEmpty == true)

        // 3) Home Chat runs on alpha, then finishes BEFORE workers -> alpha stays working (zero disappearance)!
        let homeWork = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "home-a-work",
                occurredAtMs: baseWall + 200, state: .working, sessionId: "sess-home-alpha",
                hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-conn-1",
                bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        let t0: Double = 1000.0
        _ = sm.applySnapshot(homeWork.snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.bots["orca:alpha"]?.urgency == .working)
        #expect(sm.bots.keys.filter { $0.contains("alpha") }.count == 1)

        // Home Chat ends and sweeps past 6s doneTTLSec -> alpha STILL working because workers are running!
        clock.advance(ms: 1000)
        _ = store.ingest(
            event: Event(
                source: .orca, harness: .orca, eventId: "home-a-done",
                occurredAtMs: baseWall + 1200, state: .done, sessionId: "sess-home-alpha",
                hostBundle: WindowTrackerCore.orcaBundleID, connectionId: "orca-conn-1",
                bot: "alpha", displayName: "Alpha"
            ),
            provenance: .authenticatedOrcaPlugin,
            context: ctx
        )
        clock.advance(ms: 8000)
        // Periodic plugin sync with empty bots[] MUST NOT wipe structured worker sessions!
        let afterSync = store.applySync(
            LegacySyncPayload(source: .orca, focusedBot: "beta", focusedBotProvided: true, entries: [], occurredAtMs: baseWall + 9200),
            context: ctx
        )
        let alphaAfterHomeIdle = afterSync.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }
        #expect(alphaAfterHomeIdle?.urgency == .working)
        #expect(alphaAfterHomeIdle?.sessions.count == 2)
        _ = sm.applySnapshot(afterSync, displayDecision: nil, emitSoundAlerts: false, now: t0 + 9.0)
        #expect(sm.bots["orca:alpha"]?.urgency == .working)
        #expect(sm.bots["orca:alpha"]?.phase != .leaving)
        // Zero fake bubbles emitted while workers run
        #expect(sm.bots["orca:alpha"]?.bubble == nil)

        // 4) Switch away from Orca to another app: alpha (keepVisibleWhileWorking=true) stays visible; beta hides!
        let orcaApp = HostProcessCandidate(
            pid: 100, uid: 501, bundleId: WindowTrackerCore.orcaBundleID,
            infoPlistBundleId: WindowTrackerCore.orcaBundleID, appName: "Orca",
            executablePath: "/Applications/Orca.app/Contents/MacOS/Orca",
            startedAtMs: baseWall - 60_000, isRegularApp: true, isHidden: false, isTerminated: false
        )
        let safariApp = HostProcessCandidate(
            pid: 200, uid: 501, bundleId: "com.apple.Safari",
            infoPlistBundleId: "com.apple.Safari", appName: "Safari",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
            startedAtMs: baseWall - 60_000, isRegularApp: true, isHidden: false, isTerminated: false
        )
        let policy = StageBehaviorRuntimePolicy.fromConfig(cfg)
        let decAway = WindowTrackerCore.evaluateDisplay(
            snapshot: afterSync,
            context: StageDisplayContext(
                displayMode: .follow,
                enabled: true,
                frontmost: safariApp,
                runningCandidates: [orcaApp, safariApp],
                windows: [],
                ownPID: 300,
                currentUID: 501,
                primaryScreenHeight: 1080,
                keepVisibleWhileWorkingEntityIds: policy.keepVisibleWhileWorkingEntityIds(in: afterSync),
                maxVisiblePets: policy.maxVisiblePets
            )
        )
        #expect(decAway.visible == true)
        #expect(decAway.visibleEntityIds == ["orca:alpha"])
        #expect(decAway.reason == "working_keep_visible")

        // 5) Worker 1 on alpha finishes while Worker 2 is still running -> alpha stays working (linger does NOT start)!
        clock.advance(ms: 2000)
        let rW1Done = store.reconcileStructuredOrcaWorkers(
            activeWorkers: [wA2],
            terminalOutcomesByDispatchId: ["ctx-a1": .succeeded, "ctx-b1": .cancelledOrStopped],
            context: ctx
        )
        // beta was stopped/cancelled -> exits immediately without done linger
        #expect(rW1Done.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "beta" } == nil)
        // alpha still working due to wA2
        #expect(rW1Done.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }?.urgency == .working)
        _ = sm.applySnapshot(rW1Done.snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0 + 11.0)
        #expect(sm.bots["orca:alpha"]?.urgency == .working)

        // 6) Last worker (wA2) finishes cleanly -> starts 3.0s linger ONCE, then exits cleanly after 3.0s!
        clock.advance(ms: 2000)
        let rAllDone = store.reconcileStructuredOrcaWorkers(
            activeWorkers: [],
            terminalOutcomesByDispatchId: ["ctx-a2": .succeeded],
            context: ctx
        )
        #expect(rAllDone.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }?.urgency == .done)
        _ = sm.applySnapshot(rAllDone.snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0 + 13.0)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:alpha"]?.phase != .leaving)

        // Still lingering at +2.0s (t0 + 15.0)
        _ = sm.tick(dt: 0.1, now: t0 + 15.0)
        #expect(sm.bots["orca:alpha"] != nil)
        #expect(sm.bots["orca:alpha"]?.phase != .leaving)

        // Past 3.0s linger (t0 + 16.2) -> exits cleanly!
        _ = sm.tick(dt: 0.1, now: t0 + 16.2)
        #expect(sm.bots["orca:alpha"]?.phase == .leaving || sm.bots["orca:alpha"] == nil)

        // 7) Retry (new dispatchId on same assignee session) cleanly re-activates alpha!
        clock.advance(ms: 4000)
        let wA3Retry = OrcaStructuredWorkerRecord(dispatchId: "ctx-a3-retry", botId: "alpha", sessionId: "sess-w-a2", occurredAtMs: baseWall + 17_200)
        let rRetry = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA3Retry], context: ctx)
        #expect(rRetry.changed == true)
        #expect(rRetry.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first { $0.botId == "alpha" }?.urgency == .working)
    }

    @Test("Click echo dedup (5f23922) never interferes with active structured workers, suppresses dropped-source fallback echoes, and preserves independent same-text speech")
    func testClickEchoDedupCoexistsWithActiveStructuredWorkers() {
        let now: Double = 9_000.0
        let clock = ManualSessionClock(wallMs: Int64(now * 1000.0), continuousMs: 50_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let ctx = SnapshotContext(detectedHarnesses: [.orca], orcaBotDisplayNames: ["orca:alpha": "Alpha", "orca:beta": "Beta"])

        let wA = OrcaStructuredWorkerRecord(dispatchId: "ctx-coex-a", botId: "alpha", sessionId: "sess-coex-a", occurredAtMs: Int64(now * 1000.0))
        let snap = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA], context: ctx).snapshot

        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        cfg.ttsSpeakEnabled = true
        cfg.clickCooldownSec = 0.0
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        _ = sm.applySnapshot(snap, displayDecision: nil, emitSoundAlerts: false, now: now)
        #expect(sm.bots["orca:alpha"]?.urgency == .working)
        #expect(sm.bots["orca:beta"] == nil)

        // Rapid double-click on worker-active alpha -> both phrases recorded in history
        let click1 = sm.handlePetClicked(botId: "orca:alpha", now: now + 0.1)
        let click2 = sm.handlePetClicked(botId: "orca:alpha", now: now + 0.2)
        #expect(click1 != nil && click2 != nil)

        // Late out-of-order arrival of click1 with dropped source ("") falling back to beta -> MUST NOT summon beta!
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok", playing: true, synthesizing: false, state: "playing",
                current: TTSRawItem(bot: "beta", text: click1!.phrase, source: "", at: now + 0.5)
            ),
            now: now + 0.5
        )
        #expect(sm.bots["orca:beta"] == nil)
        #expect(sm.bots["beta"] == nil)

        // Explicit `user_click` echo for beta must also never summon beta
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok", playing: true, synthesizing: false, state: "playing",
                current: TTSRawItem(bot: "beta", text: click2!.phrase, source: "user_click", at: now + 0.6)
            ),
            now: now + 0.6
        )
        #expect(sm.bots["orca:beta"] == nil)

        // Independent non-click speech (`source: "orca"`) from beta EVEN WITH IDENTICAL TEXT still summons orca:beta!
        sm.handleTTSStatus(
            TTSStatusPayload(
                status: "ok", playing: true, synthesizing: false, state: "playing",
                current: TTSRawItem(bot: "beta", text: click1!.phrase, source: "orca", at: now + 0.8)
            ),
            now: now + 0.8
        )
        #expect(sm.bots["orca:beta"] != nil)
        // Worker-active alpha stays undisturbed throughout!
        #expect(sm.bots["orca:alpha"]?.urgency == .working)
    }

    // MARK: - P1: Disconnect/Uninstall/Pause/Disable/In-Flight Race & Clean Recovery

    @Test("Explicit disconnect/uninstall blocks resurrection across multiple polls without harming other harnesses, distinguishes cold-start pendingHandshake, and recovers on reconnect")
    func testDisconnectUninstallNonResurrectionAndRecovery() {
        let baseWall: Int64 = 1_800_200_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let ctx = SnapshotContext(
            detectedHarnesses: [.orca, .codex],
            orcaBotDisplayNames: ["orca:alpha": "Alpha"]
        )
        let wA = OrcaStructuredWorkerRecord(dispatchId: "ctx-disc-a", botId: "alpha", sessionId: "sess-disc-a", occurredAtMs: baseWall)

        // 1) Cold-start pendingHandshake allows structured worker visibility without forging handshake
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-cold-1", hookWrittenAtMs: baseWall - 1000)
        #expect(store.isOrcaExplicitlyDisconnected == false)
        let rCold = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA], context: ctx)
        #expect(rCold.changed == true)
        #expect(rCold.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.count == 1)
        #expect(rCold.snapshot.connectedHarnessCount == 0)

        // Add an independent active Codex session that MUST survive Orca disconnect/clear
        _ = store.ingest(
            event: Event(
                source: .hook, harness: .codex, eventId: "codex-indep-1",
                occurredAtMs: baseWall + 50, state: .working, sessionId: "sess-codex-indep",
                hostBundle: "com.openai.codex"
            ),
            provenance: .authenticatedHookHTTP,
            context: ctx
        )

        // 2) User explicitly disconnects Orca -> derived workers cleared, Codex untouched, multi-poll cannot resurrect!
        let afterDisc = store.disconnect(harness: .orca, clearSessions: true, reason: .userDisconnected, context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)
        #expect(afterDisc.harnesses.first { $0.harness == .orca }?.namedBots.isEmpty == true)
        #expect(afterDisc.harnesses.first { $0.harness == .codex }?.sessions.count == 1)

        for pollIdx in 1...3 {
            clock.advance(ms: 2000)
            let wNext = OrcaStructuredWorkerRecord(
                dispatchId: "ctx-disc-a", botId: "alpha", sessionId: "sess-disc-a",
                occurredAtMs: baseWall + Int64(pollIdx * 2000)
            )
            let res = store.reconcileStructuredOrcaWorkers(activeWorkers: [wNext], context: ctx)
            #expect(res.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.isEmpty == true)
            #expect(res.snapshot.harnesses.first { $0.harness == .codex }?.sessions.count == 1)
            #expect(res.snapshot.connectedHarnessCount == 0)
        }

        // 3) Reconnect via beginPendingHandshake restores eligibility without forging verified handshake
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-reconn-2", hookWrittenAtMs: baseWall + 7000)
        #expect(store.isOrcaExplicitlyDisconnected == false)
        let rRecovered = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA], context: ctx)
        #expect(rRecovered.changed == true)
        #expect(rRecovered.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.first?.botId == "alpha")
        #expect(rRecovered.snapshot.connectedHarnessCount == 0)

        // 4) hookUninstalled also blocks resurrection and clearStructuredOrcaWorkers leaves Codex intact
        _ = store.disconnect(harness: .orca, clearSessions: true, reason: .hookUninstalled, context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)
        let rAfterUninst = store.reconcileStructuredOrcaWorkers(activeWorkers: [wA], context: ctx)
        #expect(rAfterUninst.snapshot.harnesses.first { $0.harness == .orca }?.namedBots.isEmpty == true)
        #expect(rAfterUninst.snapshot.harnesses.first { $0.harness == .codex }?.sessions.count == 1)
    }

    @Test("PollGate performs zero reads while paused/disabled/disconnected, fences in-flight stale results, coalesces unchanged polls, and renews TTL periodically")
    func testPollGateZeroReadsInFlightRaceAndCoalescing() {
        let gate = OrcaStructuredWorkerPollGate(ttlRenewalIntervalMs: 30_000)
        let wA = OrcaStructuredWorkerRecord(dispatchId: "ctx-g1", botId: "alpha", sessionId: "sess-g1", occurredAtMs: 1_000_000)

        // 1) Paused or disabled: zero background reads admitted
        _ = gate.updateEligibility(isStarted: true, enabled: true, paused: true, orcaExplicitlyDisconnected: false)
        #expect(gate.pollingAllowed == false)
        #expect(gate.beginBackgroundPoll() == nil)
        #expect(gate.beginBackgroundPoll() == nil)
        #expect(gate.readAttempts == 0)

        _ = gate.updateEligibility(isStarted: true, enabled: false, paused: false, orcaExplicitlyDisconnected: false)
        #expect(gate.beginBackgroundPoll() == nil)
        #expect(gate.readAttempts == 0)

        // 2) Resume -> begins polling cleanly; unchanged polls coalesce without main-thread dispatch until TTL renewal
        let resumeUpd = gate.updateEligibility(isStarted: true, enabled: true, paused: false, orcaExplicitlyDisconnected: false)
        #expect(resumeUpd.allowed == true)
        #expect(resumeUpd.transitionedToAllowed == true)

        let t1 = gate.beginBackgroundPoll()
        #expect(t1 != nil)
        #expect(gate.readAttempts == 1)
        let pollRes = OrcaStructuredWorkerPollResult(activeWorkers: [wA])
        #expect(gate.commitBackgroundPoll(capturedEpoch: t1!.epoch, result: pollRes, nowWallMs: 1_000_000) == true)
        #expect(gate.shouldApplyOnMainThread(capturedEpoch: t1!.epoch) == true)

        // Unchanged polls at +2s, +4s, +20s -> skip main-thread dispatch!
        for offsetMs: Int64 in [2_000, 4_000, 20_000] {
            let tk = gate.beginBackgroundPoll()!
            #expect(gate.commitBackgroundPoll(capturedEpoch: tk.epoch, result: pollRes, nowWallMs: 1_000_000 + offsetMs) == false)
        }
        // At +30s -> TTL renewal dispatches once
        let tRenew = gate.beginBackgroundPoll()!
        #expect(gate.commitBackgroundPoll(capturedEpoch: tRenew.epoch, result: pollRes, nowWallMs: 1_030_000) == true)

        // 3) In-flight race: poll starts under oldEpoch, user pauses before commit -> stale result rejected!
        let inFlight = gate.beginBackgroundPoll()!
        let pauseUpd = gate.updateEligibility(isStarted: true, enabled: true, paused: true, orcaExplicitlyDisconnected: false)
        #expect(pauseUpd.allowed == false)
        #expect(pauseUpd.shouldClearDerived == true)
        #expect(pauseUpd.epoch != inFlight.epoch)
        #expect(gate.commitBackgroundPoll(capturedEpoch: inFlight.epoch, result: pollRes, nowWallMs: 1_032_000) == false)
        #expect(gate.shouldApplyOnMainThread(capturedEpoch: inFlight.epoch) == false)

        // 4) Final exit transition dispatches immediately without waiting for TTL renewal
        _ = gate.updateEligibility(isStarted: true, enabled: true, paused: false, orcaExplicitlyDisconnected: false)
        let tActive = gate.beginBackgroundPoll()!
        #expect(gate.commitBackgroundPoll(capturedEpoch: tActive.epoch, result: pollRes, nowWallMs: 1_040_000) == true)
        let tExit = gate.beginBackgroundPoll()!
        let exitRes = OrcaStructuredWorkerPollResult(activeWorkers: [], terminalOutcomesByDispatchId: ["ctx-g1": .succeeded])
        #expect(gate.commitBackgroundPoll(capturedEpoch: tExit.epoch, result: exitRes, nowWallMs: 1_042_000) == true)
    }

    // MARK: - P2 & P3: NULL Lease Cap, Cache Invalidation, Symlink Isolation, and WAL/SHM Safety

    @Test("NULL leaseDeadlineAt enforces freshness cap, bot.json deletion invalidates cache immediately, and symlinked bot dirs fail closed")
    func testNullLeaseFreshnessCacheInvalidationAndSymlinkSafety() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-worker-p2p3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("orca-data", isDirectory: true)
        let botsDir = root.appendingPathComponent("bots", isDirectory: true)
        try createBotDir(botsDir: botsDir, slug: "alpha", name: "Alpha")
        try createBotDir(botsDir: botsDir, slug: "beta", name: "Beta")

        // Create an outside directory + symlink inside botsDir to verify symlink rejection
        let outsideDir = root.appendingPathComponent("outside-bot", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data(#"{"id":"gamma","name":"Gamma"}"#.utf8).write(to: outsideDir.appendingPathComponent("bot.json"))
        let symlinkBotDir = botsDir.appendingPathComponent("gamma", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkBotDir, withDestinationURL: outsideDir)

        let nowMs: Int64 = 1_800_300_000_000
        let twoDaysAgoMs = nowMs - (2 * 24 * 60 * 60 * 1000)
        let tenSecAgoMs = nowMs - 10_000

        let alphaDir = botsDir.appendingPathComponent("alpha").path
        let betaDir = botsDir.appendingPathComponent("beta").path
        let gammaDir = symlinkBotDir.path

        let orchSQL = """
            INSERT INTO runs VALUES ('run-a', 'coord-alpha');
            INSERT INTO runs VALUES ('run-b', 'coord-beta');
            INSERT INTO runs VALUES ('run-g', 'coord-gamma');

            -- 1) NULL leaseDeadlineAt + 2 days old -> MUST BE REJECTED!
            INSERT INTO dispatch_contexts VALUES ('ctx-null-old', 'run-a', 'sess-null-old', NULL, 'coord-alpha', 'dispatched', '2026-12-18 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-null-old', 'ready', 'input_accepted', '2026-12-18T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-null-old', 'working', '2026-12-18 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-null-old', 'ready', NULL, \(twoDaysAgoMs));

            -- 2) NULL leaseDeadlineAt + fresh (10s old) -> ALLOWED!
            INSERT INTO dispatch_contexts VALUES ('ctx-null-fresh', 'run-b', 'sess-null-fresh', NULL, 'coord-beta', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-null-fresh', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-null-fresh', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-null-fresh', 'ready', NULL, \(tenSecAgoMs));

            -- 3) Symlinked bot dir escaping botsDir -> MUST BE REJECTED!
            INSERT INTO dispatch_contexts VALUES ('ctx-symlink', 'run-g', 'sess-symlink', NULL, 'coord-gamma', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-symlink', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-symlink', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-symlink', 'ready', NULL, \(tenSecAgoMs));
            """
        let asdSQL = """
            INSERT INTO agent_session_records VALUES ('coord-alpha', '{"launchDirectory":"\(alphaDir)"}');
            INSERT INTO agent_session_records VALUES ('coord-beta', '{"launchDirectory":"\(betaDir)"}');
            INSERT INTO agent_session_records VALUES ('coord-gamma', '{"launchDirectory":"\(gammaDir)"}');
            INSERT INTO agent_session_records VALUES ('sess-null-old', '{"lease":{"claimStatus":"live","leaseDeadlineAt":null},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-null-fresh', '{"lease":{"claimStatus":"live","leaseDeadlineAt":null},"lastTurn":{"state":"open"}}');
            INSERT INTO agent_session_records VALUES ('sess-symlink', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(nowMs + 30_000)},"lastTurn":{"state":"open"}}');
            """

        try createFixtureDatabases(in: dataDir, orchSQL: orchSQL, asdSQL: asdSQL)
        let reader = OrcaStructuredWorkerReader(
            orcaDataDir: dataDir,
            botsDir: botsDir,
            coordinatorCacheTTLMs: 5_000
        )

        // First poll: only ctx-null-fresh (beta) survives!
        let p1 = reader.poll(nowWallMs: nowMs)
        #expect(p1.activeWorkers.map(\.dispatchId) == ["ctx-null-fresh"])
        #expect(p1.activeWorkers.first?.botId == "beta")

        // Delete beta's bot.json -> MUST invalidate positive cache IMMEDIATELY on next poll (before 5s TTL)!
        try FileManager.default.removeItem(at: botsDir.appendingPathComponent("beta/bot.json"))
        let p2 = reader.poll(nowWallMs: nowMs + 1000)
        #expect(p2.activeWorkers.isEmpty)

        // Recreate beta's bot.json -> after negative cache TTL (5s), reader rediscovers beta!
        try createBotDir(botsDir: botsDir, slug: "beta", name: "Beta")
        let p3 = reader.poll(nowWallMs: nowMs + 7000)
        #expect(p3.activeWorkers.map(\.dispatchId) == ["ctx-null-fresh"])
    }

    @Test("WAL-mode DB reads online WAL without immutable=1, validates WAL/SHM permissions, and never creates missing sidecars")
    func testWALOnlineReadSidecarValidationAndZeroFileCreation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-worker-wal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("orca-data", isDirectory: true)
        let botsDir = root.appendingPathComponent("bots", isDirectory: true)
        try createBotDir(botsDir: botsDir, slug: "alpha", name: "Alpha")
        let alphaDir = botsDir.appendingPathComponent("alpha").path
        let nowMs: Int64 = 1_800_400_000_000

        try createFixtureDatabases(
            in: dataDir,
            orchSQL: "INSERT INTO runs VALUES ('run-wal', 'coord-wal');",
            asdSQL: "INSERT INTO agent_session_records VALUES ('coord-wal', '{\"launchDirectory\":\"\(alphaDir)\"}');"
        )

        // Keep an active WAL writer open so -wal and -shm exist (mirroring live running Orca)
        let orchURL = dataDir.appendingPathComponent("orchestration.db")
        let asdURL = dataDir.appendingPathComponent("agent-session-domain.db")
        var wOrch: OpaquePointer? = nil
        var wAsd: OpaquePointer? = nil
        #expect(sqlite3_open(orchURL.path, &wOrch) == SQLITE_OK)
        #expect(sqlite3_open(asdURL.path, &wAsd) == SQLITE_OK)
        try execSQL(wOrch!, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try execSQL(wAsd!, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        // Insert active worker strictly into WAL (not checkpointed to main .db!)
        try execSQL(wOrch!, """
            INSERT INTO dispatch_contexts VALUES ('ctx-wal-1', 'run-wal', 'sess-wal-1', NULL, 'coord-wal', 'dispatched', '2026-12-20 12:00:00', NULL);
            INSERT INTO worker_dispatches VALUES ('ctx-wal-1', 'ready', 'input_accepted', '2026-12-20T12:00:00.000Z');
            INSERT INTO worker_presence VALUES ('ctx-wal-1', 'working', '2026-12-20 12:00:00');
            INSERT INTO worker_dock_facts VALUES ('ctx-wal-1', 'ready', NULL, \(nowMs - 1000));
            """)
        try execSQL(wAsd!, """
            INSERT INTO agent_session_records VALUES ('sess-wal-1', '{"lease":{"claimStatus":"live","leaseDeadlineAt":\(nowMs + 30_000)},"lastTurn":{"state":"open"}}');
            """)

        let reader = OrcaStructuredWorkerReader(orcaDataDir: dataDir, botsDir: botsDir)
        let beforeMainBytes = try Data(contentsOf: orchURL)

        // 1) Live online WAL read succeeds and does NOT mutate main .db bytes!
        let pOnline = reader.poll(nowWallMs: nowMs)
        #expect(pOnline.transientReadError == false)
        #expect(pOnline.activeWorkers.map(\.dispatchId) == ["ctx-wal-1"])
        #expect(try Data(contentsOf: orchURL) == beforeMainBytes)

        // 2) Group-writable -wal sidecar is rejected fail-closed!
        let walPath = orchURL.path + "-wal"
        if FileManager.default.fileExists(atPath: walPath) {
            try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: walPath)
            let pBadWal = reader.poll(nowWallMs: nowMs)
            #expect(pBadWal.activeWorkers.isEmpty)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: walPath)
        }

        // Close writers so -wal/-shm are cleaned up (leaving a WAL-header DB with missing -shm!)
        sqlite3_close(wOrch)
        sqlite3_close(wAsd)

        // Verify: WAL-mode DB with missing -shm fails closed AND creates ZERO sidecar files in dataDir!
        let shmPath = orchURL.path + "-shm"
        try? FileManager.default.removeItem(atPath: shmPath)
        try? FileManager.default.removeItem(atPath: walPath)
        #expect(FileManager.default.fileExists(atPath: shmPath) == false)

        let pMissingShm = reader.poll(nowWallMs: nowMs)
        #expect(pMissingShm.activeWorkers.isEmpty)
        #expect(FileManager.default.fileExists(atPath: shmPath) == false)
        #expect(FileManager.default.fileExists(atPath: walPath) == false)
    }

    @Test("resetAll preserves explicit disconnect/uninstall authorization, resyncs paused/disabled polling immediately, and fences pre-reset in-flight backfill")
    func testResetAllPreservesExplicitDisconnectAndResyncsPausedDisabledWithoutBackfill() {
        let baseWall: Int64 = 1_766_200_000_000
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let gate = OrcaStructuredWorkerPollGate(ttlRenewalIntervalMs: 30_000)
        let ctx = SnapshotContext(detectedHarnesses: [.orca])

        let worker = OrcaStructuredWorkerRecord(
            dispatchId: "ctx-reset-1",
            botId: "alpha",
            sessionId: "sess-reset-1",
            occurredAtMs: baseWall
        )

        // 1) Active polling with an in-flight ticket captured BEFORE reset:
        _ = gate.updateEligibility(isStarted: true, enabled: true, paused: false, orcaExplicitlyDisconnected: false)
        let preResetTicket = gate.beginBackgroundPoll()
        #expect(preResetTicket != nil)

        // Stage resetAll while NOT explicitly disconnected:
        _ = store.resetAll(context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == false)
        let resetUpd = gate.resetAndSyncEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(resetUpd.allowed == true)
        #expect(resetUpd.transitionedToAllowed == true)
        #expect(resetUpd.epoch > preResetTicket!.epoch)

        // Stale in-flight poll captured before reset MUST be rejected (zero backfill!)
        let staleResult = OrcaStructuredWorkerPollResult(activeWorkers: [worker], terminalOutcomesByDispatchId: [:])
        #expect(gate.commitBackgroundPoll(capturedEpoch: preResetTicket!.epoch, result: staleResult, nowWallMs: baseWall + 500) == false)
        #expect(gate.shouldApplyOnMainThread(capturedEpoch: preResetTicket!.epoch) == false)

        // Fresh post-reset poll applies immediately (coalesced signature was cleared)
        let freshTicket = gate.beginBackgroundPoll()
        #expect(freshTicket != nil)
        #expect(gate.commitBackgroundPoll(capturedEpoch: freshTicket!.epoch, result: staleResult, nowWallMs: baseWall + 600) == true)
        #expect(gate.shouldApplyOnMainThread(capturedEpoch: freshTicket!.epoch) == true)

        // 2) Paused or disabled -> resetAll restores defaults (enabled=true, paused=false) and immediately re-enables polling!
        _ = gate.updateEligibility(isStarted: true, enabled: true, paused: true, orcaExplicitlyDisconnected: false)
        #expect(gate.pollingAllowed == false)
        let readsBeforePausedReset = gate.readAttempts
        #expect(gate.beginBackgroundPoll() == nil)
        #expect(gate.readAttempts == readsBeforePausedReset)

        _ = store.resetAll(context: ctx)
        let fromPausedReset = gate.resetAndSyncEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(fromPausedReset.allowed == true)
        #expect(fromPausedReset.transitionedToAllowed == true)
        #expect(gate.beginBackgroundPoll() != nil)

        // Disabled -> resetAll also immediately re-enables polling
        _ = gate.updateEligibility(isStarted: true, enabled: false, paused: false, orcaExplicitlyDisconnected: false)
        #expect(gate.pollingAllowed == false)
        _ = store.resetAll(context: ctx)
        let fromDisabledReset = gate.resetAndSyncEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(fromDisabledReset.allowed == true)
        #expect(fromDisabledReset.transitionedToAllowed == true)

        // 3) Explicitly disconnected (`userDisconnected`) -> resetAll MUST NOT bypass disconnect authorization!
        _ = store.disconnect(harness: .orca, clearSessions: true, reason: .userDisconnected, context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)

        _ = store.resetAll(context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)
        let afterDiscReset = gate.resetAndSyncEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(afterDiscReset.allowed == false)
        let readsAfterDiscReset = gate.readAttempts
        for _ in 0..<5 {
            #expect(gate.beginBackgroundPoll() == nil)
        }
        #expect(gate.readAttempts == readsAfterDiscReset)
        let rejectedAfterDiscReset = store.reconcileStructuredOrcaWorkers(activeWorkers: [worker], context: ctx)
        #expect(rejectedAfterDiscReset.snapshot.totalActiveSessions == 0)

        // 4) Explicitly uninstalled (`hookUninstalled`) -> resetAll MUST NOT bypass uninstall authorization!
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-pre-uninst", hookWrittenAtMs: baseWall + 1000)
        #expect(store.isOrcaExplicitlyDisconnected == false)
        _ = store.disconnect(harness: .orca, clearSessions: true, reason: .hookUninstalled, context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)

        _ = store.resetAll(context: ctx)
        #expect(store.isOrcaExplicitlyDisconnected == true)
        let afterUninstReset = gate.resetAndSyncEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(afterUninstReset.allowed == false)
        let rejectedAfterUninstReset = store.reconcileStructuredOrcaWorkers(activeWorkers: [worker], context: ctx)
        #expect(rejectedAfterUninstReset.snapshot.totalActiveSessions == 0)

        // 5) Only an explicit reconnect (`beginPendingHandshake`) clears explicit disconnect and restores polling!
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-reconnected", hookWrittenAtMs: baseWall + 2000)
        #expect(store.isOrcaExplicitlyDisconnected == false)
        let reconnectUpd = gate.updateEligibility(
            isStarted: true,
            enabled: true,
            paused: false,
            orcaExplicitlyDisconnected: store.isOrcaExplicitlyDisconnected
        )
        #expect(reconnectUpd.allowed == true)
        let recovered = store.reconcileStructuredOrcaWorkers(activeWorkers: [worker], context: ctx)
        #expect(recovered.snapshot.totalActiveSessions == 1)
    }
}
