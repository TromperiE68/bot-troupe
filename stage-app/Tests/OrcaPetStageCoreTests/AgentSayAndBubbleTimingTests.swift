import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Stage v1.1 Agent Say, TTS Decoupling & Bubble Settle Timing Tests")
struct AgentSayAndBubbleTimingTests {

    // MARK: - Helpers

    private let baseWall: Int64 = 1_810_000_000_000
    private let sayLine = "主人，全部收工了"

    private func context() -> SnapshotContext {
        SnapshotContext(
            language: .zh,
            detectedHarnesses: [.deepseekHarness]
        )
    }

    private func makeEvent(
        eventId: String,
        occurredAtMs: Int64,
        state: AgentEventState = .working,
        sessionId: String? = "sess-a",
        turnId: String? = "turn-1",
        activity: BotActivityKind? = nil,
        summary: String? = nil,
        bubbleSource: BubbleSource? = nil
    ) -> Event {
        Event(
            source: .hook,
            harness: .deepseekHarness,
            eventId: eventId,
            occurredAtMs: occurredAtMs,
            state: state,
            sessionId: sessionId,
            turnId: turnId,
            activity: activity,
            summary: summary,
            bubbleSource: bubbleSource
        )
    }

    private func harnessSnapshot(_ store: SessionStore) -> HarnessSnapshot? {
        store.snapshot(context: context()).harnesses.first { $0.harness == .deepseekHarness }
    }

