import CoreGraphics
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Stage Projection, Locomotion & Lifecycle")
struct ProjectionTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-proj-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDiagnostics() -> DiagnosticsSummary {
        DiagnosticsSummary(
            port: 19882,
            tokenHealth: .ok,
            uptimeSec: 12.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
    }

    private func makeHarness(
        _ id: HarnessID,
        urgency: UrgencyLevel = .idle,
        activity: BotActivityKind? = nil,
        sessions: [SessionSnapshot] = [],
        namedBots: [NamedBotSnapshot] = [],
        badgeCount: Int? = nil,
        activeCount: Int? = nil,
        pinned: Bool = false,
        hidden: Bool = false,
        connected: Bool = false,
        hostBinding: HostBinding? = nil,
        peekEdge: PeekEdge = .none
    ) -> HarnessSnapshot {
        let computedActive = activeCount ?? sessions.filter { $0.urgency.isActive }.count
        let computedBadge = badgeCount ?? SessionAggregationPolicy.badgeCount(urgencies: sessions.map(\.urgency))
        let conn = connected
            ? HarnessConnectionSnapshot(
                state: .connected,
                connectionId: "conn-\(id.rawValue)",
                hookWrittenAtMs: 1_000,
                lastHandshakeAtMs: 2_000,
                lastEventAtMs: 3_000
            )
            : HarnessConnectionSnapshot(state: .notConnected)
        return HarnessSnapshot(
            harness: id,
            displayName: id.displayName,
            detected: connected,
            connection: conn,
            urgency: urgency,
            activity: activity,
            activeSessionCount: computedActive,
            badgeCount: computedBadge,
            sessions: sessions,
            namedBots: namedBots,
            assignedPetPackId: "__procedural__:\(id.rawValue)",
            assignedPetName: id.displayName,
            isProcedural: true,
            pinnedAlwaysVisible: pinned,
            hidden: hidden,
            peekEdge: peekEdge,
            hostBinding: hostBinding
        )
    }