    private func v2JSON(_ extra: [String: Any]) throws -> Data {
        var obj: [String: Any] = [
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "deepseek-harness",
            "event_id": "evt-say-contract-1",
            "occurred_at_ms": 1_810_000_000_000,
            "state": "working"
        ]
        for (k, v) in extra { obj[k] = v }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    // MARK: - 1. Contract / EventDecoder

    @Test("EventDecoder accepts bubble_source agent_say with 48-char sanitized summary, defaults omitted state, and rejects bad types/values")
    func testEventDecoderAgentSayContract() throws {
        // 1. Valid agent_say with a 46-char persona line (fits the widened 48-char cap).
        let line46 = String(repeating: "收", count: 46)
        let okData = try v2JSON(["bubble_source": "agent_say", "summary": line46])
        switch EventDecoder.decode(okData, nowMs: 1_810_000_000_500) {
        case .success(.agentStatus(let decoded)):
            #expect(decoded.event.bubbleSource == .agentSay)
            #expect(decoded.event.summary == line46)
            #expect(decoded.event.summary?.count == 46)
        default:
            Issue.record("Expected valid agent_say v2 event to decode")
        }

        // 2. 60-char input truncates cleanly to 48 chars with ellipsis for agent_say.
        let line60 = String(repeating: "说", count: 60)
        let truncData = try v2JSON(["bubble_source": "agent_say", "summary": line60, "event_id": "evt-say-contract-2"])
        if case .success(.agentStatus(let decoded)) = EventDecoder.decode(truncData, nowMs: 1_810_000_000_500) {
            #expect(decoded.event.summary?.count == 48)
            #expect(decoded.event.summary?.hasSuffix("…") == true)
        } else {
            Issue.record("Expected agent_say long summary to decode")
        }

        // 3. Non-agent_say summaries keep the legacy 40-char cap.
        let autoData = try v2JSON([
            "bubble_source": "auto",
            "summary": line60,
            "event_id": "evt-say-contract-3",
            "state": "done"
        ])
        if case .success(.agentStatus(let decoded)) = EventDecoder.decode(autoData, nowMs: 1_810_000_000_500) {
            #expect(decoded.event.summary?.count == 40)
            #expect(decoded.event.bubbleSource == .auto)
        } else {
            Issue.record("Expected auto bubble_source summary to decode")
        }

        // 4. agent_say may omit state (defaults to working) while keeping the active working turn.
        var noState: [String: Any] = [
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "deepseek-harness",
            "event_id": "evt-say-contract-4",
            "occurred_at_ms": 1_810_000_000_000,
            "bubble_source": "agent_say",
            "summary": sayLine
        ]
        let noStateData = try JSONSerialization.data(withJSONObject: noState)
        if case .success(.agentStatus(let decoded)) = EventDecoder.decode(noStateData, nowMs: 1_810_000_000_500) {
            #expect(decoded.event.state == .working)
            #expect(decoded.event.bubbleSource == .agentSay)
        } else {
            Issue.record("Expected agent_say event without state to decode as working")
        }

        // 5. Missing state WITHOUT agent_say still fails as a missing required field.
        noState["bubble_source"] = "summary"
        let missingStateData = try JSONSerialization.data(withJSONObject: noState)
        if case .failure(let err) = EventDecoder.decode(missingStateData, nowMs: 1_810_000_000_500) {
            #expect(err == .missingRequiredField("state"))
        } else {
            Issue.record("Expected missing state without agent_say to fail")
        }

        // 6. Invalid bubble_source type and unknown value are rejected.
        let badType = try v2JSON(["bubble_source": 123])
        if case .failure(let err) = EventDecoder.decode(badType, nowMs: 1_810_000_000_500) {
            #expect(err == .invalidFieldType("bubble_source"))
        } else {
            Issue.record("Expected non-string bubble_source to fail")
        }
        let badValue = try v2JSON(["bubble_source": "persona"])
        if case .failure(let err) = EventDecoder.decode(badValue, nowMs: 1_810_000_000_500) {
            #expect(err == .invalidFieldValue("bubble_source"))
        } else {
            Issue.record("Expected unknown bubble_source value to fail")
        }
    }

    // MARK: - 2. SessionStore Latch

    @Test("agent_say summary latches onto the active working session, survives working heartbeats, and is never overwritten by done")
    func testAgentSayLatchSurvivesWorkingAndDone() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        _ = store.ingest(event: makeEvent(
            eventId: "w-1", occurredAtMs: baseWall, state: .working, activity: .coding
        ), provenance: .authenticatedHookHTTP, context: context())
        #expect(harnessSnapshot(store)?.urgency == .working)
        #expect(harnessSnapshot(store)?.sessions.first?.summary == nil)

        // t=2: agent_say while working
        clock.advance(ms: 2_000)
        let sayIngest = store.ingest(event: makeEvent(
            eventId: "say-1", occurredAtMs: baseWall + 2_000, state: .working,
            summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context())
        #expect(sayIngest.isAccepted)
        var session = harnessSnapshot(store)?.sessions.first
        #expect(session?.summary == sayLine)
        #expect(session?.bubbleSource == .agentSay)
        #expect(session?.summaryEventId == "say-1")
        #expect(session?.agentSayHoldUntilDone == true)
        #expect(session?.urgency == .working)

        // t=15: another working event without summary must NOT clear the latched persona line
        clock.advance(ms: 13_000)
        _ = store.ingest(event: makeEvent(
            eventId: "w-2", occurredAtMs: baseWall + 15_000, state: .working, activity: .coding
        ), provenance: .authenticatedHookHTTP, context: context())
        session = harnessSnapshot(store)?.sessions.first
        #expect(session?.summary == sayLine)
        #expect(session?.bubbleSource == .agentSay)
        #expect(session?.agentSayHoldUntilDone == true)

        // t=20: done with its own task-title summary must NOT overwrite the persona line
        clock.advance(ms: 5_000)
        _ = store.ingest(event: makeEvent(
            eventId: "done-1", occurredAtMs: baseWall + 20_000, state: .done,
            summary: "完成任务并提交报告", bubbleSource: .summary
        ), provenance: .authenticatedHookHTTP, context: context())
        session = harnessSnapshot(store)?.sessions.first
        #expect(session?.state == .done)
        #expect(session?.summary == sayLine)
        #expect(session?.bubbleSource == .agentSay)
        #expect(session?.summaryEventId == "say-1")
        #expect(session?.agentSayHoldUntilDone == false)
    }

    @Test("agent_say without an active working session becomes a short-lived standalone session (8s hold)")
    func testAgentSayStandaloneSession() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        _ = store.ingest(event: makeEvent(
            eventId: "say-alone", occurredAtMs: baseWall, state: .working,
            sessionId: "sess-alone", summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context())
        let snapshot = harnessSnapshot(store)
        let winner = snapshot?.sessions.first
        #expect(winner?.summary == sayLine)
        #expect(winner?.bubbleSource == .agentSay)
        #expect(winner?.agentSayHoldUntilDone == false)
        #expect(winner?.urgency == .working)
        // Short hold: the standalone session expires after ~8s (never stuck on the 180s working TTL).
        clock.advance(ms: 7_000)
        let stillActive = store.sweep(context: context())
        #expect(stillActive.snapshot.harnesses.first { $0.harness == .deepseekHarness }?.urgency == .working)
        clock.advance(ms: 1_200)
        let afterHold = store.sweep(context: context())
        #expect(afterHold.expiredSessions >= 1)
        let idleSnap = afterHold.snapshot.harnesses.first { $0.harness == .deepseekHarness }
        #expect(idleSnap?.urgency == .idle)
        #expect(idleSnap?.sessions.isEmpty == true)
    }

    // MARK: - 3. Full Settle Timeline

    @Test("t=0 working → t=2 agent_say → t=15 still pinned → t=20 done settles countdown → t=24 still visible → exits after t=20+8s")
    func testAgentSayBubbleSettleTimeline() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        cfg.maxConcurrentPets = 3
        cfg.lingerSeconds = 6.0
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        let t0 = 1000.0

        // t=0 working
        let snapWork = store.ingest(event: makeEvent(
            eventId: "tl-w0", occurredAtMs: baseWall, state: .working, activity: .coding
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapWork, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.bots["deepseek-harness"] != nil)
        let initialPhase = sm.bots["deepseek-harness"]?.phase
        #expect(initialPhase == .working || initialPhase == .entering(next: .working))

        // t=2 agent_say
        clock.advance(ms: 2_000)
        let snapSay = store.ingest(event: makeEvent(
            eventId: "tl-say", occurredAtMs: baseWall + 2_000, state: .working,
            summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapSay, displayDecision: nil, emitSoundAlerts: false, now: t0 + 2.0)
        var bubble = sm.bots["deepseek-harness"]?.bubble
        #expect(bubble?.text == sayLine)
        #expect(bubble?.isAgentSay == true)
        #expect(bubble?.isAgentSayPendingDone == true)
        #expect(bubble?.isFromTTS == false)
        #expect(bubble?.source == "agent_say")
        #expect(bubble?.expiresAt == nil)
        #expect(bubble?.hardExpiresAt == t0 + 2.0 + StageStateMachine.agentSayPendingSafetyCapSec)

        // t=15: still streaming (working heartbeat at t=15) — bubble pinned, pet not leaving
        clock.advance(ms: 13_000)
        let snapStillWorking = store.ingest(event: makeEvent(
            eventId: "tl-w15", occurredAtMs: baseWall + 15_000, state: .working, activity: .thinking
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapStillWorking, displayDecision: nil, emitSoundAlerts: false, now: t0 + 15.0)
        let stillWorkingPhase = sm.bots["deepseek-harness"]?.phase
        #expect(stillWorkingPhase == .working || stillWorkingPhase == .entering(next: .working))
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isAgentSayPendingDone == true)
        #expect(sm.bots["deepseek-harness"]?.bubble?.expiresAt == nil)
        // Ticking well past the old 14s hard cap must still keep it pinned while working.
        for step in 0..<20 {
            _ = sm.tick(dt: 0.1, now: t0 + 15.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"]?.bubble != nil)

        // t=20: agent finished (`done`) — must NOT overwrite the persona line; countdown starts at t=20
        clock.advance(ms: 5_000)
        let snapDone = store.ingest(event: makeEvent(
            eventId: "tl-done", occurredAtMs: baseWall + 20_000, state: .done,
            summary: "整轮任务完成", bubbleSource: .summary
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapDone, displayDecision: nil, emitSoundAlerts: false, now: t0 + 20.0)
        bubble = sm.bots["deepseek-harness"]?.bubble
        #expect(bubble?.text == sayLine)
        #expect(bubble?.isAgentSay == true)
        #expect(bubble?.isAgentSayPendingDone == false)
        let expectedExpiry = t0 + 20.0 + max(cfg.bubbleDurationSec, StageStateMachine.agentSayDoneMinDwellSec)
        #expect(abs((bubble?.expiresAt ?? 0) - expectedExpiry) < 0.001)
        #expect(abs((bubble?.hardExpiresAt ?? 0) - expectedExpiry) < 0.001)
        #expect(sm.bots["deepseek-harness"]?.phase == .reviewing)

        // t=24: still visible, pet still present (linger aligned to >= 8s dwell)
        _ = sm.applySnapshot(snapDone, displayDecision: nil, emitSoundAlerts: false, now: t0 + 24.0)
        _ = sm.tick(dt: 0.1, now: t0 + 24.0)
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"] != nil)
        #expect(sm.bots["deepseek-harness"]?.phase != .leaving)
        #expect(abs((sm.bots["deepseek-harness"]?.bubble?.expiresAt ?? 0) - expectedExpiry) < 0.001)

        // Just before expiry: still visible; after expiry: bubble gone and pet leaves.
        _ = sm.tick(dt: 0.1, now: expectedExpiry - 0.2)
        #expect(sm.bots["deepseek-harness"]?.bubble != nil)
        _ = sm.tick(dt: 0.1, now: expectedExpiry + 0.25)
        #expect(sm.bots["deepseek-harness"]?.bubble == nil)
        #expect(sm.bots["deepseek-harness"] == nil || sm.bots["deepseek-harness"]?.phase == .leaving)
        for step in 0..<120 {
            _ = sm.tick(dt: 0.1, now: expectedExpiry + 0.35 + Double(step) * 0.1)
        }
        #expect(sm.bots["deepseek-harness"] == nil)
    }

    // MARK: - 4. Safety Cap / Abnormal Disconnect

    @Test("pending agent_say bubble releases at the 120s safety cap and the same summary never re-creates after release")
    func testAgentSaySafetyCapReleasesWithoutLeak() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        let t0 = 1000.0

        _ = store.ingest(event: makeEvent(
            eventId: "sc-w", occurredAtMs: baseWall, state: .working
        ), provenance: .authenticatedHookHTTP, context: context())
        clock.advance(ms: 2_000)
        let snapSay = store.ingest(event: makeEvent(
            eventId: "sc-say", occurredAtMs: baseWall + 2_000, state: .working,
            summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapSay, displayDecision: nil, emitSoundAlerts: false, now: t0 + 2.0)
        let cap = t0 + 2.0 + StageStateMachine.agentSayPendingSafetyCapSec
        #expect(sm.bots["deepseek-harness"]?.bubble?.hardExpiresAt == cap)

        // No `done` ever arrives. Bubble stays until the cap, then releases (no permanent leak).
        _ = sm.tick(dt: 0.1, now: cap - 1.0)
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        _ = sm.tick(dt: 0.1, now: cap + 0.2)
        #expect(sm.bots["deepseek-harness"]?.bubble == nil)

        // Re-projecting the same stuck working snapshot (same agent_say event id) must NOT re-create it.
        _ = sm.applySnapshot(snapSay, displayDecision: nil, emitSoundAlerts: false, now: cap + 1.0)
        #expect(sm.bots["deepseek-harness"]?.bubble == nil)
        _ = sm.tick(dt: 0.1, now: cap + 1.2)
        #expect(sm.bots["deepseek-harness"]?.bubble == nil)
    }

    // MARK: - 5. Standalone Bubble Dwell

    @Test("standalone agent_say on an inactive session disappears after the default 8s dwell without a done")
    func testStandaloneAgentSayAutoDismissesAfterDefaultDwell() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        let t0 = 2000.0

        let snap = store.ingest(event: makeEvent(
            eventId: "standalone-say", occurredAtMs: baseWall, state: .working,
            sessionId: "sess-standalone", summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snap, displayDecision: nil, emitSoundAlerts: false, now: t0)
        let bubble = sm.bots["deepseek-harness"]?.bubble
        #expect(bubble?.text == sayLine)
        #expect(bubble?.isAgentSay == true)
        #expect(bubble?.isAgentSayPendingDone == false)
        let expected = t0 + StageStateMachine.agentSayStandaloneDwellSec
        #expect(abs((bubble?.expiresAt ?? 0) - expected) < 0.001)

        _ = sm.tick(dt: 0.1, now: expected - 0.5)
        #expect(sm.bots["deepseek-harness"]?.bubble != nil)
        _ = sm.tick(dt: 0.1, now: expected + 0.2)
        #expect(sm.bots["deepseek-harness"]?.bubble == nil)
    }

    // MARK: - 6. Optional TTS Compatibility & Mutual Exclusion

    @Test("agent_say works without TTS and dedupes against optional TTS without stacking or hijacking")
    func testAgentSayAndTTSMutualExclusion() {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 100_000)
        let store = SessionStore(clock: clock)
        var cfg = StageConfig.default
        cfg.displayMode = .desktop
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)
        let t0 = 3000.0

        _ = store.ingest(event: makeEvent(
            eventId: "tts-w", occurredAtMs: baseWall, state: .working
        ), provenance: .authenticatedHookHTTP, context: context())
        clock.advance(ms: 2_000)
        let snapSay = store.ingest(event: makeEvent(
            eventId: "tts-say", occurredAtMs: baseWall + 2_000, state: .working,
            summary: sayLine, bubbleSource: .agentSay
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapSay, displayDecision: nil, emitSoundAlerts: false, now: t0 + 2.0)
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)

        // 1. Optional TTS announces the SAME line: must dedupe (no second/stacked bubble, persona bubble kept).
        sm.handleTTSStatus(TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(bot: "deepseek-harness", text: sayLine, source: "mcp:deepseek-harness", groupId: "g1", at: t0 + 3.0),
            recent: []
        ), now: t0 + 3.0)
        for step in 0..<5 {
            _ = sm.tick(dt: 0.1, now: t0 + 3.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isAgentSay == true)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isFromTTS == false)

        // 2. Optional TTS announces a DIFFERENT line while the agent is still working: must NOT hijack the persona bubble.
        sm.handleTTSStatus(TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(bot: "deepseek-harness", text: "另一段播报", source: "mcp:deepseek-harness", groupId: "g2", at: t0 + 4.0),
            recent: []
        ), now: t0 + 4.0)
        for step in 0..<5 {
            _ = sm.tick(dt: 0.1, now: t0 + 4.0 + Double(step) * 0.1)
        }
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isAgentSay == true)

        // 3. done still settles the persona bubble (TTS never binds the settle point).
        clock.advance(ms: 16_000)
        let snapDone = store.ingest(event: makeEvent(
            eventId: "tts-done", occurredAtMs: baseWall + 20_000, state: .done
        ), provenance: .authenticatedHookHTTP, context: context()).snapshot
        _ = sm.applySnapshot(snapDone, displayDecision: nil, emitSoundAlerts: false, now: t0 + 20.0)
        #expect(sm.bots["deepseek-harness"]?.bubble?.text == sayLine)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isAgentSay == true)
        #expect(sm.bots["deepseek-harness"]?.bubble?.isAgentSayPendingDone == false)

        // 4. Non-TTS regression: a plain working bot with optional TTS still shows its TTS subtitle as before.
        let plainSm = StageStateMachine(config: cfg, stageWidth: 1280)
        plainSm.handleAgentStatus(bot: "worker", state: .working, now: t0)
        plainSm.handleTTSStatus(TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            current: TTSRawItem(bot: "worker", text: "普通播报字幕", source: "mcp:worker", groupId: "g3", at: t0 + 1.0),
            recent: []
        ), now: t0 + 1.0)
        #expect(plainSm.bots["worker"]?.bubble?.text == "普通播报字幕")
        #expect(plainSm.bots["worker"]?.bubble?.isFromTTS == true)
    }

    // MARK: - 7. StageHelper say CLI / Payload

    @Test("AgentSayParser and payload builder emit bubble_source agent_say events for harness and Orca bot targets")
    func testAgentSayParserAndPayload() throws {
        let env = [
            "ORCA_PET_STAGE_PORT": "19882",
            "ORCA_PET_STAGE_TOKEN_PATH": "/tmp/fake-token",
            "ORCA_AGENT_SESSION_ID": "orca-sess-123"
        ]
        let parsed = AgentSayParser.parse(
            arguments: ["--text", sayLine, "--turn", "turn-9", "--tool", "edit_file"],
            environment: env
        )
        guard case .success(.say(let args)) = parsed else {
            Issue.record("Expected say args to parse")
            return
        }
        #expect(args.text == sayLine)
        #expect(args.turnId == "turn-9")
        #expect(args.tool == "edit_file")

        let event = try #require(AgentSayPayloadBuilder.buildEvent(
            args: args,
            environment: env,
            nowMs: 1_810_000_000_000,
            eventId: "evt-say-cli-1"
        ))
        #expect(event.harness == .deepseekHarness)
        #expect(event.source == .hook)
        #expect(event.state == .working)
        #expect(event.bubbleSource == .agentSay)
        #expect(event.summary == sayLine)
        #expect(event.sessionId == "orca-sess-123")
        #expect(event.turnId == "turn-9")
        #expect(event.activity == .coding)
        let encoded = try #require(AgentSayPayloadBuilder.encodeEventPayload(
            args: args,
            environment: env,
            nowMs: 1_810_000_000_000,
            eventId: "evt-say-cli-1"
        ))
        let json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["bubble_source"] as? String == "agent_say")
        #expect(json["summary"] as? String == sayLine)

        // Orca named bot target (`--bot sakiko`) routes to harness orca + bot namespace + source orca.
        let orcaResult = AgentSayParser.parse(
            arguments: ["--text", sayLine, "--bot", "sakiko", "--session", "sess-x"],
            environment: env
        )
        if case .success(.say(let oa)) = orcaResult {
            let orcaEvent = try #require(AgentSayPayloadBuilder.buildEvent(
                args: oa, environment: env, nowMs: 1_810_000_000_000, eventId: "evt-say-cli-2"
            ))
            #expect(orcaEvent.harness == .orca)
            #expect(orcaEvent.source == .orca)
            #expect(orcaEvent.bot == "sakiko")
            #expect(orcaEvent.sessionId == "sess-x")
        } else {
            Issue.record("Expected Orca bot say args to parse")
        }

        // Missing text / unknown option fail with typed parse errors.
        if case .failure(let err) = AgentSayParser.parse(arguments: ["--bot", "sakiko"], environment: env) {
            #expect(err == .invalidSayText)
        } else {
            Issue.record("Expected missing --text to fail")
        }
        if case .failure(let err) = AgentSayParser.parse(arguments: ["--text", sayLine, "--nope"], environment: env) {
            #expect(err == .unknownOption)
        } else {
            Issue.record("Expected unknown option to fail")
        }
    }

    private final class RecordingHTTP: HookHTTPPosting, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(endpoint: String, body: Data, token: String)] = []

        var calls: [(endpoint: String, body: Data, token: String)] {
            lock.lock()
            defer { lock.unlock() }
            return _calls
        }

        func post(endpoint: String, body: Data, bearerToken: String, policy: HookTransportPolicy) -> HookHTTPResult {
            lock.lock()
            _calls.append((endpoint, body, bearerToken))
            lock.unlock()
            return .delivered(statusCode: 200)
        }
    }

    @Test("StageHelperRuntime say parses args and posts a bearer-authenticated bubble_source agent_say payload to /event")
    func testStageHelperSayRuntimePostsAgentSayEvent() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-say-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tokenURL = tmpDir.appendingPathComponent("auth.token")
        let token = String(repeating: "a", count: 64)
        try Data((token + "\n").utf8).write(to: tokenURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)

        let http = RecordingHTTP()
        let dispatcher = LoopbackHookDispatcher(httpClient: http)
        let env = [
            "ORCA_PET_STAGE_PORT": "19882",
            "ORCA_PET_STAGE_TOKEN_PATH": tokenURL.path
        ]
        let result = StageHelperRuntime.run(
            arguments: ["say", "--text", sayLine, "--bot", "deepseek-harness", "--session", "sess-cli"],
            environment: env,
            dispatcher: dispatcher
        )
        #expect(result.exitCode == 0)
        let call = try #require(http.calls.first)
        #expect(call.endpoint == "/event")
        #expect(call.token == token)
        let json = try #require(try JSONSerialization.jsonObject(with: call.body) as? [String: Any])
        #expect(json["bubble_source"] as? String == "agent_say")
        #expect(json["summary"] as? String == sayLine)
        #expect(json["harness"] as? String == "deepseek-harness")
        #expect(json["state"] as? String == "working")
        #expect(json["session_id"] as? String == "sess-cli")

        // Missing --text exits 2 with the typed sanitized error message.
        let bad = StageHelperRuntime.run(arguments: ["say"], environment: env, dispatcher: dispatcher)
        #expect(bad.exitCode == 2)
        #expect(bad.stderr?.contains("--text") == true)
        #expect(http.calls.count == 1)
    }

    // MARK: - 8. Built-in MCP stdio Server

    private final class SpySayDeliverer: StageSayDelivering, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [StageSayRequest] = []
        var requests: [StageSayRequest] {
            lock.lock()
            defer { lock.unlock() }
            return _requests
        }

        func deliver(_ request: StageSayRequest, environment: [String: String]) -> StageSayResult {
            lock.lock()
            _requests.append(request)
            lock.unlock()
            let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return StageSayResult(ok: false, message: "text must be a non-empty persona line")
            }
            return StageSayResult(ok: true, message: "stage_say delivered")
        }
    }

    private func parseJSON(_ line: String?) throws -> [String: Any] {
        let text = try #require(line)
        let obj = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try #require(obj as? [String: Any])
    }

    @Test("StageHelper built-in MCP server answers initialize, tools/list, tools/call stage_say, and JSON-RPC errors")
    func testBuiltInMCPServerJSONRPC() throws {
        let deliverer = SpySayDeliverer()
        let env = ["ORCA_PET_STAGE_PORT": "19882"]

        // 1. initialize
        let initResp = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
            deliverer: deliverer,
            environment: env
        ))
        #expect(initResp["jsonrpc"] as? String == "2.0")
        #expect(initResp["id"] as? Int == 1)
        let initResult = try #require(initResp["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == "2024-11-05")
        let serverInfo = try #require(initResult["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "orca-pet-stage")
        let capabilities = try #require(initResult["capabilities"] as? [String: Any])
        #expect(capabilities["tools"] != nil)

        // 2. notifications/initialized produces no response
        let notif = StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            deliverer: deliverer,
            environment: env
        )
        #expect(notif == nil)

        // 3. tools/list exposes exactly one lightweight `stage_say` tool with required text + optional bot_id
        let listResp = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            deliverer: deliverer,
            environment: env
        ))
        let listResult = try #require(listResp["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        #expect(tools.count == 1)
        #expect(tools.first?["name"] as? String == "stage_say")
        let schema = try #require(tools.first?["inputSchema"] as? [String: Any])
        #expect(schema["type"] as? String == "object")
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties["text"] != nil)
        #expect(properties["bot_id"] != nil)
        #expect((schema["required"] as? [String]) == ["text"])

        // 4. tools/call stage_say delivers the request and returns a non-error tool result
        let callResp = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"stage_say","arguments":{"text":"主人，全部收工了","bot_id":"deepseek-harness"}}}"#,
            deliverer: deliverer,
            environment: env
        ))
        let callResult = try #require(callResp["result"] as? [String: Any])
        #expect(callResult["isError"] as? Bool == false)
        let content = try #require(callResult["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "text")
        #expect(deliverer.requests.count == 1)
        #expect(deliverer.requests.first?.text == sayLine)
        #expect(deliverer.requests.first?.botId == "deepseek-harness")

        // 5. Empty text -> isError true tool result (not a crash)
        let emptyResp = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"stage_say","arguments":{"text":"   "}}}"#,
            deliverer: deliverer,
            environment: env
        ))
        let emptyResult = try #require(emptyResp["result"] as? [String: Any])
        #expect(emptyResult["isError"] as? Bool == true)

        // 6. Unknown tool / unknown method / parse error -> standard JSON-RPC error codes
        let unknownTool = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"other_tool","arguments":{}}}"#,
            deliverer: deliverer,
            environment: env
        ))
        let toolError = try #require(unknownTool["error"] as? [String: Any])
        #expect(toolError["code"] as? Int == -32602)

        let unknownMethod = try parseJSON(StageMcpServer.handleLine(
            #"{"jsonrpc":"2.0","id":6,"method":"nope"}"#,
            deliverer: deliverer,
            environment: env
        ))
        let methodError = try #require(unknownMethod["error"] as? [String: Any])
        #expect(methodError["code"] as? Int == -32601)

        let parseError = try parseJSON(StageMcpServer.handleLine(
            "not-json",
            deliverer: deliverer,
            environment: env
        ))
        let parseErr = try #require(parseError["error"] as? [String: Any])
        #expect(parseErr["code"] as? Int == -32700)

        // 7. Stdio loop responds line-by-line and stops cleanly on EOF (no external dependencies).
        var inputs = [
            #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"stage_say","arguments":{"text":"收工啦"}}}"#
        ]
        var outputs: [String] = []
        let code = StageMcpStdio.run(
            environment: env,
            deliverer: deliverer,
            readLine: { inputs.isEmpty ? nil : inputs.removeFirst() },
            writeLine: { outputs.append($0) }
        )
        #expect(code == 0)
        #expect(outputs.count == 2)
        let pingOut = try parseJSON(outputs[0])
        #expect(pingOut["id"] as? Int == 7)
        let sayOut = try parseJSON(outputs[1])
        let sayResult = try #require(sayOut["result"] as? [String: Any])
        #expect(sayResult["isError"] as? Bool == false)
        #expect(deliverer.requests.last?.text == "收工啦")
        #expect((deliverer.requests.last?.text ?? "").isEmpty == false)
    }

    @Test("StageHelper say --bot orca:sakiko succeeds without --connection-id (no HTTP 409) while still rejecting mismatched explicit connection_id")
    func testAgentSayAllowedWithoutConnectionIdWhenHarnessHasActiveGeneration() throws {
        let clock = ManualSessionClock(wallMs: baseWall, continuousMs: 20_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "orca-gen-1", hookWrittenAtMs: baseWall - 1_000)

        let token = String(repeating: "b", count: 32)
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
            nowProvider: { Double(self.baseWall) / 1000.0 }
        )

        // 1. CLI `StageHelper say --bot orca:sakiko --text '收工啦'` without `--connection-id` must return HTTP 200 (never 409)
        //    and must NOT falsely verify the pending Orca handshake.
        let parsed = AgentSayParser.parse(arguments: ["--bot", "orca:sakiko", "--text", sayLine], environment: [:])
        guard case .success(.say(let sayArgs)) = parsed,
              let payload = AgentSayPayloadBuilder.encodeEventPayload(args: sayArgs, environment: [:], nowMs: baseWall, eventId: "evt-say-no-conn") else {
            Issue.record("Failed to build agent_say payload")
            return
        }
        let resp = dispatcher.handle(ParsedHTTPRequest(
            method: "POST",
            path: "/event",
            headers: [
                "host": "127.0.0.1:19882",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: payload
        ))
        #expect(resp.statusCode == 200)
        let snap = store.snapshot()
        let orca = try #require(snap.harnesses.first(where: { $0.harness == .orca }))
        #expect(orca.connection.isHandshakeVerified == false)
        let sakiko = try #require(orca.namedBots.first(where: { $0.botId == "sakiko" }))
        #expect(sakiko.sessions.first?.summary == sayLine)
        #expect(sakiko.sessions.first?.bubbleSource == .agentSay)

        // 2. Explicit wrong `--connection-id` is STILL rejected with HTTP 409.
        let badParsed = AgentSayParser.parse(
            arguments: ["--bot", "orca:sakiko", "--connection-id", "orca-wrong-gen", "--text", sayLine],
            environment: [:]
        )
        guard case .success(.say(let badArgs)) = badParsed,
              let badPayload = AgentSayPayloadBuilder.encodeEventPayload(args: badArgs, environment: [:], nowMs: baseWall + 500, eventId: "evt-say-bad-conn") else {
            Issue.record("Failed to build bad-conn agent_say payload")
            return
        }
        #expect(badArgs.connectionId == "orca-wrong-gen")
        let badResp = dispatcher.handle(ParsedHTTPRequest(
            method: "POST",
            path: "/event",
            headers: [
                "host": "127.0.0.1:19882",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: badPayload
        ))
        #expect(badResp.statusCode == 409)
    }
}