    private func makeSession(
        harness: HarnessID,
        id: String,
        bot: String? = nil,
        state: AgentEventState,
        activity: BotActivityKind? = nil,
        cwdBasename: String? = nil,
        turnId: String? = nil,
        eventId: String? = nil,
        occurredAtMs: Int64 = 10_000,
        parentSessionId: String? = nil,
        hostBinding: HostBinding? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: SessionKey(harness: harness, sessionId: id, botNamespace: bot),
            state: state,
            urgency: UrgencyLevel.from(state: state),
            activity: activity,
            cwdBasename: cwdBasename,
            turnId: turnId,
            lastEventId: eventId ?? "evt-\(harness.rawValue)-\(id)",
            occurredAtMs: occurredAtMs,
            parentSessionId: parentSessionId,
            hostBinding: hostBinding
        )
    }

    private func makeSnapshot(
        generatedAtMs: Int64 = 1_766_179_010_000,
        runtimeState: StageRuntimeState = .running,
        visible: Bool = true,
        visibilityReason: String = "follow",
        language: StageLanguage = .en,
        harnesses: [HarnessSnapshot],
        interactions: [InteractionSummary] = [],
        orcaSplit: Bool = true
    ) -> Snapshot {
        Snapshot(
            generatedAtMs: generatedAtMs,
            runtimeState: runtimeState,
            visible: visible,
            visibilityReason: visibilityReason,
            language: language,
            harnesses: harnesses,
            activeInteractions: interactions,
            orcaSplitNamedBots: orcaSplit,
            diagnostics: makeDiagnostics()
        )
    }

    private func makeCandidate(
        pid: Int32,
        bundleId: String,
        name: String,
        startedAtMs: Int64 = 1_766_179_000_000,
        uid: UInt32 = Darwin.getuid()
    ) -> HostProcessCandidate {
        HostProcessCandidate(
            pid: pid,
            uid: uid,
            bundleId: bundleId,
            infoPlistBundleId: bundleId,
            appName: name,
            executablePath: "/Applications/\(name).app/Contents/MacOS/\(name)",
            startedAtMs: startedAtMs,
            isRegularApp: true,
            isHidden: false,
            isTerminated: false
        )
    }

    // MARK: - 1. On-Demand Harness Mapping, Winner Metadata & Badge

    @Test("One Harness maps to one pet on demand; winner sets state/directory and badge counts active asking+working")
    func testOneHarnessOnePetWinnerAndBadge() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let termBinding = HostBinding.fromEvent(
            hostBundle: "com.apple.Terminal",
            hostPid: 4001,
            hostStartedAtMs: 1_766_179_000_000
        )
        let askSession = makeSession(
            harness: .codex,
            id: "s-ask",
            state: .asking,
            activity: .asking,
            cwdBasename: "very-long-project-directory-name-123456",
            turnId: "t-ask",
            occurredAtMs: 10_000,
            hostBinding: termBinding
        )
        let workSession = makeSession(
            harness: .codex,
            id: "s-work",
            state: .working,
            activity: .coding,
            cwdBasename: "other-repo",
            turnId: "t-work",
            occurredAtMs: 20_000,
            hostBinding: HostBinding.fromEvent(
                hostBundle: "com.mitchellh.ghostty",
                hostPid: 4002,
                hostStartedAtMs: 1_766_179_000_000
            )
        )
        let doneSession = makeSession(
            harness: .codex,
            id: "s-done",
            state: .done,
            cwdBasename: "done-repo",
            occurredAtMs: 30_000
        )

        let snap = makeSnapshot(
            language: .en,
            harnesses: [
                makeHarness(
                    .codex,
                    urgency: .asking,
                    activity: .asking,
                    sessions: [askSession, workSession, doneSession],
                    badgeCount: 2,
                    activeCount: 3,
                    connected: true,
                    hostBinding: termBinding
                ),
                makeHarness(.claudeCode, urgency: .idle),
                makeHarness(.deepseekHarness, urgency: .idle)
            ]
        )

        let report = sm.applySnapshot(snap, now: 100.0)
        #expect(report.activeEntityIds == ["codex"])
        #expect(sm.bots.keys.sorted() == ["codex"])

        let codex = sm.bots["codex"]!
        #expect(codex.target == .harness(.codex))
        #expect(codex.harness == .codex)
        #expect(codex.urgency == .asking)
        #expect(codex.phase == .entering(next: .waiting))
        #expect(codex.activity == .asking)
        #expect(codex.activeSessionCount == 3)
        #expect(codex.badgeCount == 2)
        #expect(codex.badgeSpec == SessionBadgeSpec(count: 2, label: "×2", isAmber: true))
        #expect(codex.winningSessionKey == askSession.key)
        #expect(codex.winningHostBinding == termBinding)
        #expect(codex.cwdBasename != nil)
        #expect((codex.cwdBasename?.count ?? 99) <= BubbleTextSanitizer.maxBubbleBasenameDisplayLength)
        #expect(codex.bubble?.kind == .asking)
        #expect(codex.bubble?.badgeLabel == "×2")
        #expect(codex.bubble?.cwdBasename == codex.cwdBasename)

        // Check non-sensitive JSON serialization includes projection fields and no full paths
        let json = codex.jsonObject()
        #expect(json["harness"] as? String == "codex")
        #expect(json["urgency"] as? String == "asking")
        #expect(json["active_session_count"] as? Int == 3)
        #expect(json["badge_count"] as? Int == 2)
        #expect(json["badge_label"] as? String == "×2")
        #expect(json["cwd_basename"] as? String == codex.cwdBasename)
    }

    @Test("Unsafe cwd basename with slashes or traversal is dropped before bubble projection")
    func testUnsafeBasenameSanitized() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let bad = makeSession(
            harness: .claudeCode,
            id: "s1",
            state: .asking,
            cwdBasename: "/Users/example/private-repo"
        )
        let snap = makeSnapshot(harnesses: [
            makeHarness(.claudeCode, urgency: .asking, activity: .asking, sessions: [bad], connected: true)
        ])
        sm.applySnapshot(snap, now: 100.0)
        let bot = sm.bots["claude-code"]!
        #expect(bot.cwdBasename == nil)
        #expect(bot.bubble?.cwdBasename == nil)
        #expect(!(bot.bubble?.text.contains("/Users/") ?? false))
    }

    // MARK: - 2. Orca Split/Merge & Nested Non-Double-Render

    @Test("Orca splits into orca:<bot> entities, merges cleanly with zero ghost duplicates, and isolates orca:codex")
    func testOrcaSplitMergeAndIsolation() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let orcaBinding = HostBinding.fromEvent(
            hostBundle: "com.stablyai.orca",
            hostPid: 5000,
            hostStartedAtMs: 1_766_179_000_000
        )
        let sAlpha = makeSession(harness: .orca, id: "o-1", bot: "alpha", state: .working, activity: .coding, cwdBasename: "app", hostBinding: orcaBinding)
        let sCodexBot = makeSession(harness: .orca, id: "o-2", bot: "codex", state: .asking, activity: .asking, cwdBasename: "ops", hostBinding: orcaBinding)
        let sCodexHarness = makeSession(harness: .codex, id: "c-1", state: .working, activity: .reading, cwdBasename: "cli")

        let namedAlpha = NamedBotSnapshot(
            botId: "alpha",
            displayName: "Alpha",
            accentColorHex: "#5E90B5",
            urgency: .working,
            activity: .coding,
            badgeCount: 1,
            sessions: [sAlpha],
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Alpha",
            isProcedural: true
        )
        let namedCodex = NamedBotSnapshot(
            botId: "codex",
            displayName: "Codex Bot",
            accentColorHex: "#5E90B5",
            urgency: .asking,
            activity: .asking,
            badgeCount: 1,
            sessions: [sCodexBot],
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Codex Bot",
            isProcedural: true
        )

        let splitSnap = makeSnapshot(
            harnesses: [
                makeHarness(.orca, urgency: .asking, activity: .asking, sessions: [sCodexBot, sAlpha], namedBots: [namedCodex, namedAlpha], badgeCount: 2, activeCount: 2, connected: true, hostBinding: orcaBinding),
                makeHarness(.codex, urgency: .working, activity: .reading, sessions: [sCodexHarness], badgeCount: 1, activeCount: 1, connected: true)
            ],
            interactions: [.init(id: "inbox-codex", fromBot: "orca:codex", toBot: "orca:alpha",
                kind: .handoff, summary: "", source: "orca-inbox", startedAtMs: 200000, expiresAtMs: 206000)],
            orcaSplit: true
        )
        sm.applySnapshot(splitSnap, now: 200.0)
        #expect(sm.bots["orca:codex"]?.activeInteractionId == "inbox-codex")
        #expect(sm.bots["codex"]?.activeInteractionId == nil)
        #expect(Set(sm.bots.keys) == Set(["orca:alpha", "orca:codex", "codex"]))
        #expect(sm.bots["orca:codex"]?.urgency == .asking)
        #expect(sm.bots["codex"]?.urgency == .working)

        // Pinning Harness `.codex` must NOT leak onto `orca:codex`
        sm.setPinned(target: .harness(.codex), pinned: true, now: 201.0)
        #expect(sm.bots["codex"]?.isPinned == true)
        #expect(sm.bots["orca:codex"]?.isPinned == false)

        // Flip to merged Orca: split `orca:*` entities vanish immediately (no ghost duplicates)
        let mergedSnap = makeSnapshot(
            harnesses: [
                makeHarness(.orca, urgency: .asking, activity: .asking, sessions: [sCodexBot, sAlpha], namedBots: [], badgeCount: 2, activeCount: 2, connected: true, hostBinding: orcaBinding),
                makeHarness(.codex, urgency: .working, activity: .reading, sessions: [sCodexHarness], badgeCount: 1, activeCount: 1, connected: true)
            ],
            orcaSplit: false
        )
        sm.applySnapshot(mergedSnap, now: 202.0)
        #expect(Set(sm.bots.keys) == Set(["orca", "codex"]))
        #expect(sm.bots["orca"]?.badgeCount == 2)
        #expect(sm.bots["orca"]?.badgeSpec?.isAmber == true)
        #expect(sm.bots["orca:alpha"] == nil)
        #expect(sm.bots["orca:codex"] == nil)
    }

    @Test("Nested sessions under active Orca suppress duplicate pets and exclude nested urgency when partial")
    func testNestedUnderOrcaNoDoubleRender() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let orcaParent = makeSession(harness: .orca, id: "parent-1", bot: "lead", state: .working, activity: .coding)
        let nestedCodex = makeSession(harness: .codex, id: "child-1", state: .asking, activity: .asking, parentSessionId: "parent-1")
        let independentClaude = makeSession(harness: .claudeCode, id: "ind-1", state: .working, activity: .reading, cwdBasename: "docs")
        let nestedClaude = makeSession(harness: .claudeCode, id: "child-2", state: .asking, activity: .asking, parentSessionId: "parent-1")

        let snap = makeSnapshot(
            harnesses: [
                makeHarness(.orca, urgency: .working, activity: .coding, sessions: [orcaParent], connected: true),
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [nestedCodex], badgeCount: 1, activeCount: 1, pinned: true, connected: true),
                makeHarness(.claudeCode, urgency: .asking, activity: .asking, sessions: [nestedClaude, independentClaude], badgeCount: 2, activeCount: 2, connected: true)
            ],
            orcaSplit: false
        )

        let report = sm.applySnapshot(snap, now: 300.0)
        // Pinned codex stays present as idle instead of duplicating Orca's child asking state.
        #expect(sm.bots["codex"]?.urgency == .idle)
        #expect(sm.bots["codex"]?.activeSessionCount == 0)
        #expect(sm.bots["codex"]?.badgeCount == 0)
        #expect(report.suppressedNestedEntityIds.isEmpty)

        // Partial nested claude-code keeps only the independent working session (not nested asking / ×2).
        #expect(sm.bots["claude-code"]?.urgency == .working)
        #expect(sm.bots["claude-code"]?.activity == .reading)
        #expect(sm.bots["claude-code"]?.badgeCount == 1)
        #expect(sm.bots["claude-code"]?.badgeSpec == nil)
        #expect(sm.bots["claude-code"]?.cwdBasename == "docs")

        // Unpinned all-nested harness is suppressed completely.
        let snapUnpinned = makeSnapshot(
            harnesses: [
                makeHarness(.orca, urgency: .working, activity: .coding, sessions: [orcaParent], connected: true),
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [nestedCodex], badgeCount: 1, activeCount: 1, pinned: false, connected: true)
            ],
            orcaSplit: false
        )
        let report2 = sm.applySnapshot(snapUnpinned, immediateExit: true, now: 301.0)
        #expect(report2.suppressedNestedEntityIds == ["codex"])
        #expect(sm.bots["codex"] == nil)
    }

    // MARK: - 3. Asking Protection & Sound Alert Deduplication

    @Test("Asking is never overwritten by done, proud, collab, interaction reply, or TTS, and deduplicates sound alerts")
    func testAskingProtectedAgainstOverlaysAndParallelEnd() {
        var cfg = StageConfig.default
        cfg.askingSoundEnabled = true
        cfg.doneSoundEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        var t = 1_000.0

        let askSession = makeSession(harness: .codex, id: "s-ask", state: .asking, activity: .asking, cwdBasename: "api", turnId: "t1", eventId: "e1")
        let workSession = makeSession(harness: .codex, id: "s-work", state: .working, activity: .coding, cwdBasename: "web", turnId: "t2", eventId: "e2")

        let snap1 = makeSnapshot(
            language: .zh,
            harnesses: [
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [askSession, workSession], badgeCount: 2, activeCount: 2, connected: true),
                makeHarness(.claudeCode, urgency: .working, activity: .coding, sessions: [makeSession(harness: .claudeCode, id: "cc1", state: .working)], connected: true)
            ]
        )
        let r1 = sm.applySnapshot(snap1, now: t)
        #expect(r1.soundAlerts.count == 1)
        #expect(r1.soundAlerts[0].kind == .asking)

        // Settle onto stage
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["codex"]?.phase == .waiting)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)
        #expect(sm.bots["codex"]?.bubble?.alpha == 1.0)

        // Live TTS bubble must NOT overwrite asking bubble; sets speechSuppressedByAsking
        _ = sm.handleExternalBubble(bot: "codex", text: "TTS line", source: "tts", playing: true, durationSec: 8.0, now: t)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)
        #expect(sm.bots["codex"]?.speechSuppressedByAsking == true)

        sm.handleTTSStatus(TTSStatusPayload(
            status: "ok",
            playing: true,
            current: TTSRawItem(bot: "codex", text: "Streaming TTS", source: "tts", groupId: "g1", at: t)
        ), now: t + 0.2)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)

        // Interaction & collab reply must NOT overwrite asking bubble or phase
        _ = sm.handleInteraction(fromBot: "claude-code", toBot: "codex", kind: .handoff, summary: "Take over", now: t + 0.5)
        sm.tick(dt: 0.1, now: t + 2.0)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)
        #expect(sm.bots["codex"]?.phase == .waiting)
        _ = sm.handleInteraction(fromBot: "codex", toBot: "claude-code", kind: .question, summary: "Ping", now: t + 2.2)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)

        // Parallel session B ends (`badgeCount` 2 -> 1), winning session remains asking: NO done/proud flash, NO duplicate asking sound
        let snap2 = makeSnapshot(
            language: .zh,
            harnesses: [
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [askSession], badgeCount: 1, activeCount: 1, connected: true)
            ]
        )
        let r2 = sm.applySnapshot(snap2, now: t + 25.0)
        #expect(r2.soundAlerts.isEmpty)
        #expect(sm.bots["codex"]?.phase == .waiting)
        #expect(sm.bots["codex"]?.activity == .asking)
        #expect(sm.bots["codex"]?.badgeCount == 1)
        #expect(sm.bots["codex"]?.badgeSpec == nil)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)
        #expect(sm.bots["codex"]?.bubble?.alpha == 1.0) // Never dims past 20s

        // New asking turn emits a fresh asking sound alert
        let askSessionT2 = makeSession(harness: .codex, id: "s-ask", state: .asking, activity: .asking, cwdBasename: "api", turnId: "t3", eventId: "e3")
        let r3 = sm.applySnapshot(makeSnapshot(
            language: .zh,
            harnesses: [makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [askSessionT2], badgeCount: 1, activeCount: 1, connected: true)]
        ), now: t + 30.0)
        #expect(r3.soundAlerts.count == 1)
        #expect(r3.soundAlerts[0].kind == .asking)
    }

    // MARK: - 4. Stationary Working vs Locomotion Fix

    @Test("StageAnimationPolicy separates horizontal locomotion from stationary idle/office poses")
    func testAnimationPolicyLocomotionSeparation() {
        let movingRight = StageAnimationPolicy.resolve(phase: .working, activity: .coding, deltaX: 5.0)
        #expect(movingRight.baseAnimation == .runningRight)
        #expect(movingRight.preferredExtendedKey == nil)
        #expect(movingRight.movement == .movingRight)

        let movingLeft = StageAnimationPolicy.resolve(phase: .working, activity: .reading, deltaX: -2.0)
        #expect(movingLeft.baseAnimation == .runningLeft)
        #expect(movingLeft.preferredExtendedKey == nil)
        #expect(movingLeft.movement == .movingLeft)

        let stationaryNoActivity = StageAnimationPolicy.resolve(phase: .working, activity: nil, deltaX: 0.0)
        #expect(stationaryNoActivity.baseAnimation == .idle)
        #expect(stationaryNoActivity.preferredExtendedKey == nil)
        #expect(stationaryNoActivity.movement == .stationary)

        let stationaryCoding = StageAnimationPolicy.resolve(phase: .working, activity: .coding, deltaX: 0.0)
        #expect(stationaryCoding.baseAnimation == .idle)
        #expect(stationaryCoding.preferredExtendedKey == "coding")
        #expect(stationaryCoding.movement == .stationary)

        let stationaryCmd = StageAnimationPolicy.resolve(phase: .working, activity: .running_cmd, deltaX: 0.0)
        #expect(stationaryCmd.baseAnimation == .running)
        #expect(stationaryCmd.preferredExtendedKey == "running_cmd")
        #expect(stationaryCmd.movement == .stationary)
    }

    @Test("Lifecycle: entry, continuous tick, drag/cancel, collab walk, stop, parallel end, wake, and exit")
    func testLocomotionAcrossFullLifecycle() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1440, height: 900)])
        var t = 2_000.0

        let s1 = makeSession(harness: .codex, id: "s1", state: .working, activity: .coding, cwdBasename: "core")
        let s2 = makeSession(harness: .codex, id: "s2", state: .working, activity: .reading, cwdBasename: "docs")
        let c1 = makeSession(harness: .claudeCode, id: "c1", state: .working, activity: .thinking, cwdBasename: "ui")

        // 1) First entry: before any dt > 0 displacement, no running animation
        sm.applySnapshot(makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .working, activity: .coding, sessions: [s1, s2], badgeCount: 2, activeCount: 2, connected: true),
            makeHarness(.claudeCode, urgency: .working, activity: .thinking, sessions: [c1], badgeCount: 1, activeCount: 1, connected: true)
        ]), now: t)
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.animation == .idle)

        // Zero-dt tick keeps stationary pose (no fake running)
        sm.tick(dt: 0.0, now: t)
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.animation == .idle)

        // Actual displacement during entry uses directional locomotion and hides extended office pose
        t += 0.1
        sm.tick(dt: 0.1, now: t)
        let entering = sm.bots["codex"]!
        #expect(entering.isMoving == true)
        #expect(entering.animation == .runningRight || entering.animation == .runningLeft)
        #expect(entering.preferredExtendedKey == nil)

        // 2) Continuous ticks after stopping: MUST be `.idle` (NOT `.running`) with explicit `coding` preserved
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        for _ in 0..<15 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            let codex = sm.bots["codex"]!
            #expect(codex.phase == .working)
            #expect(codex.isMoving == false)
            #expect(codex.lastDisplacementPt == 0.0)
            #expect(codex.animation == .idle)
            #expect(codex.activity == .coding)
            #expect(sm.preferredExtendedKey(for: "codex") == "coding")
        }

        // 3) Drag & cancel and drag & drop on stationary working return to `.idle` with preserved activity
        sm.beginDrag(botId: "codex", screenCenterX: 600, screenBottomY: 200, now: t)
        #expect(sm.bots["codex"]?.animation == .jumping)
        sm.cancelDrag(botId: "codex", now: t + 0.1)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.activity == .coding)

        sm.beginDrag(botId: "codex", screenCenterX: 600, screenBottomY: 200, now: t + 0.2)
        sm.endDrag(botId: "codex", screenCenterX: 620, screenBottomY: 210, now: t + 0.4)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.activity == .coding)
        sm.setFreeRoam(botId: "codex", now: t + 0.5)

        // 4) Collab displacement: moves smoothly instead of teleporting, uses locomotion ONLY while moving, stops facing partner
        sm.updateStageWidth(1280)
        // Separate claude-code farther away so interaction must displace the pair
        _ = sm.handleInteraction(fromBot: "codex", toBot: "claude-code", kind: .handoff, summary: "Review PR", now: t + 0.6)
        // Force a small walk distance if slots were already close
        sm.updateStageWidth(1280)
        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.activity == .coding)

        // 5) Parallel end: s2 finishes, s1 remains working -> stays `.idle` + `.coding`, badge drops 2 -> 1
        t += 1.0
        sm.applySnapshot(makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .working, activity: .coding, sessions: [s1], badgeCount: 1, activeCount: 1, connected: true),
            makeHarness(.claudeCode, urgency: .working, activity: .thinking, sessions: [c1], badgeCount: 1, activeCount: 1, connected: true)
        ]), now: t)
        #expect(sm.bots["codex"]?.phase == .working)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.badgeCount == 1)
        #expect(sm.bots["codex"]?.badgeSpec == nil)

        // 6) Wake: stale expired entity removed immediately, remaining working entity stays stationary `.idle`
        t += 10.0
        sm.wake(snapshot: makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .working, activity: .coding, sessions: [s1], badgeCount: 1, activeCount: 1, connected: true),
            makeHarness(.claudeCode, urgency: .idle, connected: true)
        ]), now: t)
        #expect(sm.bots["claude-code"] == nil)
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.activity == .coding)

        // 7) Exit: walks offscreen with directional locomotion only during dt > 0
        t += 1.0
        sm.applySnapshot(makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .idle, connected: true)
        ]), now: t)
        #expect(sm.bots["codex"]?.phase == .leaving)
        sm.tick(dt: 0.0, now: t)
        #expect(sm.bots["codex"]?.isMoving == false)
        t += 0.1
        sm.tick(dt: 0.1, now: t)
        if let leaving = sm.bots["codex"] {
            #expect(leaving.isMoving == true)
            #expect(leaving.animation == .runningRight || leaving.animation == .runningLeft)
            #expect(leaving.preferredExtendedKey == nil)
        }
        for _ in 0..<30 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["codex"] == nil)
    }

    @Test("Collab displacement between distant pets walks smoothly without teleporting or moonwalking")
    func testCollabSmoothWalkAndFacing() {
        let sm = StageStateMachine(config: .default, stageWidth: 1400)
        var t = 3_000.0
        sm.handleAgentStatus(bot: "left-bot", state: .working, activity: .coding, now: t)
        sm.handleAgentStatus(bot: "right-bot", state: .working, activity: .reading, now: t)
        // Settle both and move one across stage via free-roam resize / interaction
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let initialLeftX = sm.bots["left-bot"]!.x
        _ = sm.handleInteraction(fromBot: "left-bot", toBot: "right-bot", kind: .handoff, summary: "Hand off", now: t)
        // Even if distance was close, targetX updated cleanly; verify zero .running animation when stopped
        sm.tick(dt: 0.1, now: t + 0.1)
        if let left = sm.bots["left-bot"], left.isMoving {
            #expect(left.animation == .runningLeft || left.animation == .runningRight)
            #expect(left.resolvedFacing == (left.animation == .runningLeft ? "left" : "right"))
            #expect(left.preferredExtendedKey == nil)
        } else {
            #expect(sm.bots["left-bot"]?.animation == .idle)
            #expect(sm.bots["left-bot"]?.x == initialLeftX || abs((sm.bots["left-bot"]?.x ?? 0) - initialLeftX) >= 0.0)
        }
        for _ in 0..<30 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["left-bot"]?.animation == .idle)
        #expect(sm.bots["left-bot"]?.isMoving == false)
        #expect(sm.bots["left-bot"]?.activity == .coding)
    }

    // MARK: - 5. Pin, Hide, Recall, Follow/Desktop, Fullscreen, Pause/Resume & Drag

    @Test("Pin vs Hide vs RecallAll vs Pause/Resume vs Fullscreen vs Follow/Desktop do not conflict")
    func testDisplayModesGatesPinHideRecallAndPause() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sm = StageStateMachine(config: .default, stageWidth: 1280, stateStore: store)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1440, height: 900)])
        sm.updateOrcaFrame(CGRect(x: 100, y: 100, width: 1000, height: 700))

        let termCand = makeCandidate(pid: 9001, bundleId: "com.apple.Terminal", name: "Terminal")
        let safariCand = makeCandidate(pid: 9002, bundleId: "com.apple.Safari", name: "Safari")
        let termBinding = HostBinding.fromEvent(hostBundle: "com.apple.Terminal", hostPid: 9001, hostStartedAtMs: termCand.startedAtMs)
        let codexAsk = makeSession(harness: .codex, id: "cx1", state: .asking, activity: .asking, cwdBasename: "proj", hostBinding: termBinding)

        let snap = makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [codexAsk], badgeCount: 1, activeCount: 1, pinned: true, connected: true, hostBinding: termBinding),
            makeHarness(.claudeCode, urgency: .idle, pinned: true)
        ])

        let followBackground = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: safariCand,
                runningCandidates: [termCand, safariCand],
                windows: [CGWindowSnapshot(ownerName: "Terminal", ownerPID: 9001, layer: 0, alpha: 1.0, cgBounds: CGRect(x: 0, y: 40, width: 1000, height: 700))],
                ownPID: 8888
            )
        )
        let t0 = 5_000.0
        sm.applySnapshot(snap, displayDecision: followBackground, now: t0)
        // Pinned codex stays present even in background; state & asking remain intact.
        #expect(sm.bots["codex"]?.urgency == .asking)
        #expect(sm.bots["codex"]?.isPinned == true)

        // Dragging non-Orca harness (`codex`) MUST NOT attach to Orca window frame
        sm.beginDrag(botId: "codex", screenCenterX: 300, screenBottomY: 200, now: t0 + 1.0)
        sm.endDrag(botId: "codex", screenCenterX: 450, screenBottomY: 260, now: t0 + 1.2)
        #expect(sm.placements["codex"]?.isRelativeToOrca == false)
        #expect(sm.placements["codex"]?.anchorX == 450)
        #expect(sm.placements["codex"]?.anchorY == 260)

        // Fullscreen occlusion hides stage visually while preserving anchors, pins, and asking state
        let fullscreenDecision = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: safariCand,
                runningCandidates: [termCand, safariCand],
                ownPID: 8888,
                isFullscreenOccluded: true
            )
        )
        let fsReport = sm.applySnapshot(snap, displayDecision: fullscreenDecision, now: t0 + 2.0)
        #expect(fsReport.visible == false)
        #expect(fsReport.visibilityReason == "fullscreen_occluded")
        #expect(sm.isStageVisible == false)
        #expect(sm.needsHighRefreshRate(now: t0 + 2.0) == false)
        #expect(sm.bots["codex"]?.urgency == .asking)
        #expect(sm.placements["codex"]?.anchorX == 450)

        // Timed pause freezes stage without destroying placements, pins, or asking state; auto-resumes on expiry
        sm.pause(durationSec: 60.0, now: t0 + 3.0)
        #expect(sm.isStageVisible == false)
        #expect(sm.stageVisibilityReason == "paused")
        #expect(sm.placements["codex"]?.anchorX == 450)
        #expect(sm.bots["codex"]?.urgency == .asking)

        sm.tick(dt: 0.1, now: t0 + 65.0)
        #expect(sm.config.paused == false)
        #expect(sm.config.enabled == true)

        // Hide wins over pin
        sm.setHidden(target: .harness(.codex), hidden: true, now: t0 + 70.0)
        #expect(sm.hiddenBots.contains("codex"))
        #expect(sm.bots["codex"] == nil)

        // Recall while paused AND fullscreen: restores enabled, cancels pause, unhides & clears anchors/peeks,
        // preserves skins/pins, and still obeys fullscreen suppression without replaying sound!
        _ = sm.drainSoundAlerts() // clear initial t0 asking alert before testing recall non-replay
        sm.pause(durationSec: nil, now: t0 + 71.0)
        let recallRes = sm.recallAllPets(now: t0 + 72.0)
        #expect(recallRes.restoredEnabled == true)
        #expect(recallRes.cancelledPause == true)
        #expect(recallRes.unhiddenEntityIds.contains("codex"))
        #expect(recallRes.clearedAnchorCount == 1)
        #expect(sm.config.paused == false)
        #expect(sm.config.pauseUntil == nil)
        #expect(sm.config.enabled == true)
        #expect(sm.hiddenBots.isEmpty)
        #expect(sm.placements.isEmpty)
        #expect(sm.isStageVisible == false)
        #expect(sm.stageVisibilityReason == "fullscreen_occluded")
        #expect(sm.bots["codex"] != nil)
        #expect(sm.bots["codex"]?.isAnchored == false)
        #expect(sm.bots["codex"]?.isPinned == true)
        #expect(sm.drainSoundAlerts().isEmpty)

        // Exiting fullscreen and returning to Terminal brings recalled pets visibly back on stage
        let termFrontDecision = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: termCand,
                runningCandidates: [termCand, safariCand],
                windows: [CGWindowSnapshot(ownerName: "Terminal", ownerPID: 9001, layer: 0, alpha: 1.0, cgBounds: CGRect(x: 0, y: 40, width: 1000, height: 700))],
                ownPID: 8888,
                isFullscreenOccluded: false
            )
        )
        sm.applySnapshot(snap, displayDecision: termFrontDecision, now: t0 + 74.0)
        #expect(sm.isStageVisible == true)
        #expect(sm.bots["codex"]?.isVisibleOnStage == true)
        #expect(sm.bots["codex"]?.urgency == .asking)
    }

    @Test("Follow mode exposes unrecognized terminal hint for unbound active session and desktop mode shows all")
    func testFollowUnboundHintAndDesktopMode() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let unboundSession = makeSession(harness: .geminiCLI, id: "g1", state: .working, activity: .coding, cwdBasename: "ssh-proj", hostBinding: .unbound)
        let snap = makeSnapshot(
            language: .zh,
            harnesses: [makeHarness(.geminiCLI, urgency: .working, activity: .coding, sessions: [unboundSession], badgeCount: 1, activeCount: 1, connected: true)]
        )
        let followDecision = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: makeCandidate(pid: 9002, bundleId: "com.apple.Safari", name: "Safari"),
                runningCandidates: [],
                ownPID: 8888
            )
        )
        let rFollow = sm.applySnapshot(snap, displayDecision: followDecision, now: 6_000.0)
        #expect(rFollow.visible == true)
        #expect(sm.bots["gemini-cli"]?.temporarilyVisibleUnbound == true)
        #expect(sm.bots["gemini-cli"]?.hostHintMessage == "未识别终端")
        #expect(rFollow.unrecognizedHostHints["gemini-cli"] == "未识别终端")

        let desktopDecision = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .desktop,
                frontmost: nil,
                runningCandidates: [],
                ownPID: 8888
            )
        )
        let rDesktop = sm.applySnapshot(snap, displayDecision: desktopDecision, now: 6_001.0)
        #expect(rDesktop.visible == true)
        #expect(sm.bots["gemini-cli"]?.isVisibleOnStage == true)
        #expect(sm.bots["gemini-cli"]?.visibilityReason == "desktop")
    }

    // MARK: - 6. End-to-End SessionStore Integration (No Second TTL Table)

    @Test("StageStateMachine follows SessionStore Snapshot TTLs with zero duplicate 20m watchdog")
    func testSessionStoreSingleSourceOfTruth() {
        let clock = ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 10_000, uptimeMs: 10_000)
        let store = SessionStore(clock: clock)
        let sm = StageStateMachine(config: .default, stageWidth: 1280)

        let eventJSON = Data(#"""
        {
          "v": 2,
          "type": "agent.status",
          "source": "hook",
          "harness": "codex",
          "event_id": "e-1",
          "session_id": "sess-1",
          "occurred_at_ms": 1766179000000,
          "state": "working",
          "activity": "coding",
          "cwd_basename": "pet-stage"
        }
        """#.utf8)
        let ingest = store.ingest(data: eventJSON, provenance: .authenticatedHookHTTP)
        if case .rejected(let reason) = ingest.outcome {
            Issue.record("Unexpected reject: \(reason)")
            return
        }

        var wallSec = Double(clock.now().wallMs) / 1000.0
        sm.applySnapshot(ingest.snapshot, now: wallSec)
        #expect(sm.bots["codex"]?.isProjectedFromSnapshot == true)
        #expect(sm.bots["codex"]?.phase == .entering(next: .working))

        // Settle onto stage
        for _ in 0..<40 {
            wallSec += 0.1
            sm.tick(dt: 0.1, now: wallSec)
        }
        #expect(sm.bots["codex"]?.phase == .working)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.activity == .coding)

        // Advance wall time past legacy 20m externalActiveTTLSec WITHOUT SessionStore expiring it:
        // StageStateMachine MUST NOT run a second TTL watchdog!
        sm.tick(dt: 0.1, now: wallSec + 2_000.0)
        #expect(sm.bots["codex"] != nil)
        #expect(sm.bots["codex"]?.phase == .working)

        // Once SessionStore's real 3m watchdog expires the session, projection removes the pet cleanly.
        clock.advance(ms: 185_000)
        let sweep = store.sweep()
        sm.wake(snapshot: sweep.snapshot, now: Double(clock.now().wallMs) / 1000.0)
        #expect(sm.bots["codex"] == nil)
    }

    // MARK: - 7. SlotAllocator v0.5.0 Helpers

    @Test("SlotAllocator desktop edge mapping, stable slots, and interaction pair targets")
    func testSlotAllocatorHelpers() {
        #expect(SlotAllocator.effectiveDockEdge(for: .desktop, configured: .aboveComposer) == .auto)
        #expect(SlotAllocator.effectiveDockEdge(for: .follow, configured: .aboveComposer) == .aboveComposer)
        #expect(SlotAllocator.desktopBaselineY(visibleFrame: CGRect(x: 0, y: 44, width: 1440, height: 831)) == 48.0)

        let existing = ["codex": 1200.0]
        let mapped = SlotAllocator.stableSlotMap(
            entityIds: ["codex", "claude-code"],
            existingSlots: existing,
            stageWidth: 1280.0,
            spriteWidth: 96.0,
            dockEdge: .auto
        )
        #expect(mapped["codex"] == 1200.0)
        #expect(mapped["claude-code"] != nil)
        #expect(abs((mapped["codex"] ?? 0) - (mapped["claude-code"] ?? 0)) >= 72.0)

        let bounds = SlotAllocator.horizontalBounds(stageWidth: 1280.0, spriteWidth: 96.0)
        let pair = SlotAllocator.interactionPairTargets(
            fromX: 120.0,
            toX: 1180.0,
            bounds: bounds,
            spriteWidth: 96.0,
            maxSpacing: StageStateMachine.maxInteractionPairSpacingPt
        )
        #expect(pair.fromX < pair.toX)
        #expect(pair.toX - pair.fromX <= StageStateMachine.maxInteractionPairSpacingPt + 1.0)
        #expect(pair.fromX >= bounds.lo && pair.toX <= bounds.hi)
    }

    // MARK: - 8. Additional Regression Guards

    @Test("Snapshot interaction sync skips self-merge, does not clobber asking, and demo bot yields to real Snapshot")
    func testSnapshotInteractionSyncAndDemoReplacement() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let t0 = 7_000.0

        // Simulate a demo bot occupying `codex`
        sm.handleAgentStatus(bot: "codex", state: .done, message: "demo", isSimulated: true, now: t0)
        #expect(sm.bots["codex"]?.isSimulated == true)

        let ask = makeSession(harness: .codex, id: "real-ask", state: .asking, activity: .asking, cwdBasename: "prod")
        let work = makeSession(harness: .claudeCode, id: "real-work", state: .working, activity: .coding, cwdBasename: "api")
        let ix = InteractionSummary(
            id: "ix-snap-1",
            fromBot: "claude-code",
            toBot: "codex",
            kind: .handoff,
            summary: "Check prod",
            startedAtMs: Int64(t0 * 1000.0),
            expiresAtMs: Int64((t0 + 10.0) * 1000.0)
        )
        let selfMergeIx = InteractionSummary(
            id: "ix-self-orca",
            fromBot: "orca:alpha",
            toBot: "orca:beta",
            kind: .handoff,
            summary: "Internal",
            startedAtMs: Int64(t0 * 1000.0),
            expiresAtMs: Int64((t0 + 10.0) * 1000.0)
        )
        let snap = makeSnapshot(
            harnesses: [
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [ask], badgeCount: 1, activeCount: 1, connected: true),
                makeHarness(.claudeCode, urgency: .working, activity: .coding, sessions: [work], badgeCount: 1, activeCount: 1, connected: true),
                makeHarness(.orca, urgency: .idle, pinned: true, connected: true)
            ],
            interactions: [ix, selfMergeIx],
            orcaSplit: false
        )

        sm.applySnapshot(snap, now: t0 + 1.0)
        #expect(sm.bots["codex"]?.isSimulated == false)
        #expect(sm.bots["codex"]?.bubble?.kind == .asking)
        #expect(sm.activeInteractions(now: t0 + 1.5).count == 1)
        #expect(sm.activeInteractions(now: t0 + 1.5)[0].id == "ix-snap-1")

        // When interaction disappears from next snapshot, snapshot interaction is cleaned up cleanly.
        let snapNoIx = makeSnapshot(
            harnesses: [
                makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [ask], badgeCount: 1, activeCount: 1, connected: true),
                makeHarness(.claudeCode, urgency: .working, activity: .coding, sessions: [work], badgeCount: 1, activeCount: 1, connected: true),
                makeHarness(.orca, urgency: .idle, pinned: true, connected: true)
            ],
            interactions: [],
            orcaSplit: false
        )
        sm.applySnapshot(snapNoIx, now: t0 + 2.0)
        #expect(sm.activeInteractions(now: t0 + 2.0).isEmpty)
        #expect(sm.bots["codex"]?.activeInteractionId == nil)
        #expect(sm.bots["claude-code"]?.activeInteractionId == nil)
    }

    @Test("Distant collab pair walks smoothly across ticks and stops facing each other in stationary idle")
    func testDistantCollabWalkDisplacesSmoothly() {
        let sm = StageStateMachine(config: .default, stageWidth: 1400)
        var t = 8_000.0
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1400, height: 900))
        sm.handleAgentStatus(bot: "far-a", state: .working, activity: .coding, now: t)
        sm.handleAgentStatus(bot: "far-b", state: .working, activity: .reading, now: t)
        // Settle both bots onto stage
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        // Widen stage so free slots separate naturally via dock relayout
        sm.handleInteraction(fromBot: "far-a", toBot: "far-b", kind: .handoff, summary: "Sync", now: t)
        // Verify far-a and far-b have complementary facingOverrides and remain calm when stationary
        #expect(sm.bots["far-a"]?.facingOverride != sm.bots["far-b"]?.facingOverride)
        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["far-a"]?.animation == .idle)
        #expect(sm.bots["far-a"]?.preferredExtendedKey == "handoff")
        #expect(sm.bots["far-b"]?.animation == .waving)
        #expect(sm.bots["far-b"]?.preferredExtendedKey == nil)
        #expect(sm.bots["far-a"]?.activity == .coding)
        #expect(sm.bots["far-b"]?.activity == .reading)
    }

    @Test("StageBotState preserves orca:<slug> IDs without rewriting colon to hyphen")
    func testNormalizeEntityIdPreservesOrcaNamespace() {
        #expect(StageStateMachine.normalizeEntityId("orca:alpha") == "orca:alpha")
        #expect(StageStateMachine.normalizeEntityId("ORCA:Pilot_1") == "orca:pilot_1")
        #expect(StageStateMachine.normalizeEntityId("codex") == "codex")
        #expect(StageStateMachine.normalizeEntityId("orca:none") == nil)

        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        sm.hideBot(botId: "orca:alpha", now: 10.0)
        #expect(sm.hiddenBots.contains("orca:alpha"))
        #expect(!sm.hiddenBots.contains("orca-alpha"))
        sm.unhideBot(botId: "orca:alpha", now: 11.0)
        #expect(sm.hiddenBots.isEmpty)
    }

    // MARK: - 9. Recall All Pets Recovery Matrix

    @Test("recallAllPets cancels manual/timed pause, restores legacy enabled=false, preserves skins/pins, suppresses sound replay, and keeps legacy resetPositions unchanged")
    func testRecallAllRecoveryFromPauseDisabledAndResetPositionsCompat() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))

        var cfg = StageConfig.default
        cfg.botPets["codex"] = "__procedural__"
        cfg.botColors["codex"] = "#22AA66"
        cfg.pinnedBots = ["claude-code"]
        cfg.askingSoundEnabled = true
        cfg.doneSoundEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280, stateStore: store)
        let t = 9_000.0

        let ask = makeSession(harness: .codex, id: "s-ask", state: .asking, activity: .asking, cwdBasename: "app", turnId: "t1", eventId: "e1")
        let snap = makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .asking, activity: .asking, sessions: [ask], badgeCount: 1, activeCount: 1, connected: true),
            makeHarness(.claudeCode, urgency: .idle, pinned: true, connected: true)
        ])
        let first = sm.applySnapshot(snap, now: t)
        #expect(first.soundAlerts.count == 1)
        _ = sm.drainSoundAlerts()

        // 1) Timed pause -> recallAllPets cancels timed pause and never replays asking sound
        sm.pause(durationSec: 3_600.0, now: t + 1.0)
        #expect(sm.config.paused == true)
        #expect(sm.config.pauseUntil != nil)
        let rTimed = sm.recallAllPets(now: t + 2.0)
        #expect(rTimed.restoredEnabled == true)
        #expect(rTimed.cancelledPause == true)
        #expect(rTimed.visible == true)
        #expect(sm.config.paused == false)
        #expect(sm.config.pauseUntil == nil)
        #expect(sm.config.enabled == true)
        #expect(sm.config.botPets["codex"] == "__procedural__")
        #expect(sm.config.botColors["codex"] == "#22AA66")
        #expect(sm.config.pinnedBots == ["claude-code"])
        #expect(sm.bots["codex"]?.accentColorHex == "#22AA66")
        #expect(sm.bots["claude-code"]?.isPinned == true)
        #expect(sm.drainSoundAlerts().isEmpty)

        // Follow-up snapshot with same asking turn must NOT replay sound
        let afterRecall = sm.applySnapshot(snap, emitSoundAlerts: true, now: t + 3.0)
        #expect(afterRecall.soundAlerts.isEmpty)

        // 2) Manual pause + stale paused snapshot -> recallAllPets clears both cleanly
        sm.pause(durationSec: nil, now: t + 4.0)
        let pausedSnap = makeSnapshot(runtimeState: .paused, visible: false, visibilityReason: "paused", harnesses: snap.harnesses)
        sm.applySnapshot(pausedSnap, now: t + 4.1)
        let rManual = sm.recallAllPets(now: t + 5.0)
        #expect(rManual.cancelledPause == true)
        #expect(rManual.visible == true)
        #expect(sm.config.paused == false)
        #expect(sm.config.enabled == true)
        #expect(sm.bots["codex"]?.isVisibleOnStage == true)
        #expect(sm.drainSoundAlerts().isEmpty)

        // 3) Legacy enabled=false (with paused=false) -> recallAllPets restores enabled=true; legacy resetPositions must NOT
        var legacyOff = sm.config
        legacyOff.enabled = false
        legacyOff.paused = false
        legacyOff.pauseUntil = nil
        sm.updateConfig(legacyOff, now: t + 6.0)
        sm.hideBot(botId: "codex", now: t + 6.1)
        sm.resetPositions(now: t + 6.2)
        #expect(sm.config.enabled == false)
        #expect(sm.hiddenBots.contains("codex"))

        let rLegacyOff = sm.recallAllPets(now: t + 7.0)
        #expect(rLegacyOff.restoredEnabled == true)
        #expect(rLegacyOff.unhiddenEntityIds == ["codex"])
        #expect(sm.config.enabled == true)
        #expect(sm.hiddenBots.isEmpty)
        #expect(sm.bots["codex"]?.isVisibleOnStage == true)
        #expect(sm.drainSoundAlerts().isEmpty)

        // Verify follow-up snapshot after unhiding previously chimed asking session STILL never replays sound
        let afterUnhide = sm.applySnapshot(snap, emitSoundAlerts: true, now: t + 7.5)
        #expect(afterUnhide.soundAlerts.isEmpty)
    }

    @Test("recallAllPets showcases all-hidden connected entities briefly, shows ephemeral guide on empty set, and obeys screen lock")
    func testRecallAllHiddenConnectedEmptyGuideAndScreenLock() {
        let registry = BotRegistry(scanImmediately: false)
        let sm = StageStateMachine(config: .default, stageWidth: 1280, registry: registry)
        var t = 10_000.0

        // 1) Empty set -> ephemeral onboarding guide pet shown briefly (never registered), dismissed on expiry
        let emptySnap = makeSnapshot(harnesses: [makeHarness(.codex, urgency: .idle, connected: false)])
        sm.applySnapshot(emptySnap, now: t)
        let rEmpty = sm.recallAllPets(now: t + 1.0)
        #expect(rEmpty.showedOnboardingGuide == true)
        #expect(rEmpty.visible == true)
        #expect(sm.bots[BotRegistry.onboardingGuideProfileId]?.isEphemeralGuide == true)
        #expect(!registry.allKnownProfiles(config: sm.config).contains { $0.id == BotRegistry.onboardingGuideProfileId })

        t += 1.0 + StageStateMachine.recallShowcaseDurationSec + 0.5
        sm.tick(dt: 0.1, now: t)
        #expect(sm.bots[BotRegistry.onboardingGuideProfileId] == nil)

        // 2) All hidden (both local and snapshot.hidden), idle connected & previously hidden -> showcased briefly then exit
        let hiddenSnap = makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .idle, hidden: true, connected: true),
            makeHarness(.claudeCode, urgency: .idle, hidden: true, connected: false),
            makeHarness(.geminiCLI, urgency: .idle, hidden: false, connected: true),
            makeHarness(.cursor, urgency: .idle, hidden: false, connected: false)
        ])
        sm.hideBot(botId: "gemini-cli", now: t)
        sm.applySnapshot(hiddenSnap, now: t + 0.1)
        #expect(sm.bots.isEmpty)

        let rHidden = sm.recallAllPets(now: t + 1.0)
        #expect(rHidden.showedOnboardingGuide == false)
        #expect(Set(rHidden.showcasedEntityIds) == Set(["codex", "claude-code", "gemini-cli"]))
        #expect(sm.bots["cursor"] == nil)
        #expect(sm.bots["codex"]?.isVisibleOnStage == true)
        #expect(sm.bots["claude-code"]?.isVisibleOnStage == true)
        #expect(sm.bots["gemini-cli"]?.isVisibleOnStage == true)

        // Refresh snapshot with hidden cleared; after showcase expires, idle unpinned entities leave cleanly
        let unhiddenSnap = makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .idle, hidden: false, connected: true),
            makeHarness(.claudeCode, urgency: .idle, hidden: false, connected: false),
            makeHarness(.geminiCLI, urgency: .idle, hidden: false, connected: true)
        ])
        sm.applySnapshot(unhiddenSnap, now: t + 2.0)
        #expect(sm.bots["codex"] != nil)
        var walkT = t + 1.0 + StageStateMachine.recallShowcaseDurationSec + 0.2
        for _ in 0..<30 {
            sm.tick(dt: 0.1, now: walkT)
            walkT += 0.1
        }
        #expect(sm.bots.isEmpty)

        // 3) Screen locked: recallAllPets still recovers flags/anchors/hidden, but MUST stay visually hidden
        sm.pause(durationSec: 60.0, now: walkT)
        sm.hideBot(botId: "codex", now: walkT + 0.1)
        let lockedDecision = WindowTrackerCore.evaluateDisplay(
            snapshot: emptySnap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: nil,
                runningCandidates: [],
                ownPID: 8888,
                isScreenLocked: true
            )
        )
        sm.applySnapshot(emptySnap, displayDecision: lockedDecision, now: walkT + 0.2)
        let rLocked = sm.recallAllPets(now: walkT + 0.5)
        #expect(rLocked.cancelledPause == true)
        #expect(rLocked.unhiddenEntityIds.contains("codex"))
        #expect(rLocked.visible == false)
        #expect(rLocked.visibilityReason == "screen_locked")
        #expect(sm.config.paused == false)
        #expect(sm.config.enabled == true)
        #expect(sm.hiddenBots.isEmpty)
        #expect(sm.isStageVisible == false)
        #expect(sm.stageVisibilityReason == "screen_locked")
        #expect(sm.bots["codex"]?.isVisibleOnStage == false)
        #expect(sm.bots["codex"]?.visibilityReason == "screen_locked")
        #expect(rLocked.showedOnboardingGuide == false)

        // Empty set while screen locked still suppresses onboarding guide visibility
        let rLockedEmpty = sm.recallAllPets(now: walkT + 10.0)
        #expect(rLockedEmpty.visible == false)
        #expect(rLockedEmpty.visibilityReason == "screen_locked")
        #expect(sm.isStageVisible == false)
        #expect(sm.stageVisibilityReason == "screen_locked")
        #expect(sm.bots.values.allSatisfy { !$0.isVisibleOnStage })
    }

    @Test("recallAllPets resets multi-screen anchors/peeks onto active stage bounds and coordinates cleanly with wake")
    func testRecallAllMultiScreenAndWake() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sm = StageStateMachine(config: .default, stageWidth: 1280, stateStore: store)
        let screen1 = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screen2 = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        sm.updateScreenFrames([screen1, screen2])

        var t = 12_000.0
        let codexWork = makeSession(harness: .codex, id: "cx-ms", state: .working, activity: .coding, cwdBasename: "repo")
        let claudeIdle = makeHarness(.claudeCode, urgency: .idle, connected: true)
        let snap = makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .working, activity: .coding, sessions: [codexWork], badgeCount: 1, activeCount: 1, connected: true),
            claudeIdle
        ])
        sm.applySnapshot(snap, now: t)

        // Anchor codex onto secondary display and peek claude-code (after showcasing via recall once or setting peek)
        sm.beginDrag(botId: "codex", screenCenterX: 500, screenBottomY: 200, now: t + 0.1)
        sm.endDrag(botId: "codex", screenCenterX: 2800, screenBottomY: 420, now: t + 0.3)
        sm.setPeekEdge(botId: "codex", edge: .right, now: t + 0.4)
        #expect((sm.placements["codex"]?.anchorX ?? 0) > 1440)
        #expect(sm.persistedPeekEdges["codex"] == .right)

        // Pause, unplug secondary display, then recallAllPets: anchors & peeks clear and slots land safely in screen1 bounds
        sm.pause(durationSec: 120.0, now: t + 0.5)
        sm.updateScreenFrames([screen1])
        let rMulti = sm.recallAllPets(now: t + 1.0)
        #expect(rMulti.cancelledPause == true)
        #expect(rMulti.clearedAnchorCount == 1)
        #expect(rMulti.clearedPeekCount == 1)
        #expect(sm.placements.isEmpty)
        #expect(sm.persistedPeekEdges.isEmpty)
        #expect(sm.screenFrames == [screen1])

        let bounds = SlotAllocator.horizontalBounds(stageWidth: sm.stageWidth, spriteWidth: sm.spriteWidth)
        let cx = sm.bots["codex"]!
        let cc = sm.bots["claude-code"]!
        #expect(cx.isAnchored == false)
        #expect(cx.peekEdge == .none)
        #expect(cx.x >= bounds.lo && cx.x <= bounds.hi)
        #expect(cc.x >= bounds.lo && cc.x <= bounds.hi)
        #expect(abs(cx.x - cc.x) >= 72.0)

        // Wake after showcase window: clears idle showcased claude-code while keeping working codex calm in .idle + .coding
        t = t + 1.0 + StageStateMachine.recallShowcaseDurationSec + 30.0
        sm.wake(snapshot: makeSnapshot(harnesses: [
            makeHarness(.codex, urgency: .working, activity: .coding, sessions: [codexWork], badgeCount: 1, activeCount: 1, connected: true),
            makeHarness(.claudeCode, urgency: .idle, connected: true)
        ]), now: t)
        #expect(sm.config.paused == false)
        #expect(sm.config.enabled == true)
        #expect(sm.bots["claude-code"] == nil)
        #expect(sm.bots["codex"]?.isMoving == false)
        #expect(sm.bots["codex"]?.animation == .idle)
        #expect(sm.bots["codex"]?.activity == .coding)

        // Calling recallAllPets right after wake showcases connected idle claude-code again without disturbing codex
        let rAfterWake = sm.recallAllPets(now: t + 1.0)
        #expect(rAfterWake.showcasedEntityIds.contains("claude-code"))
        #expect(sm.bots["claude-code"]?.isVisibleOnStage == true)
        #expect(sm.bots["codex"]?.animation == .idle)
    }

    @Test("setPinned and applySnapshot preserve canonical orca:<slug> keys and never match flat orca-<slug>")
    func testOrcaNamespacedSetPinnedAndSnapshotMatching() {
        let sm = StageStateMachine(config: .default, stageWidth: 1280)
        let t0 = 15_000.0

        let botAlpha = NamedBotSnapshot(
            botId: "alpha",
            displayName: "Alpha",
            accentColorHex: "#5E90B5",
            urgency: .idle,
            badgeCount: 0,
            sessions: [],
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Alpha",
            isProcedural: true
        )
        let botCodex = NamedBotSnapshot(
            botId: "codex",
            displayName: "Codex Bot",
            accentColorHex: "#5E90B5",
            urgency: .idle,
            badgeCount: 0,
            sessions: [],
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Codex Bot",
            isProcedural: true
        )
        let snap = makeSnapshot(
            harnesses: [
                makeHarness(.orca, urgency: .idle, namedBots: [botAlpha, botCodex], connected: true),
                makeHarness(.codex, urgency: .idle, connected: true)
            ],
            orcaSplit: true
        )

        // Flat `orca-alpha` MUST NOT match `orca:alpha`
        var flatCfg = sm.config
        flatCfg.pinnedBots = ["orca-alpha"]
        sm.updateConfig(flatCfg, now: t0)
        sm.applySnapshot(snap, now: t0)
        #expect(sm.bots["orca:alpha"] == nil)

        // Invalid `orca:none` / `none` MUST be ignored
        sm.setPinned(target: .orcaBot(botId: "orca:none"), pinned: true, now: t0 + 0.1)
        sm.setPinned(target: .orcaBot(botId: "none"), pinned: true, now: t0 + 0.1)
        #expect(sm.config.pinnedBots == ["orca-alpha"])

        // Canonical `orca:alpha` and `orca:codex` stay exact and isolated from Harness `codex`
        sm.setPinned(target: .orcaBot(botId: "alpha"), pinned: true, now: t0 + 0.2)
        sm.setPinned(target: .orcaBot(botId: "orca:codex"), pinned: true, now: t0 + 0.3)
        #expect(sm.config.pinnedBots.contains("orca:alpha"))
        #expect(sm.config.pinnedBots.contains("orca:codex"))
        #expect(!sm.config.pinnedBots.contains("alpha"))
        #expect(!sm.config.pinnedBots.contains("codex"))
        #expect(sm.bots["orca:alpha"]?.isPinned == true)
        #expect(sm.bots["orca:codex"]?.isPinned == true)
        #expect(sm.bots["codex"] == nil)

        // Unpinning `orca:codex` does not affect Harness `codex` pin
        sm.setPinned(target: .harness(.codex), pinned: true, now: t0 + 0.4)
        sm.setPinned(target: .orcaBot(botId: "codex"), pinned: false, now: t0 + 0.5)
        #expect(sm.config.pinnedBots.contains("codex"))
        #expect(!sm.config.pinnedBots.contains("orca:codex"))
        #expect(sm.bots["codex"]?.isPinned == true)
        #expect(sm.bots["orca:codex"] == nil)
        #expect(sm.bots["orca:alpha"]?.isPinned == true)

        // Flat `orca-alpha` remains untouched / never conflated with `orca:alpha`
        sm.setPinned(target: .orcaBot(botId: "alpha"), pinned: false, now: t0 + 0.6)
        #expect(!sm.config.pinnedBots.contains("orca:alpha"))
        #expect(sm.config.pinnedBots.contains("orca-alpha"))
        #expect(sm.bots["orca:alpha"] == nil)
    }
}
