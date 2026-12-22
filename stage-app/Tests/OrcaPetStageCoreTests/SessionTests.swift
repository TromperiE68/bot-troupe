import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 EventDecoder & SessionStore Tests")
struct SessionTests {

    // MARK: - Helpers

    private func makeV2Event(
        source: EventSource = .hook,
        harness: HarnessID = .codex,
        eventId: String = "evt-1",
        occurredAtMs: Int64,
        state: AgentEventState = .working,
        sessionId: String? = "sess-1",
        turnId: String? = nil,
        seq: UInt64? = nil,
        activity: BotActivityKind? = nil,
        cwdBasename: String? = nil,
        hostBundle: String? = nil,
        hostPid: Int32? = nil,
        hostStartedAt: Int64? = nil,
        connectionId: String? = nil,
        callId: String? = nil,
        parentSessionId: String? = nil,
        bot: String? = nil,
        displayName: String? = nil,
        outcome: EventOutcome? = nil,
        toolCount: Int? = nil,
        bigTask: Bool? = nil,
        summary: String? = nil
    ) -> Event {
        Event(
            source: source,
            harness: harness,
            eventId: eventId,
            occurredAtMs: occurredAtMs,
            state: state,
            sessionId: sessionId,
            turnId: turnId,
            seq: seq,
            activity: activity,
            cwdBasename: cwdBasename,
            hostBundle: hostBundle,
            hostPid: hostPid,
            hostStartedAt: hostStartedAt,
            connectionId: connectionId,
            callId: callId,
            parentSessionId: parentSessionId,
            bot: bot,
            displayName: displayName,
            outcome: outcome,
            toolCount: toolCount,
            bigTask: bigTask,
            summary: summary
        )
    }

    private func jsonData(_ obj: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private func harness(_ id: HarnessID, in snapshot: Snapshot) throws -> HarnessSnapshot {
        try #require(snapshot.harnesses.first(where: { $0.harness == id }))
    }

    // MARK: - 1. EventDecoder Strict v2 Tests

    @Test("Decoder accepts strict v2 payload and enforces version, type, source, harness, and field strictness")
    func testDecoderStrictV2Validation() throws {
        let nowMs: Int64 = 1_766_179_000_000
        let valid = try jsonData([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "codex",
            "event_id": "evt_ok_1",
            "occurred_at_ms": nowMs,
            "state": "asking",
            "session_id": "sess-alpha",
            "turn_id": "turn-1",
            "seq": 3,
            "activity": "asking",
            "cwd_basename": "sample-project",
            "host_bundle": "com.mitchellh.ghostty",
            "host_pid": 4210,
            "host_started_at": nowMs - 60_000,
            "connection_id": "conn-1",
            "tool_count": 2,
            "big_task": false
        ])

        let decodedPayload = try EventDecoder.decode(valid, provenance: .authenticatedHookHTTP, nowMs: nowMs).get()
        guard case .agentStatus(let decoded) = decodedPayload else {
            Issue.record("Expected agentStatus payload")
            return
        }
        #expect(decoded.protocolVersion == .v2)
        #expect(decoded.hadExplicitEventId)
        #expect(decoded.hadExplicitSessionId)
        #expect(decoded.isEligibleForHandshake)
        #expect(decoded.event.harness == .codex)
        #expect(decoded.event.cwdBasename == "sample-project")

        // Reject unsupported version, float version, boolean version, wrong type, non-canonical harness/state, camelCase.
        let badPayloads: [Data] = [
            Data(#"{"v":3,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":0,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":2.0,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":true,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":2,"type":"sync","source":"orca","harness":"orca","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"claude","event_id":"e1","occurred_at_ms":1000,"state":"working"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"running"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","sessionId":"s1"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","bigTask":true}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","big_task":1}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","seq":-1}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","seq":9007199254740992}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","seq":1.5}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","cwd_basename":"../escape"}"#.utf8),
            Data("{\"v\":2,\"type\":\"agent.status\",\"source\":\"hook\",\"harness\":\"codex\",\"event_id\":\"e1\",\"occurred_at_ms\":1000,\"state\":\"working\",\"cwd_basename\":\"repo\u{202E}txt\"}".utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","session_id":"s1","parent_session_id":"s1"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","state":"asking"}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","host_pid":0}"#.utf8),
            Data(#"{"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e1","occurred_at_ms":1000,"state":"working","tool_count":-2}"#.utf8)
        ]

        for payload in badPayloads {
            let res = EventDecoder.decode(payload, provenance: .authenticatedHookHTTP, nowMs: 1_000)
            if case .success = res {
                Issue.record("Expected failure for invalid v2 payload: \(String(decoding: payload, as: UTF8.self))")
            }
        }
    }

    @Test("Decoder rejects sensitive fields in v2 and forged config/attestation fields in both v1 and v2 without leaking values")
    func testDecoderRejectsSensitiveAndForgedConfigFields() throws {
        let secretSentinel = "SUPER-SECRET-TOKEN-VALUE-999"
        let v2Sensitive = try jsonData([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "codex",
            "event_id": "evt_sec",
            "occurred_at_ms": 1_000,
            "state": "working",
            "prompt": secretSentinel
        ])
        switch EventDecoder.decode(v2Sensitive, provenance: .authenticatedHookHTTP, nowMs: 1_000) {
        case .failure(let err):
            #expect(err == .forbiddenSensitiveField("prompt"))
            #expect(!err.description.contains(secretSentinel))
        case .success:
            Issue.record("v2 payload with prompt must be rejected")
        }

        let v2Cwd = try jsonData([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "codex",
            "event_id": "evt_cwd",
            "occurred_at_ms": 1_000,
            "state": "working",
            "cwd": "/private/example/project"
        ])
        #expect(EventDecoder.decode(v2Cwd, provenance: .authenticatedHookHTTP, nowMs: 1_000) == .failure(.forbiddenSensitiveField("cwd")))

        let forgedKeys: [[String: Any]] = [
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "e1", "occurred_at_ms": 1_000, "state": "working", "ttsSpeakCommand": "say hi"],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "e1", "occurred_at_ms": 1_000, "state": "working", "verified": true],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "e1", "occurred_at_ms": 1_000, "state": "working", "customHostApps": ["com.example.App"]],
            ["v": 1, "bot": "codex", "state": "working", "schema_version": 2],
            ["bot": "codex", "state": "working", "config": ["enabled": false]],
            ["bot": "codex", "state": "working", "hook_written_at_ms": 1],
            ["bot": "codex", "state": "working", "is_authenticated": true]
        ]

        for forged in forgedKeys {
            let data = try jsonData(forged)
            switch EventDecoder.decode(data, provenance: .authenticatedHookHTTP, nowMs: 1_000) {
            case .failure(.forbiddenConfigField):
                break
            default:
                Issue.record("Expected forbiddenConfigField for forged payload")
            }
        }
    }

    @Test("Decoder enforces payload size and JSON nesting depth limits")
    func testDecoderBoundsSizeAndDepth() {
        let oversized = Data(repeating: 0x20, count: EventDecoder.maxPayloadBytes + 1)
        #expect(EventDecoder.decode(oversized) == .failure(.payloadTooLarge))

        let open = String(repeating: "{\"a\":", count: EventDecoder.maxJSONDepth + 2)
        let close = String(repeating: "}", count: EventDecoder.maxJSONDepth + 2)
        let deepData = Data((open + "1" + close).utf8)
        #expect(EventDecoder.decode(deepData) == .failure(.maxDepthExceeded))
    }

    // MARK: - 2. EventDecoder Legacy v1 & Notify Compatibility Tests

    @Test("Decoder adapts legacy v1 aliases, strips sensitive fields, extracts cwd basename, and keeps manual untrusted")
    func testLegacyV1AliasesAndSanitization() throws {
        let nowMs: Int64 = 1_766_179_000_000
        let rawV1 = try jsonData([
            "bot": "claude_code",
            "source": "claude",
            "state": "running",
            "displayName": "Claude\u{202E} Helper",
            "turnId": "turn-legacy-7",
            "hostApp": "com.apple.Terminal",
            "toolName": "edit_file",
            "toolCount": 4,
            "bigTask": true,
            "timestamp": Double(nowMs) / 1000.0,
            "cwd": "/var/folders/example/workspace/my-awesome-repo-with-a-very-long-name/",
            "message": "secret chat text must vanish",
            "last-assistant-message": "secret reply",
            "prompt": "secret prompt",
            "args": ["command": "echo secret"]
        ])

        guard case .success(.agentStatus(let decoded)) = EventDecoder.decode(rawV1, provenance: .authenticatedHookHTTP, nowMs: nowMs) else {
            Issue.record("Expected legacy v1 decode to succeed")
            return
        }

        #expect(decoded.protocolVersion == .v1)
        #expect(!decoded.hadExplicitEventId)
        #expect(!decoded.hadExplicitSessionId)
        #expect(!decoded.isEligibleForHandshake)
        #expect(decoded.event.harness == .claudeCode)
        #expect(decoded.event.state == .working)
        #expect(decoded.event.activity == .coding)
        #expect(decoded.event.turnId == "turn-legacy-7")
        #expect(decoded.event.hostBundle == "com.apple.Terminal")
        #expect(decoded.event.toolCount == 4)
        #expect(decoded.event.bigTask == true)
        #expect(decoded.event.displayName == "Claude Helper")
        #expect(decoded.event.cwdBasename == "my-awesome-repo-with-a-very-long-name")
        #expect(decoded.event.sessionKey.botNamespace == nil)
        #expect(decoded.droppedSensitiveFieldCount >= 4)
        #expect(decoded.event.occurredAtMs == nowMs)

        // Bubble basename sanitizer enforces 24-char cap, strips bidi/slashes/controls, rejects dot segments.
        let bubbleBase = BasenameSanitizer.sanitizeForBubble(decoded.event.cwdBasename)
        #expect(bubbleBase != nil)
        #expect((bubbleBase?.count ?? 0) <= 24)
        #expect(bubbleBase?.hasSuffix("…") == true)
        #expect(BasenameSanitizer.sanitizeForBubble("..") == nil)
        #expect(BasenameSanitizer.sanitizeForBubble(".") == nil)
        #expect(BasenameSanitizer.extractLegacyBasename(fromCwd: "/a/b/../c") == nil)

        // Bare host_app names from legacy notify-stage.sh (not reverse-DNS bundle IDs) are discarded cleanly.
        let bareHost = try jsonData([
            "bot": "dsh",
            "source": "manual",
            "state": "needs_you",
            "host_app": "dsh"
        ])
        guard case .success(.agentStatus(let manualDecoded)) = EventDecoder.decode(bareHost, provenance: .authenticatedHookHTTP, nowMs: nowMs) else {
            Issue.record("Expected manual legacy v1 decode to succeed")
            return
        }
        #expect(manualDecoded.event.harness == .deepseekHarness)
        #expect(manualDecoded.event.state == .waiting)
        #expect(manualDecoded.event.hostBundle == nil)
        #expect(manualDecoded.isManualOrSynthetic)
        #expect(!manualDecoded.isEligibleForHandshake)

        // Unknown bot alias maps to isolated `external`.
        let unknownBot = try jsonData([
            "bot": "mystery-agent",
            "source": "cli",
            "state": "working"
        ])
        guard case .success(.agentStatus(let extDecoded)) = EventDecoder.decode(unknownBot, provenance: .authenticatedHookHTTP, nowMs: nowMs) else {
            Issue.record("Expected unknown legacy bot to map to external")
            return
        }
        #expect(extDecoded.event.harness == .external)
        #expect(extDecoded.event.sessionKey.isIsolatedExternal)

        // Legacy sync and workspace.changed decode cleanly and drop message field.
        let syncData = try jsonData([
            "type": "sync",
            "source": "orca-plugin",
            "focused_bot": "alpha",
            "engaged_bots": ["alpha": Double(nowMs) / 1000.0],
            "bots": [
                ["bot": "alpha", "displayName": "Alpha", "state": "working", "message": "drop me"]
            ]
        ])
        guard case .success(.legacySync(let syncPayload)) = EventDecoder.decode(syncData, provenance: .authenticatedOrcaPlugin, nowMs: nowMs) else {
            Issue.record("Expected legacy sync decode to succeed")
            return
        }
        #expect(syncPayload.source == .orca)
        #expect(syncPayload.focusedBot == "alpha")
        #expect(syncPayload.entries.count == 1)
        #expect(syncPayload.droppedSensitiveFieldCount == 1)

        let wsData = try jsonData([
            "type": "workspace.changed",
            "origin": "orca",
            "bot": "beta",
            "workspace_id": "ws-1"
        ])
        guard case .success(.legacyWorkspaceChanged(let wsPayload)) = EventDecoder.decode(wsData, provenance: .authenticatedOrcaPlugin, nowMs: nowMs) else {
            Issue.record("Expected legacy workspace.changed decode to succeed")
            return
        }
        #expect(wsPayload.source == .orca)
        #expect(wsPayload.bot == "beta")
    }

    // MARK: - 3. Multi-Terminal Concurrency, Urgency Precedence, Badge & Tie-Break

    @Test("Independent multi-terminal sessions aggregate by urgency, badge counts asking+working only, tie-break is deterministic")
    func testMultiTerminalAggregationUrgencyBadgeAndTieBreak() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Three terminals running Codex concurrently with distinct host bindings.
        let ghostty = makeV2Event(harness: .codex, eventId: "e-ghostty", occurredAtMs: t0, state: .working, sessionId: "s-ghostty", activity: .coding, cwdBasename: "alpha-long-repository-name-1234", hostBundle: "com.mitchellh.ghostty", hostPid: 101, hostStartedAt: t0 - 5000)
        let iterm = makeV2Event(harness: .codex, eventId: "e-iterm", occurredAtMs: t0 + 10, state: .working, sessionId: "s-iterm", activity: .running_cmd, cwdBasename: "beta", hostBundle: "com.googlecode.iterm2", hostPid: 102, hostStartedAt: t0 - 4000)
        let term = makeV2Event(harness: .codex, eventId: "e-term", occurredAtMs: t0 - 50, state: .asking, sessionId: "s-term", activity: .asking, cwdBasename: "gamma-workspace-very-long-name-5678", hostBundle: "com.apple.Terminal", hostPid: 103, hostStartedAt: t0 - 3000)

        #expect(store.ingest(event: ghostty).isAccepted)
        #expect(store.ingest(event: iterm).isAccepted)
        let res = store.ingest(event: term)
        #expect(res.isAccepted)

        // Older asking session beats newer working sessions; badge counts all 3.
        let codex = try harness(.codex, in: res.snapshot)
        #expect(codex.urgency == .asking)
        #expect(codex.activeSessionCount == 3)
        #expect(codex.badgeCount == 3)
        #expect(codex.shouldShowBadge)
        #expect(codex.sessions.first?.key.sessionId == "s-term")
        #expect(codex.hostBinding?.bundleId == "com.apple.Terminal")

        // Bubble basename capped at 24 characters with ×3 badge.
        let bubble = store.bubbleProjection(for: .codex, context: SnapshotContext(language: .en))
        #expect(bubble.shouldShowBadge)
        #expect(bubble.badgeLabel == "×3")
        #expect((bubble.sanitizedBasename?.count ?? 0) <= 24)
        #expect(bubble.bubbleText?.contains("×3") == true)
        #expect(bubble.bubbleText?.contains("Needs you") == true)

        // Moving one working session to `failed` and another to `done` leaves `asking` winning and drops badge to 1 (no ×N).
        clock.advance(ms: 1_000)
        let t1 = clock.now().wallMs
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "e-fail", occurredAtMs: t1, state: .failed, sessionId: "s-ghostty")).isAccepted)
        let afterDone = store.ingest(event: makeV2Event(harness: .codex, eventId: "e-done", occurredAtMs: t1, state: .done, sessionId: "s-iterm"))
        let codexAfter = try harness(.codex, in: afterDone.snapshot)
        #expect(codexAfter.urgency == .asking)
        #expect(codexAfter.activeSessionCount == 3)
        #expect(codexAfter.badgeCount == 1)
        #expect(!codexAfter.shouldShowBadge)

        // Same session_id on Claude Code and external remain completely isolated from Codex.
        #expect(store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "e-ghostty", occurredAtMs: t1, state: .working, sessionId: "s-term")).isAccepted)
        #expect(store.ingest(event: makeV2Event(harness: .external, eventId: "e-ghostty", occurredAtMs: t1, state: .failed, sessionId: "s-term")).isAccepted)
        #expect(try harness(.claudeCode, in: store.snapshot()).urgency == .working)
        #expect(try harness(.external, in: store.snapshot()).urgency == .failed)

        // Tie-break: equal urgency + equal timestamp -> lexicographically smaller event_id wins.
        let tieStore = SessionStore(clock: clock)
        let tw = clock.now().wallMs
        #expect(tieStore.ingest(event: makeV2Event(harness: .cursor, eventId: "evt-b", occurredAtMs: tw, state: .working, sessionId: "s-1")).isAccepted)
        #expect(tieStore.ingest(event: makeV2Event(harness: .cursor, eventId: "evt-a", occurredAtMs: tw, state: .working, sessionId: "s-2")).isAccepted)
        let cursor = try harness(.cursor, in: tieStore.snapshot())
        #expect(cursor.sessions.first?.lastEventId == "evt-a")
        #expect(cursor.sessions.first?.key.sessionId == "s-2")
    }

    // MARK: - 4. Orca Split/Merge Projection Only

    @Test("Orca named bots stay isolated internally and split/merge only changes snapshot projection")
    func testOrcaSplitMergeIsProjectionOnly() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let t0 = clock.now().wallMs

        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "o1", occurredAtMs: t0, state: .asking, sessionId: "s-alpha", bot: "alpha", displayName: "Alpha"), provenance: .authenticatedOrcaPlugin).isAccepted)
        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "o2", occurredAtMs: t0 + 10, state: .working, sessionId: "s-beta", bot: "beta", displayName: "Beta"), provenance: .authenticatedOrcaPlugin).isAccepted)

        let splitSnap = try harness(.orca, in: store.snapshot())
        #expect(splitSnap.namedBots.count == 2)
        #expect(splitSnap.badgeCount == 2)
        #expect(splitSnap.urgency == .asking)

        // Collapse to merged view: namedBots empties, underlying sessions stay isolated.
        let mergedSnap = try harness(.orca, in: store.setOrcaSplitNamedBots(false))
        #expect(mergedSnap.namedBots.isEmpty)
        #expect(mergedSnap.sessions.count == 2)
        #expect(mergedSnap.badgeCount == 2)
        #expect(mergedSnap.urgency == .asking)
        #expect(mergedSnap.sessions.contains(where: { $0.key.botNamespace == "alpha" }))
        #expect(mergedSnap.sessions.contains(where: { $0.key.botNamespace == "beta" }))

        // Toggle back to split view: exact same namedBots restored with zero loss.
        let resplitSnap = try harness(.orca, in: store.setOrcaSplitNamedBots(true))
        #expect(resplitSnap.namedBots == splitSnap.namedBots)
        #expect(resplitSnap.sessions == splitSnap.sessions)
    }

    // MARK: - 5. Anonymous Fallback & Never Clearing Known Asking

    @Test("Missing session_id prefers reliable instance identity then anonymous bucket and never clears known asking")
    func testAnonymousFallbackNeverClearsKnownAsking() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Known asking session.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "k1", occurredAtMs: t0, state: .asking, sessionId: "known-s1")).isAccepted)

        // Missing session_id with connection_id beats host_pid/started_at.
        let connRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "a1", occurredAtMs: t0 + 1, state: .working, sessionId: nil, hostPid: 55, hostStartedAt: t0 - 1000, connectionId: "conn-inst"))
        guard case .acceptedActive(let connKey) = connRes.outcome else {
            Issue.record("Expected acceptedActive for connection anonymous key")
            return
        }
        #expect(connKey.sessionId == "anon:conn:conn-inst")

        // Missing session_id and connection_id falls back to host_pid + host_started_at.
        let hostRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "a2", occurredAtMs: t0 + 2, state: .working, sessionId: nil, hostPid: 55, hostStartedAt: t0 - 1000))
        guard case .acceptedActive(let hostKey) = hostRes.outcome else {
            Issue.record("Expected acceptedActive for host anonymous key")
            return
        }
        #expect(hostKey.sessionId == "anon:host:55:\(t0 - 1000)")

        // Anonymous idle/done in anon:default MUST NOT clear known asking session!
        let anonIdle = store.ingest(event: makeV2Event(harness: .codex, eventId: "a3", occurredAtMs: t0 + 5, state: .idle, sessionId: nil))
        guard case .acceptedTerminalClosed(let defaultKey) = anonIdle.outcome else {
            Issue.record("Expected anon:default terminal close")
            return
        }
        #expect(defaultKey.sessionId == SessionKey.defaultAnonymousSessionId)

        let codex = try harness(.codex, in: anonIdle.snapshot)
        #expect(codex.urgency == .asking)
        #expect(codex.sessions.contains(where: { $0.key.sessionId == "known-s1" && $0.urgency == .asking }))
    }

    // MARK: - 6. Handshake Verification & Generation Isolation

    @Test("Handshake accepts only fresh authenticated v2 events matching source and current connection_id")
    func testHandshakeSecurityAndGenerationIsolation() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Isolated external namespace cannot register a handshake.
        #expect(!store.beginPendingHandshake(harness: .external, connectionId: "conn-ext", hookWrittenAtMs: t0))
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-gen1", hookWrittenAtMs: t0))
        #expect(store.connectionSnapshot(for: .codex).state == .pendingHandshake)
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)

        // 1. Manual CLI transport -> rejected handshake.
        let manualRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "h1", occurredAtMs: t0 + 10, state: .working, sessionId: "s1", connectionId: "conn-gen1"), provenance: .manualCLI)
        #expect(manualRes.handshake == .rejectedNotEligible)
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)

        // 2. Unauthenticated -> rejected handshake.
        let unauthRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "h2", occurredAtMs: t0 + 11, state: .working, sessionId: "s1", connectionId: "conn-gen1"), provenance: .unauthenticated)
        #expect(unauthRes.handshake == .rejectedNotEligible)

        // 3. Simulated & replay (both provenance and wire flag) -> rejected handshake.
        let simRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "h3", occurredAtMs: t0 + 12, state: .working, sessionId: "s1", connectionId: "conn-gen1"), provenance: .authenticatedHookHTTP, isSimulated: true)
        #expect(simRes.handshake == .rejectedNotEligible)

        let replayData = try jsonData([
            "v": 2, "type": "agent.status", "source": "hook", "harness": "codex",
            "event_id": "h4", "occurred_at_ms": t0 + 13, "state": "working",
            "session_id": "s1", "connection_id": "conn-gen1", "replay": true
        ])
        let replayRes = store.ingest(data: replayData, provenance: .authenticatedHookHTTP)
        #expect(replayRes.handshake == .rejectedNotEligible)

        // 4. Legacy v1 payload -> rejected handshake (distinct session avoids lateEvent masking).
        let v1Data = try jsonData([
            "bot": "codex", "source": "codex", "state": "working", "session_id": "s-v1", "connection_id": "conn-gen1"
        ])
        let v1Res = store.ingest(data: v1Data, provenance: .authenticatedHookHTTP)
        #expect(v1Res.handshake == .rejectedNotEligible)

        // 5. Source mismatch (`orca` claiming `codex`) -> rejected handshake.
        let mismatchSource = store.ingest(event: makeV2Event(source: .orca, harness: .codex, eventId: "h5", occurredAtMs: t0 + 14, state: .working, sessionId: "s-src", connectionId: "conn-gen1"), provenance: .authenticatedOrcaPlugin)
        #expect(mismatchSource.handshake == .rejectedNotEligible)

        // 6. Wrong connection_id -> rejected at gate before touching sessions or handshake.
        let wrongConn = store.ingest(event: makeV2Event(harness: .codex, eventId: "h6", occurredAtMs: t0 + 15, state: .working, sessionId: "s-conn", connectionId: "conn-wrong"), provenance: .authenticatedHookHTTP)
        #expect(wrongConn.outcome == .rejected(.mismatchedConnectionId))
        #expect(wrongConn.handshake == .rejectedMismatchedConnectionId)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-conn")) == nil)

        // 7. Pre-hook timestamp -> rejected at gate before touching sessions or handshake.
        let preHook = store.ingest(event: makeV2Event(harness: .codex, eventId: "h7", occurredAtMs: t0 - 1, state: .working, sessionId: "s-pre", connectionId: "conn-gen1"), provenance: .authenticatedHookHTTP)
        #expect(preHook.outcome == .rejected(.preHookTimestamp))
        #expect(preHook.handshake == .rejectedPreHookTimestamp)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-pre")) == nil)

        // 8. Rotate to generation 2 -> old generation conn-gen1 is permanently superseded and rejected at gate.
        clock.advance(ms: 1_000)
        let t1 = clock.now().wallMs
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-gen1", hookWrittenAtMs: t1))
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-gen2", hookWrittenAtMs: t1))
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-gen1", hookWrittenAtMs: t1))
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-gen2", hookWrittenAtMs: t1))

        let oldGen = store.ingest(event: makeV2Event(harness: .codex, eventId: "h8", occurredAtMs: t1 + 10, state: .working, sessionId: "s2", connectionId: "conn-gen1"), provenance: .authenticatedHookHTTP)
        #expect(oldGen.outcome == .rejected(.supersededConnectionId))
        #expect(oldGen.handshake == .rejectedSupersededConnectionId)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s2")) == nil)
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)

        // 9. Fresh authenticated v2 event with current conn-gen2 and matching source -> verified!
        let okRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "h9", occurredAtMs: t1 + 20, state: .working, sessionId: "s2", connectionId: "conn-gen2"), provenance: .authenticatedHookHTTP)
        #expect(okRes.outcome == .acceptedActive(SessionKey(harness: .codex, sessionId: "s2")))
        #expect(okRes.handshake == .verified)
        let conn = store.connectionSnapshot(for: .codex)
        #expect(conn.state == .connected)
        #expect(conn.isHandshakeVerified)
        #expect(conn.lastHandshakeAtMs == t1 + 20)

        // 10. Subsequent valid event refreshes lastEventAtMs without changing handshake timestamp.
        let refreshRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "h10", occurredAtMs: t1 + 50, state: .working, sessionId: "s2", connectionId: "conn-gen2"), provenance: .authenticatedHookHTTP)
        #expect(refreshRes.handshake == .refreshed)
        #expect(store.connectionSnapshot(for: .codex).lastEventAtMs == t1 + 50)
        #expect(store.connectionSnapshot(for: .codex).lastHandshakeAtMs == t1 + 20)
    }

    // MARK: - 7. Nested Folding, 500ms Buffer, Late Merge & Same-Directory Non-Swallowing

    @Test("Nested folding requires confirmed parent, buffers 500ms, performs late merge, and never swallows same-cwd peers")
    func testNestedFoldingBufferLateMergeAndSameCwd() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Case A: Child arrives before parent -> buffered inside 500ms, hidden from standalone Codex.
        let childEarly = store.ingest(event: makeV2Event(harness: .codex, eventId: "c1", occurredAtMs: t0, state: .working, sessionId: "codex-child-1", cwdBasename: "shared-repo", parentSessionId: "orca-parent-1"))
        guard case .acceptedBufferedPendingParent = childEarly.outcome else {
            Issue.record("Expected child to enter 500ms buffer")
            return
        }
        #expect(store.pendingBufferedCount() == 1)
        #expect(try harness(.codex, in: childEarly.snapshot).activeSessionCount == 0)

        // Update inside buffer does NOT extend deadline; parent arriving at +300ms folds immediately without flashing.
        clock.advance(ms: 300)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "c2", occurredAtMs: clock.now().wallMs, state: .asking, sessionId: "codex-child-1", parentSessionId: "orca-parent-1")).isAccepted)
        let parentKey = SessionKey(harness: .orca, sessionId: "orca-parent-1", botNamespace: "alpha")
        let parentRes = store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "p1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "orca-parent-1", cwdBasename: "shared-repo", bot: "alpha"), provenance: .authenticatedOrcaPlugin)
        #expect(parentRes.foldedCountChanged == 1)
        #expect(store.pendingBufferedCount() == 0)
        #expect(try harness(.codex, in: parentRes.snapshot).activeSessionCount == 0)
        #expect(store.foldedChildren(for: parentKey).count == 1)

        // Case B: Unrelated Codex session sharing the SAME cwd_basename WITHOUT parent_session_id MUST NOT be swallowed.
        let sameDirRes = store.ingest(event: makeV2Event(harness: .codex, eventId: "peer-1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "codex-peer", cwdBasename: "shared-repo"))
        guard case .acceptedActive = sameDirRes.outcome else {
            Issue.record("Same-directory peer without parent_session_id must stay standalone")
            return
        }
        #expect(try harness(.codex, in: sameDirRes.snapshot).activeSessionCount == 1)

        // Case C: Child promoted after 500ms buffer, then late parent arrives at +800ms -> late merge folds it!
        let lateChild = store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "lc1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "cc-child-late", parentSessionId: "orca-parent-late"))
        guard case .acceptedBufferedPendingParent = lateChild.outcome else {
            Issue.record("Expected late child to buffer")
            return
        }
        clock.advance(ms: 500)
        let sweepReport = store.sweep()
        #expect(sweepReport.promotedBufferedChildren == 1)
        #expect(try harness(.claudeCode, in: sweepReport.snapshot).activeSessionCount == 1)

        clock.advance(ms: 300)
        let lateParentRes = store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "lp1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "orca-parent-late", bot: "beta"), provenance: .authenticatedOrcaPlugin)
        #expect(lateParentRes.foldedCountChanged == 1)
        #expect(try harness(.claudeCode, in: lateParentRes.snapshot).activeSessionCount == 0)
        #expect(store.foldedChildren(for: SessionKey(harness: .orca, sessionId: "orca-parent-late", botNamespace: "beta")).count == 1)

        // Case D: Cross-harness non-Orca parent_session_id collision does NOT swallow unrelated harness.
        #expect(store.ingest(event: makeV2Event(harness: .geminiCLI, eventId: "g1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "non-orca-id")).isAccepted)
        let cross = store.ingest(event: makeV2Event(harness: .openCode, eventId: "oc1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "oc-1", parentSessionId: "non-orca-id"))
        clock.advance(ms: 500)
        let crossSweep = store.sweep()
        #expect(try harness(.openCode, in: crossSweep.snapshot).activeSessionCount == 1)
        _ = cross

        // Case E: Ambiguous Orca parent (two bots share same session_id, child omits bot) does NOT fold.
        let now = clock.now().wallMs
        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "ap1", occurredAtMs: now, state: .working, sessionId: "dup-parent", bot: "bot-a"), provenance: .authenticatedOrcaPlugin).isAccepted)
        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "ap2", occurredAtMs: now, state: .working, sessionId: "dup-parent", bot: "bot-b"), provenance: .authenticatedOrcaPlugin).isAccepted)
        let ambig = store.ingest(event: makeV2Event(harness: .cursor, eventId: "ac1", occurredAtMs: now, state: .working, sessionId: "cur-child", parentSessionId: "dup-parent"))
        clock.advance(ms: 500)
        let ambigSweep = store.sweep()
        #expect(try harness(.cursor, in: ambigSweep.snapshot).activeSessionCount == 1)
        _ = ambig
    }

    // MARK: - 8. Sync, Handoff & Speech Never Overwrite Asking + Activity Override

    @Test("Sync, handoff, and speech overlays never overwrite asking; activity and host binding merge cleanly")
    func testSyncHandoffSpeechAndActivityOverride() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        let orcaKey = SessionKey(harness: .orca, sessionId: "orca-ask", botNamespace: "alpha")
        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "oa1", occurredAtMs: t0, state: .asking, sessionId: "orca-ask", activity: .asking, bot: "alpha"), provenance: .authenticatedOrcaPlugin).isAccepted)

        // Sync attempting to downgrade alpha to working/done/idle OR omitting alpha leaves asking intact.
        let afterSync = store.applySync(LegacySyncPayload(
            source: .orca,
            focusedBot: "beta",
            focusedBotProvided: true,
            entries: [
                LegacySyncEntry(bot: "alpha", state: .done, occurredAtMs: t0 + 100),
                LegacySyncEntry(bot: "beta", state: .working, occurredAtMs: t0 + 100)
            ],
            occurredAtMs: t0 + 100
        ))
        #expect(store.sessionSnapshot(for: orcaKey)?.urgency == .asking)
        #expect(try harness(.orca, in: afterSync).urgency == .asking)

        let afterOmitSync = store.applySync(LegacySyncPayload(source: .orca, entries: [], occurredAtMs: t0 + 200))
        #expect(store.sessionSnapshot(for: orcaKey)?.urgency == .asking)
        #expect(try harness(.orca, in: afterOmitSync).urgency == .asking)

        // Handoff/interaction does not alter asking.
        let afterHandoff = store.applyHandoff(id: "ix-1", fromBot: "alpha", toBot: "beta", kind: .handoff, summary: "Passing task")
        #expect(afterHandoff.activeInteractions.count == 1)
        #expect(store.sessionSnapshot(for: orcaKey)?.urgency == .asking)

        // Speech overlay is suppressed while asking and becomes active once asking resolves.
        _ = store.applySpeechOverlay(target: .harness(.orca), isSpeaking: true, utteranceId: "u1", durationMs: 10_000)
        #expect(store.speechOverlay(for: .harness(.orca))?.suppressedByAsking == true)
        #expect(store.bubbleProjection(for: .orca).speechSuppressedByAsking)
        #expect(!store.bubbleProjection(for: .orca).speechOverlayActive)

        #expect(store.ingest(event: makeV2Event(source: .orca, harness: .orca, eventId: "oa2", occurredAtMs: t0 + 300, state: .working, sessionId: "orca-ask", activity: .coding, bot: "alpha"), provenance: .authenticatedOrcaPlugin).isAccepted)
        #expect(store.speechOverlay(for: .harness(.orca))?.suppressedByAsking == false)
        #expect(store.bubbleProjection(for: .orca).speechOverlayActive)

        // Activity override and monotonic tool count within same turn; omitting PID replaces exactPID with clean bundleOnly (no stale PID carryover).
        let key = SessionKey(harness: .codex, sessionId: "s-act")
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "act1", occurredAtMs: t0, state: .working, sessionId: "s-act", turnId: "t1", seq: 1, activity: .thinking, hostBundle: "com.mitchellh.ghostty", hostPid: 200, hostStartedAt: t0 - 1000, toolCount: 3)).isAccepted)
        #expect(store.sessionSnapshot(for: key)?.hostBinding?.confidence == .exactPID)
        #expect(store.sessionSnapshot(for: key)?.hostBinding?.pid == 200)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "act2", occurredAtMs: t0 + 10, state: .working, sessionId: "s-act", turnId: "t1", seq: 2, activity: .coding, hostBundle: "com.mitchellh.ghostty", toolCount: 2)).isAccepted)
        let rec = try #require(store.sessionSnapshot(for: key))
        #expect(rec.activity == .coding)
        #expect(rec.hostBinding?.confidence == .bundleOnly)
        #expect(rec.hostBinding?.pid == nil)
        #expect(rec.hostBinding?.startedAtMs == nil)

        // Big task completion defaults activity to `.proud`.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "act3", occurredAtMs: t0 + 20, state: .done, sessionId: "s-act", turnId: "t1", seq: 3, bigTask: true)).isAccepted)
        #expect(store.sessionSnapshot(for: key)?.activity == .proud)
    }

    // MARK: - 9. Dedup, 2s Fingerprint, Seq Ordering, Old-Turn End, Resurrection & Clock Skew

    @Test("Rejects duplicate event_id (600s), missing-id fingerprint (2s), out-of-order seq, old-turn end, resurrection, future >30s, and stale >600s")
    func testDedupFingerprintOrderingResurrectionAndSkew() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Future skew > 30s rejected; +30s accepted.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "fut", occurredAtMs: t0 + 30_001, state: .working)).outcome == .rejected(.futureTimestamp))
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ok-fut", occurredAtMs: t0 + 30_000, state: .working, sessionId: "s-fut")).isAccepted)

        // Stale > 600s rejected.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "stale", occurredAtMs: t0 - 600_001, state: .working)).outcome == .rejected(.expiredOnIngest))

        // Duplicate explicit event_id rejected for 600s without refreshing TTL.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "dup-1", occurredAtMs: t0, state: .working, sessionId: "s-dup", turnId: "t1", seq: 5)).isAccepted)
        clock.advance(ms: 100_000)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "dup-1", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "s-dup", turnId: "t1", seq: 6)).outcome == .rejected(.duplicateEventId))
        let rem = try #require(store.remainingTTLMs(for: SessionKey(harness: .codex, sessionId: "s-dup")))
        #expect(rem == 80_000)

        // Missing event_id uses 2s stable fingerprint dedup (even if timestamp differs).
        let now1 = clock.now().wallMs
        let fp1 = try jsonData(["bot": "gemini", "source": "gemini", "state": "working", "session_id": "s-fp", "timestamp": Double(now1) / 1000.0])
        #expect(store.ingest(data: fp1).isAccepted)
        clock.advance(ms: 1_500)
        let now2 = clock.now().wallMs
        let fp2 = try jsonData(["bot": "gemini", "source": "gemini", "state": "working", "session_id": "s-fp", "timestamp": Double(now2) / 1000.0])
        #expect(store.ingest(data: fp2).outcome == .rejected(.duplicateFingerprint))
        // Different activity within 2s has distinct fingerprint -> accepted.
        let fpDiff = try jsonData(["bot": "gemini", "source": "gemini", "state": "working", "activity": "reading", "session_id": "s-fp", "timestamp": Double(now2) / 1000.0])
        #expect(store.ingest(data: fpDiff).isAccepted)
        // Same payload after 2s window expires -> accepted.
        clock.advance(ms: 2_100)
        let now3 = clock.now().wallMs
        let fp3 = try jsonData(["bot": "gemini", "source": "gemini", "state": "working", "session_id": "s-fp", "timestamp": Double(now3) / 1000.0])
        #expect(store.ingest(data: fp3).isAccepted)

        // seq out-of-order rejected; old turn end rejected without closing active turn.
        let sOrd = SessionKey(harness: .codex, sessionId: "s-ord")
        let tOrd = clock.now().wallMs
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-1", occurredAtMs: tOrd, state: .working, sessionId: "s-ord", turnId: "turn-2", seq: 10)).isAccepted)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-2", occurredAtMs: tOrd + 10, state: .working, sessionId: "s-ord", turnId: "turn-2", seq: 9)).outcome == .rejected(.outOfOrderSeq))
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-old-end", occurredAtMs: tOrd + 20, state: .done, sessionId: "s-ord", turnId: "turn-1", seq: 99)).outcome == .rejected(.oldTurnEnded))
        #expect(store.sessionSnapshot(for: sOrd)?.urgency == .working)
        #expect(store.sessionSnapshot(for: sOrd)?.turnId == "turn-2")

        // Terminal resurrection blocked both during 6s done window (even with higher seq!) and after expiry via tombstone.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-done", occurredAtMs: tOrd + 30, state: .done, sessionId: "s-ord", turnId: "turn-2", seq: 11)).isAccepted)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-revive-1", occurredAtMs: tOrd + 40, state: .working, sessionId: "s-ord", turnId: "turn-2", seq: 12)).outcome == .rejected(.terminalResurrection))
        clock.advance(ms: 10_000)
        _ = store.sweep()
        #expect(store.sessionSnapshot(for: sOrd) == nil)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-revive-2", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "s-ord", turnId: "turn-2", seq: 13)).outcome == .rejected(.terminalResurrection))

        // Brand-new turn_id in the same session IS accepted after previous turn terminated.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ord-turn3", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "s-ord", turnId: "turn-3", seq: 1)).isAccepted)
        #expect(store.sessionSnapshot(for: sOrd)?.turnId == "turn-3")

        // Same-turn done -> explicit idle still closes cleanly during the 6s display window.
        let sIdle = SessionKey(harness: .codex, sessionId: "s-done-idle")
        let tIdle = clock.now().wallMs
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "di-1", occurredAtMs: tIdle, state: .done, sessionId: "s-done-idle", turnId: "turn-x", seq: 1)).isAccepted)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "di-2", occurredAtMs: tIdle + 10, state: .idle, sessionId: "s-done-idle", turnId: "turn-x", seq: 2)).outcome == .acceptedTerminalClosed(sIdle))
        #expect(store.sessionSnapshot(for: sIdle) == nil)
    }

    // MARK: - 10. Sleep Clock, Transport Age Deduction, Wake & Disconnect

    @Test("Sleep-advancing clock deducts transport age, expires overdue TTLs on wake, ignores NTP wall rollback, and disconnects cleanly")
    func testSleepClockTransportAgeWakeAndDisconnect() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Event arriving 100s late starts with only 80s remaining TTL (180s - 100s).
        let delayedWork = makeV2Event(harness: .codex, eventId: "dw1", occurredAtMs: t0 - 100_000, state: .working, sessionId: "s-delay")
        #expect(store.ingest(event: delayedWork).isAccepted)
        #expect(store.remainingTTLMs(for: SessionKey(harness: .codex, sessionId: "s-delay")) == 80_000)

        // Done arriving 10s late (> 6s TTL) closes active working session immediately without flashing stale done.
        #expect(store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "cw1", occurredAtMs: t0 - 30_000, state: .working, sessionId: "s-cc")).isAccepted)
        let expDone = store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "cd1", occurredAtMs: t0 - 10_000, state: .done, sessionId: "s-cc"))
        #expect(expDone.outcome == .acceptedExpiredTerminal(SessionKey(harness: .claudeCode, sessionId: "s-cc")))
        #expect(store.sessionSnapshot(for: SessionKey(harness: .claudeCode, sessionId: "s-cc")) == nil)

        // Asking session survives 200s sleep while working expires on wake().
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ask1", occurredAtMs: t0, state: .asking, sessionId: "s-ask")).isAccepted)
        clock.sleep(ms: 200_000)
        let wake1 = store.wake()
        #expect(wake1.detectedSleepGap)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-delay")) == nil)
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-ask"))?.urgency == .asking)

        // Backward NTP wall-clock jump does NOT extend continuous-clock TTL.
        clock.jumpWallClock(toMs: t0 - 500_000)
        #expect(store.remainingTTLMs(for: SessionKey(harness: .codex, sessionId: "s-ask")) == 400_000)

        // Further 410s sleep expires asking and prunes 600s dedup/tombstones.
        clock.sleep(ms: 410_000)
        let wake2 = store.wake()
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-ask")) == nil)
        #expect(wake2.prunedDedupEntries >= 1)
        #expect(wake2.prunedTombstones >= 1)

        // Disconnect clears sessions, rejects stale pre-disconnect retries, and supersedes connection ID.
        clock.jumpWallClock(toMs: t0 + 1_000_000)
        let td = clock.now().wallMs
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-live", hookWrittenAtMs: td))
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "live-1", occurredAtMs: td + 5, state: .asking, sessionId: "s-live", connectionId: "conn-live")).handshake == .verified)
        let discSnap = store.disconnect(harness: .codex)
        #expect(try harness(.codex, in: discSnap).activeSessionCount == 0)
        #expect(store.connectionSnapshot(for: .codex).state == .notConnected)
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "pre-disc", occurredAtMs: td - 50, state: .working, sessionId: "s-live")).outcome == .rejected(.disconnected))
    }

    // MARK: - 11. Full Table (512 Active), Dedup & Tombstone Bounds (4096) & Concurrency

    @Test("Full active table (512) rejects new sessions without evicting asking; dedup and tombstone caps stay bounded")
    func testCapacityAndBoundedCaches() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Fill 512 slots: 1 asking + 511 working.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "ask-keep", occurredAtMs: t0, state: .asking, sessionId: "s-ask-anchor")).isAccepted)
        for i in 1..<512 {
            let res = store.ingest(event: makeV2Event(harness: .codex, eventId: "fill-\(i)", occurredAtMs: t0, state: .working, sessionId: "s-\(i)"))
            #expect(res.isAccepted)
        }
        #expect(store.metrics().activeSessionCount == 512)

        // 513th new session is rejected; asking anchor stays intact.
        let overflow = store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "overflow", occurredAtMs: t0, state: .working, sessionId: "s-513"))
        #expect(overflow.outcome == .rejected(.capacityExceeded))
        #expect(store.sessionSnapshot(for: SessionKey(harness: .codex, sessionId: "s-ask-anchor"))?.urgency == .asking)

        // Updating an existing session while table is full succeeds.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "upd-1", occurredAtMs: t0 + 10, state: .working, sessionId: "s-1", activity: .coding)).isAccepted)

        // Close one session via idle -> opens 1 slot for s-513.
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "close-1", occurredAtMs: t0 + 20, state: .idle, sessionId: "s-1")).isAccepted)
        #expect(store.ingest(event: makeV2Event(harness: .claudeCode, eventId: "overflow-retry", occurredAtMs: t0 + 30, state: .working, sessionId: "s-513")).isAccepted)
        #expect(store.metrics().activeSessionCount == 512)

        // Bounded dedup (1024/harness, 4096 total) and tombstone (4096 combined) caches.
        let cacheStore = SessionStore(clock: clock)
        let tc = clock.now().wallMs
        for h in HarnessID.sevenTools {
            for i in 0..<700 {
                #expect(cacheStore.ingest(event: makeV2Event(harness: h, eventId: "d-\(i)", occurredAtMs: tc, state: .idle, sessionId: "ts-\(h.rawValue)-\(i)")).isAccepted)
            }
        }
        let m = cacheStore.metrics()
        #expect(m.dedupEntryCount <= 4096)
        #expect((m.sessionTombstoneCount + m.turnTombstoneCount) <= 4096)
    }

    @Test("Periodic sweep timer expires overdue sessions cleanly and stops without leaks")
    func testPeriodicSweepTimer() {
        let clock = ManualSessionClock()
        let notified = DispatchSemaphore(value: 0)
        let store = SessionStore(clock: clock, callbackQueue: DispatchQueue(label: "test.sweep.cb")) { snap in
            if snap.totalActiveSessions == 0 {
                notified.signal()
            }
        }
        defer { store.stopPeriodicSweep() }

        let t0 = clock.now().wallMs
        #expect(store.ingest(event: makeV2Event(harness: .codex, eventId: "tm-1", occurredAtMs: t0, state: .done, sessionId: "s-tm")).isAccepted)
        store.startPeriodicSweep(intervalSec: 0.1)
        clock.advance(ms: 7_000)

        let waitResult = notified.wait(timeout: .now() + 2.0)
        #expect(waitResult == .success)
        #expect(store.metrics().activeSessionCount == 0)
    }

    @Test("Concurrent ingestion across threads preserves serial consistency and exact counts")
    func testConcurrentMultiThreadIngest() {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        DispatchQueue.concurrentPerform(iterations: 64) { idx in
            let ev = makeV2Event(
                harness: idx % 2 == 0 ? .codex : .claudeCode,
                eventId: "conc-\(idx)",
                occurredAtMs: t0 + Int64(idx),
                state: idx == 0 ? .asking : .working,
                sessionId: "conc-sess-\(idx)"
            )
            _ = store.ingest(event: ev)
        }

        let snap = store.snapshot()
        #expect(snap.totalActiveSessions == 64)
        #expect(snap.totalBadgeCount == 64)
        #expect(snap.hasAnyAsking)
        #expect(store.metrics().activeSessionCount == 64)
    }

    // MARK: - 12. Generation Isolation, Reconnect, ID Reuse & Stale Host Binding Regressions

    @Test("Stale and mismatched connection_id arriving before or after current generation has zero side effects")
    func testStaleGenerationBeforeAndAfterHasZeroSideEffects() throws {
        let clock = ManualSessionClock()
        let counter = CallbackCounter()
        let cbQueue = DispatchQueue(label: "test.gen.isolation")
        let store = SessionStore(clock: clock, callbackQueue: cbQueue) { _ in
            counter.increment()
        }
        let t0 = clock.now().wallMs

        // Start generation 1 then rotate to generation 2 (conn-1 retired, conn-2 active).
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-1", hookWrittenAtMs: t0))
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "orca-1", hookWrittenAtMs: t0))
        clock.advance(ms: 1_000)
        let t1 = clock.now().wallMs
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-2", hookWrittenAtMs: t1))
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "orca-2", hookWrittenAtMs: t1))
        #expect(store.currentConnectionId(for: .codex) == "conn-2")
        #expect(store.currentGeneration(for: .codex) == 2)
        #expect(store.isConnectionIdSuperseded("conn-1", for: .codex))
        #expect(!store.isConnectionIdSuperseded("conn-2", for: .codex))

        // Active Orca parent in current generation orca-2.
        let orcaParentKey = SessionKey(harness: .orca, sessionId: "orca-p1", botNamespace: "alpha")
        #expect(store.ingest(
            event: makeV2Event(source: .orca, harness: .orca, eventId: "op-1", occurredAtMs: t1 + 10, state: .working, sessionId: "orca-p1", connectionId: "orca-2", bot: "alpha"),
            provenance: .authenticatedOrcaPlugin
        ).handshake == .verified)
        cbQueue.sync {}
        let cbAfterOrca = counter.value

        // A. Stale conn-1 arrives FIRST (reusing event_id "shared-evt" and session_id "s-shared", plus parent_session_id).
        let staleFirst = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "shared-evt", occurredAtMs: t1 + 20, state: .asking, sessionId: "s-shared", turnId: "t-shared", seq: 50, hostBundle: "com.apple.Terminal", hostPid: 999, hostStartedAt: t1 - 5_000, connectionId: "conn-1", parentSessionId: "orca-p1"),
            provenance: .authenticatedHookHTTP
        )
        #expect(staleFirst.outcome == .rejected(.supersededConnectionId))
        #expect(staleFirst.handshake == .rejectedSupersededConnectionId)
        #expect(try harness(.codex, in: staleFirst.snapshot).activeSessionCount == 0)
        #expect(store.foldedChildren(for: orcaParentKey).isEmpty)
        #expect(store.pendingBufferedCount() == 0)
        #expect(store.metrics().dedupEntryCount == 1) // Only op-1.
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)

        // Mismatched explicit generation conn-other arriving first also leaves zero trace.
        let mismatchFirst = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "shared-evt", occurredAtMs: t1 + 25, state: .idle, sessionId: "s-shared", turnId: "t-shared", connectionId: "conn-other"),
            provenance: .authenticatedHookHTTP
        )
        #expect(mismatchFirst.outcome == .rejected(.mismatchedConnectionId))
        #expect(mismatchFirst.handshake == .rejectedMismatchedConnectionId)
        #expect(store.metrics().sessionTombstoneCount == 0)
        #expect(store.metrics().turnTombstoneCount == 0)
        cbQueue.sync {}
        #expect(counter.value == cbAfterOrca)

        // Stale Orca generation orca-1 cannot create parent or swallow a buffered current-gen codex child.
        let bufferedChild = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "child-buf", occurredAtMs: t1 + 30, state: .working, sessionId: "c-buf", connectionId: "conn-2", parentSessionId: "orca-p-stale"),
            provenance: .authenticatedHookHTTP
        )
        guard case .acceptedBufferedPendingParent = bufferedChild.outcome else {
            Issue.record("Expected buffered child awaiting parent")
            return
        }
        #expect(bufferedChild.handshake == .verified)
        let staleParent = store.ingest(
            event: makeV2Event(source: .orca, harness: .orca, eventId: "op-stale", occurredAtMs: t1 + 35, state: .working, sessionId: "orca-p-stale", connectionId: "orca-1", bot: "beta"),
            provenance: .authenticatedOrcaPlugin
        )
        #expect(staleParent.outcome == .rejected(.supersededConnectionId))
        #expect(store.pendingBufferedCount() == 1)
        #expect(try harness(.orca, in: staleParent.snapshot).namedBots.count == 1)

        // B. Current conn-2 reuses exact same event_id "shared-evt" and session_id "s-shared" cleanly.
        let currentKey = SessionKey(harness: .codex, sessionId: "s-shared")
        let currentRes = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "shared-evt", occurredAtMs: t1 + 40, state: .asking, sessionId: "s-shared", turnId: "t-shared", seq: 2, cwdBasename: "live-repo", hostBundle: "com.mitchellh.ghostty", hostPid: 420, hostStartedAt: t1 - 2_000, connectionId: "conn-2"),
            provenance: .authenticatedHookHTTP
        )
        #expect(currentRes.outcome == .acceptedActive(currentKey))
        #expect(currentRes.handshake == .refreshed)
        let beforeLastEvent = store.connectionSnapshot(for: .codex).lastEventAtMs
        let beforeTTL = try #require(store.remainingTTLMs(for: currentKey))
        cbQueue.sync {}
        let cbBeforeLateStale = counter.value

        // C. Stale conn-1 arrives AFTER current conn-2 with higher seq, newer timestamp, idle/done/asking/parent.
        clock.advance(ms: 10_000)
        let t2 = clock.now().wallMs
        let staleLateIdle = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "late-stale-idle", occurredAtMs: t2, state: .idle, sessionId: "s-shared", turnId: "t-shared", seq: 99, connectionId: "conn-1"),
            provenance: .authenticatedHookHTTP
        )
        #expect(staleLateIdle.outcome == .rejected(.supersededConnectionId))
        #expect(staleLateIdle.handshake == .rejectedSupersededConnectionId)

        let staleLateAsk = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "late-stale-ask", occurredAtMs: t2, state: .working, sessionId: "s-shared", turnId: "t-new", seq: 100, hostBundle: "com.apple.Terminal", hostPid: 777, hostStartedAt: t2 - 1_000, connectionId: "conn-1", parentSessionId: "orca-p1"),
            provenance: .authenticatedHookHTTP
        )
        #expect(staleLateAsk.outcome == .rejected(.supersededConnectionId))

        // Verify current session state, seq, TTL, hostBinding, counts, handshake, nesting, and callbacks are untouched.
        let snapAfter = try #require(store.sessionSnapshot(for: currentKey))
        #expect(snapAfter.urgency == .asking)
        #expect(snapAfter.seq == 2)
        #expect(snapAfter.turnId == "t-shared")
        #expect(snapAfter.hostBinding?.bundleId == "com.mitchellh.ghostty")
        #expect(snapAfter.hostBinding?.pid == 420)
        #expect(store.connectionSnapshot(for: .codex).lastEventAtMs == beforeLastEvent)
        #expect(store.remainingTTLMs(for: currentKey) == beforeTTL - 10_000)
        #expect(store.foldedChildren(for: orcaParentKey).isEmpty)
        cbQueue.sync {}
        #expect(counter.value == cbBeforeLateStale)
    }

    @Test("Connectionless v2 is rejected while legacy v1 is isolated without impersonating verified state")
    func testMissingConnectionIdLegacyIsolation() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-cur", hookWrittenAtMs: t0))
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "orca-cur", hookWrittenAtMs: t0))
        let orcaParent = SessionKey(harness: .orca, sessionId: "orca-parent", botNamespace: "alpha")
        #expect(store.ingest(
            event: makeV2Event(source: .orca, harness: .orca, eventId: "op", occurredAtMs: t0 + 1, state: .working, sessionId: "orca-parent", connectionId: "orca-cur", bot: "alpha"),
            provenance: .authenticatedOrcaPlugin
        ).handshake == .verified)

        // v2 missing connection_id is rejected while current generation is known.
        let v2NoConn = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "v2-no-conn", occurredAtMs: t0 + 10, state: .asking, sessionId: "s-1", connectionId: nil),
            provenance: .authenticatedHookHTTP
        )
        #expect(v2NoConn.outcome == .rejected(.missingConnectionId))
        #expect(v2NoConn.handshake == .rejectedMissingConnectionId)
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)

        // Legacy v1 missing connection_id runs in an isolated legacy lane and never verifies handshake or folds under verified parent.
        let legacyData = try jsonData([
            "bot": "codex",
            "source": "codex",
            "event_id": "dup-id",
            "state": "asking",
            "session_id": "s-1",
            "parent_session_id": "orca-parent",
            "timestamp": Double(t0 + 20) / 1000.0
        ])
        let legacyRes = store.ingest(data: legacyData, provenance: .authenticatedHookHTTP)
        guard case .acceptedActive(let legacyKey) = legacyRes.outcome else {
            Issue.record("Expected legacy v1 event to land in isolated active lane")
            return
        }
        #expect(legacyKey.sessionId == "legacy:s-1")
        #expect(legacyRes.handshake == .rejectedNotEligible)
        #expect(!store.connectionSnapshot(for: .codex).isHandshakeVerified)
        #expect(store.foldedChildren(for: orcaParent).isEmpty)
        #expect(store.pendingBufferedCount() == 0)

        // Current generation conn-cur reusing event_id "dup-id" and session_id "s-1" succeeds and verifies handshake.
        let verifiedKey = SessionKey(harness: .codex, sessionId: "s-1")
        let curRes = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "dup-id", occurredAtMs: t0 + 30, state: .asking, sessionId: "s-1", hostBundle: "com.mitchellh.ghostty", hostPid: 300, hostStartedAt: t0 - 1_000, connectionId: "conn-cur"),
            provenance: .authenticatedHookHTTP
        )
        #expect(curRes.outcome == .acceptedActive(verifiedKey))
        #expect(curRes.handshake == .verified)

        // Legacy v1 idle for "s-1" only closes legacy:s-1 and leaves verified conn-cur s-1 intact.
        let legacyIdle = try jsonData([
            "bot": "codex",
            "source": "codex",
            "event_id": "leg-idle",
            "state": "idle",
            "session_id": "s-1",
            "timestamp": Double(t0 + 40) / 1000.0
        ])
        let idleRes = store.ingest(data: legacyIdle, provenance: .authenticatedHookHTTP)
        #expect(idleRes.outcome == .acceptedTerminalClosed(legacyKey))
        #expect(store.sessionSnapshot(for: verifiedKey)?.urgency == .asking)
        #expect(store.sessionSnapshot(for: verifiedKey)?.hostBinding?.pid == 300)

        // Unauthenticated/simulated sync never mutates focusedOrcaBot or generation-bound Orca session.
        _ = store.applySync(LegacySyncPayload(
            source: .orca,
            focusedBot: "spoofed",
            focusedBotProvided: true,
            entries: [LegacySyncEntry(bot: "alpha", state: .done, sessionId: "orca-parent", occurredAtMs: t0 + 50)],
            occurredAtMs: t0 + 50,
            isSimulated: false,
            provenance: .unauthenticated
        ))
        #expect(store.focusedBotForOrca() == nil)
        #expect(store.sessionSnapshot(for: orcaParent)?.urgency == .working)

        // Authenticated Orca sync also cannot overwrite or prune a generation-bound Orca session.
        _ = store.applySync(LegacySyncPayload(
            source: .orca,
            entries: [LegacySyncEntry(bot: "alpha", state: .done, sessionId: "orca-parent", occurredAtMs: t0 + 60)],
            occurredAtMs: t0 + 60,
            provenance: .authenticatedOrcaPlugin
        ))
        #expect(store.sessionSnapshot(for: orcaParent)?.urgency == .working)
    }

    @Test("Disconnect and reconnect retire old connection IDs, block reused connection IDs, and allow fresh generation ID reuse")
    func testDisconnectReconnectAndReusedIds() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-r1", hookWrittenAtMs: t0))
        let sKey = SessionKey(harness: .codex, sessionId: "s-reuse")
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "evt-reuse", occurredAtMs: t0 + 10, state: .asking, sessionId: "s-reuse", turnId: "turn-reuse", seq: 5, hostBundle: "com.mitchellh.ghostty", hostPid: 500, hostStartedAt: t0 - 5_000, connectionId: "conn-r1"),
            provenance: .authenticatedHookHTTP
        ).handshake == .verified)
        _ = store.applySpeechOverlay(target: .harness(.codex), isSpeaking: true, utteranceId: "u-old")

        // Disconnect retires conn-r1 and clears session + overlay.
        _ = store.disconnect(harness: .codex)
        #expect(store.sessionSnapshot(for: sKey) == nil)
        #expect(store.speechOverlay(for: .harness(.codex)) == nil)
        #expect(store.isConnectionIdSuperseded("conn-r1", for: .codex))
        #expect(store.currentConnectionId(for: .codex) == nil)

        // Post-disconnect events using retired conn-r1 (even with newer timestamp) or unregistered conn-rogue are rejected.
        clock.advance(ms: 500)
        let t1 = clock.now().wallMs
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "post-r1", occurredAtMs: t1 + 100, state: .working, sessionId: "s-reuse", connectionId: "conn-r1"),
            provenance: .authenticatedHookHTTP
        ).outcome == .rejected(.supersededConnectionId))
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "post-rogue", occurredAtMs: t1 + 100, state: .working, sessionId: "s-reuse", connectionId: "conn-rogue"),
            provenance: .authenticatedHookHTTP
        ).outcome == .rejected(.disconnected))

        // Reusing retired conn-r1 is rejected; reconnecting with fresh conn-r2 in the same millisecond works and allows reusing session_id/event_id/turn_id.
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-r1", hookWrittenAtMs: t1))
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-r2", hookWrittenAtMs: t1))
        let preHookR2 = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "evt-reuse", occurredAtMs: t1 - 1, state: .working, sessionId: "s-reuse", turnId: "turn-reuse", connectionId: "conn-r2"),
            provenance: .authenticatedHookHTTP
        )
        #expect(preHookR2.outcome == .rejected(.preHookTimestamp))

        let freshR2 = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "evt-reuse", occurredAtMs: t1, state: .working, sessionId: "s-reuse", turnId: "turn-reuse", seq: 1, connectionId: "conn-r2"),
            provenance: .authenticatedHookHTTP
        )
        #expect(freshR2.outcome == .acceptedActive(sKey))
        #expect(freshR2.handshake == .verified)
        #expect(store.sessionSnapshot(for: sKey)?.hostBinding == nil)
        #expect(store.sessionSnapshot(for: sKey)?.seq == 1)
    }

    @Test("Same-session transitions clear stale exactPID on SSH/unbound, partial PID pairs, bad slugs, and generation rotation without disturbing other sessions")
    func testHostBindingClearingRegressions() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        let inspector = SessionTestInspector(uid: 501, candidates: [
            HostProcessCandidate(
                pid: 801,
                uid: 501,
                bundleId: "com.mitchellh.ghostty",
                infoPlistBundleId: "com.mitchellh.ghostty",
                executablePath: "/Applications/Ghostty.app/Contents/MacOS/Ghostty",
                startedAtMs: t0 - 10_000,
                isRegularApp: true,
                isTerminated: false
            )
        ])
        let activator = SessionTestActivator()

        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "hb-g1", hookWrittenAtMs: t0))
        let sMain = SessionKey(harness: .codex, sessionId: "s-main")
        let sOther = SessionKey(harness: .codex, sessionId: "s-other")

        // Initial local terminal exactPID on both sessions.
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m1", occurredAtMs: t0 + 1, state: .working, sessionId: "s-main", turnId: "t1", seq: 1, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "o1", occurredAtMs: t0 + 2, state: .working, sessionId: "s-other", turnId: "t1", seq: 1, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)

        // Unrelated handoff & speech overlay leave exactPID untouched.
        _ = store.applyHandoff(id: "hx-1", fromBot: "alpha", toBot: "beta", kind: .handoff, summary: "keep host")
        _ = store.applySpeechOverlay(target: .harness(.codex), isSpeaking: true, utteranceId: "u-keep")
        #expect(store.hostBinding(for: sMain)?.confidence == .exactPID)

        // 1. Terminal -> SSH / unbound (all host fields omitted): clears exactPID so focus returns .unbound (never jumps to stale Ghostty).
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m2", occurredAtMs: t0 + 10, state: .working, sessionId: "s-main", turnId: "t1", seq: 2, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain) == nil)
        let sshFocus = WindowTrackerCore.focusSession(key: sMain, snapshot: store.snapshot(), inspector: inspector, activator: activator)
        #expect(sshFocus.contractResult == .unavailable(reason: .unbound))
        #expect(activator.calls.isEmpty)

        // Re-establish exactPID, then test partial PID pairing (pid without started_at).
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m3", occurredAtMs: t0 + 20, state: .working, sessionId: "s-main", turnId: "t1", seq: 3, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m4", occurredAtMs: t0 + 30, state: .working, sessionId: "s-main", turnId: "t1", seq: 4, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: nil, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain) == nil)

        // Re-establish exactPID, then test reverse partial pairing (started_at without pid).
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m5", occurredAtMs: t0 + 40, state: .working, sessionId: "s-main", turnId: "t1", seq: 5, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m6", occurredAtMs: t0 + 50, state: .working, sessionId: "s-main", turnId: "t1", seq: 6, hostBundle: "com.mitchellh.ghostty", hostPid: nil, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain) == nil)

        // Re-establish exactPID, then test PID/start without bundle and bare non-reverse-DNS slug.
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m7", occurredAtMs: t0 + 60, state: .working, sessionId: "s-main", turnId: "t1", seq: 7, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m8", occurredAtMs: t0 + 70, state: .working, sessionId: "s-main", turnId: "t1", seq: 8, hostBundle: nil, hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain) == nil)

        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m9", occurredAtMs: t0 + 80, state: .working, sessionId: "s-main", turnId: "t1", seq: 9, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m10", occurredAtMs: t0 + 90, state: .working, sessionId: "s-main", turnId: "t1", seq: 10, hostBundle: "ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain) == nil)

        // Unrelated peer session s-other on hb-g1 stays intact across all same-generation transitions.
        #expect(store.hostBinding(for: sOther)?.confidence == .exactPID)
        #expect(store.hostBinding(for: sOther)?.pid == 801)

        // Unrelated harness (.claudeCode) session stays intact across .codex rotation.
        let sCC = SessionKey(harness: .claudeCode, sessionId: "s-cc-other")
        #expect(store.beginPendingHandshake(harness: .claudeCode, connectionId: "cc-hb-1", hookWrittenAtMs: t0))
        #expect(store.ingest(
            event: makeV2Event(harness: .claudeCode, eventId: "cc-o1", occurredAtMs: t0 + 100, state: .working, sessionId: "s-cc-other", hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "cc-hb-1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)

        // Generation rotation automatically purges retired hb-g1 sessions (both s-main and s-other)
        // and leaves unrelated .claudeCode untouched; hb-g2 lacking binding stays nil.
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m11", occurredAtMs: t0 + 100, state: .working, sessionId: "s-main", turnId: "t1", seq: 11, hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 10_000, connectionId: "hb-g1"),
            provenance: .authenticatedHookHTTP
        ).isAccepted)
        #expect(store.hostBinding(for: sMain)?.confidence == .exactPID)
        clock.advance(ms: 200)
        let tRot = clock.now().wallMs
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "hb-g2", hookWrittenAtMs: tRot))
        #expect(store.sessionSnapshot(for: sOther) == nil)
        #expect(store.hostBinding(for: sOther) == nil)
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "m12", occurredAtMs: tRot + 1, state: .working, sessionId: "s-main", connectionId: "hb-g2"),
            provenance: .authenticatedHookHTTP
        ).handshake == .verified)
        #expect(store.hostBinding(for: sMain) == nil)
        #expect(store.hostBinding(for: sCC)?.confidence == .exactPID)
        #expect(store.hostBinding(for: sCC)?.pid == 801)
    }

    @Test("Legacy v1 invalid, out-of-range, wrong-typed, conflicting, or partial host identity clears prior exactPID and bundleOnly instead of scrubbing to bundleOnly")
    func testLegacyV1InvalidHostIdentityClearing() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        let inspector = SessionTestInspector(uid: 501, candidates: [
            HostProcessCandidate(
                pid: 801,
                uid: 501,
                bundleId: "com.mitchellh.ghostty",
                infoPlistBundleId: "com.mitchellh.ghostty",
                executablePath: "/Applications/Ghostty.app/Contents/MacOS/Ghostty",
                startedAtMs: t0 - 10_000,
                isRegularApp: true,
                isTerminated: false
            )
        ])
        let activator = SessionTestActivator()
        let sKey = SessionKey(harness: .codex, sessionId: "s-leg-host")
        let sPeer = SessionKey(harness: .codex, sessionId: "s-leg-peer")

        // Keep an unrelated peer exactPID alive.
        let peerData = try jsonData([
            "bot": "codex", "source": "codex", "event_id": "lp-1", "state": "working",
            "session_id": "s-leg-peer", "host_bundle": "com.mitchellh.ghostty",
            "host_pid": 801, "host_started_at": t0 - 10_000,
            "timestamp": Double(t0) / 1000.0
        ])
        #expect(store.ingest(data: peerData).isAccepted)
        #expect(store.hostBinding(for: sPeer)?.confidence == .exactPID)

        let invalidV1HostPayloads: [(String, [String: Any])] = [
            ("pid-neg1", ["host_bundle": "com.mitchellh.ghostty", "host_pid": -1, "host_started_at": t0 - 10_000]),
            ("pid-zero", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 0, "host_started_at": t0 - 10_000]),
            ("pid-overflow", ["host_bundle": "com.mitchellh.ghostty", "host_pid": Int64(Int32.max) + 1, "host_started_at": t0 - 10_000]),
            ("pid-string", ["host_bundle": "com.mitchellh.ghostty", "host_pid": "801", "host_started_at": t0 - 10_000]),
            ("pid-bool", ["host_bundle": "com.mitchellh.ghostty", "host_pid": true, "host_started_at": t0 - 10_000]),
            ("pid-float", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801.5, "host_started_at": t0 - 10_000]),
            ("pid-alone-neg1", ["host_bundle": "com.mitchellh.ghostty", "host_pid": -1]),
            ("start-neg1", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": -1]),
            ("start-zero", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": 0]),
            ("start-overflow", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": Int64(StageProtocol.maxSafeJSONInteger) + 1]),
            ("start-string", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": "1766178000000"]),
            ("start-bool", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": false]),
            ("start-float", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": 1766178000000.5]),
            ("partial-pid-only", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801]),
            ("partial-start-only", ["host_bundle": "com.mitchellh.ghostty", "host_started_at": t0 - 10_000]),
            ("partial-pid-null-start", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": NSNull()]),
            ("partial-null-pid-start", ["host_bundle": "com.mitchellh.ghostty", "host_pid": NSNull(), "host_started_at": t0 - 10_000]),
            ("conflict-bundle-alias", ["host_bundle": "com.mitchellh.ghostty", "hostApp": "com.googlecode.iterm2"]),
            ("conflict-bundle-valid-and-slug", ["host_bundle": "com.mitchellh.ghostty", "host_app": "ghostty"]),
            ("conflict-bundle-null-and-value", ["host_bundle": NSNull(), "hostApp": "com.mitchellh.ghostty"]),
            ("conflict-pid-alias", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "hostPid": 802, "host_started_at": t0 - 10_000]),
            ("conflict-pid-null-and-value", ["host_bundle": "com.mitchellh.ghostty", "host_pid": NSNull(), "hostPid": 801, "host_started_at": t0 - 10_000]),
            ("conflict-start-alias", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": t0 - 10_000, "hostStartedAt": t0 - 9_000]),
            ("conflict-start-null-and-value", ["host_bundle": "com.mitchellh.ghostty", "host_pid": 801, "host_started_at": NSNull(), "hostStartedAt": t0 - 10_000]),
            ("pid-pair-no-bundle", ["host_pid": 801, "host_started_at": t0 - 10_000])
        ]

        var seq = 0
        for mode in ["exactPID", "bundleOnly"] {
            for (label, hostFields) in invalidV1HostPayloads {
                seq += 1
                var seed: [String: Any] = [
                    "bot": "codex", "source": "codex", "event_id": "seed-\(seq)",
                    "state": "working", "session_id": "s-leg-host",
                    "host_bundle": "com.mitchellh.ghostty",
                    "timestamp": Double(t0 + Int64(seq * 2)) / 1000.0
                ]
                if mode == "exactPID" {
                    seed["host_pid"] = 801
                    seed["host_started_at"] = t0 - 10_000
                }
                #expect(store.ingest(data: try jsonData(seed)).isAccepted)

                var next: [String: Any] = [
                    "bot": "codex", "source": "codex", "event_id": "bad-\(seq)",
                    "state": "working", "session_id": "s-leg-host",
                    "timestamp": Double(t0 + Int64(seq * 2 + 1)) / 1000.0
                ]
                for (k, v) in hostFields {
                    next[k] = v
                }
                let res = store.ingest(data: try jsonData(next))
                #expect(res.isAccepted, "\(mode)->\(label) should be accepted with cleared host")
                #expect(store.hostBinding(for: sKey) == nil, "\(mode)->\(label) must clear hostBinding to nil")
                let focus = WindowTrackerCore.focusSession(key: sKey, snapshot: store.snapshot(), inspector: inspector, activator: activator)
                #expect(focus.contractResult == .unavailable(reason: .unbound), "\(mode)->\(label) must not jump to stale terminal")
                #expect(activator.calls.isEmpty, "\(mode)->\(label) must not activate any app")
            }
        }

        // Legitimate legacy v1 pure bundle (absent / both null / agreeing aliases) still yields bundleOnly.
        seq += 1
        let pureBundle = try jsonData([
            "bot": "codex", "source": "codex", "event_id": "ok-b1-\(seq)", "state": "working",
            "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty",
            "timestamp": Double(t0 + Int64(seq * 2)) / 1000.0
        ])
        #expect(store.ingest(data: pureBundle).isAccepted)
        #expect(store.hostBinding(for: sKey)?.confidence == .bundleOnly)
        #expect(store.hostBinding(for: sKey)?.pid == nil)

        seq += 1
        let nullPairBundle = try jsonData([
            "bot": "codex", "source": "codex", "event_id": "ok-b2-\(seq)", "state": "working",
            "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty",
            "host_app": "com.mitchellh.ghostty", "host_pid": NSNull(), "host_started_at": NSNull(),
            "timestamp": Double(t0 + Int64(seq * 2)) / 1000.0
        ])
        #expect(store.ingest(data: nullPairBundle).isAccepted)
        #expect(store.hostBinding(for: sKey)?.confidence == .bundleOnly)

        // Legitimate legacy v1 paired identity still yields exactPID.
        seq += 1
        let validPair = try jsonData([
            "bot": "codex", "source": "codex", "event_id": "ok-p-\(seq)", "state": "working",
            "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty",
            "host_pid": 801, "host_started_at": t0 - 10_000,
            "timestamp": Double(t0 + Int64(seq * 2)) / 1000.0
        ])
        #expect(store.ingest(data: validPair).isAccepted)
        #expect(store.hostBinding(for: sKey)?.confidence == .exactPID)
        #expect(store.hostBinding(for: sKey)?.pid == 801)

        // v2 keeps strict rejection for invalid host_pid/host_started_at/aliases without mutating existing exactPID.
        let v2InvalidList: [[String: Any]] = [
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "v2-neg", "occurred_at_ms": t0 + 9_000, "state": "working", "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty", "host_pid": -1, "host_started_at": t0 - 10_000],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "v2-zero", "occurred_at_ms": t0 + 9_001, "state": "working", "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty", "host_pid": 0, "host_started_at": t0 - 10_000],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "v2-over", "occurred_at_ms": t0 + 9_002, "state": "working", "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty", "host_pid": Int64(Int32.max) + 1, "host_started_at": t0 - 10_000],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "v2-type", "occurred_at_ms": t0 + 9_003, "state": "working", "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty", "host_pid": "801", "host_started_at": t0 - 10_000],
            ["v": 2, "type": "agent.status", "source": "hook", "harness": "codex", "event_id": "v2-alias", "occurred_at_ms": t0 + 9_004, "state": "working", "session_id": "s-leg-host", "host_bundle": "com.mitchellh.ghostty", "hostPid": 801]
        ]
        for payload in v2InvalidList {
            let res = store.ingest(data: try jsonData(payload))
            #expect(!res.isAccepted)
            #expect(store.hostBinding(for: sKey)?.confidence == .exactPID)
            #expect(store.hostBinding(for: sKey)?.pid == 801)
        }

        // Unrelated peer remains intact.
        #expect(store.hostBinding(for: sPeer)?.confidence == .exactPID)
        #expect(store.hostBinding(for: sPeer)?.pid == 801)
    }

    @Test("Default beginPendingHandshake rotation purges retired buffered child, active session, binding, and count without resurrecting on sweep, wake, or late parent")
    func testGenerationRotationPurgesRetiredBufferedChildAndState() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // Unrelated tool (claude-code) keeps its own active session untouched across codex rotations.
        let ccKey = SessionKey(harness: .claudeCode, sessionId: "cc-stay")
        #expect(store.beginPendingHandshake(harness: .claudeCode, connectionId: "cc-1", hookWrittenAtMs: t0))
        #expect(store.ingest(
            event: makeV2Event(harness: .claudeCode, eventId: "cc-evt", occurredAtMs: t0 + 1, state: .working, sessionId: "cc-stay", hostBundle: "com.mitchellh.ghostty", hostPid: 901, hostStartedAt: t0 - 5_000, connectionId: "cc-1"),
            provenance: .authenticatedHookHTTP
        ).handshake == .verified)

        // Codex generation 1 active + nested child sitting inside the 500ms parent buffer.
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-1", hookWrittenAtMs: t0))
        let oldActiveKey = SessionKey(harness: .codex, sessionId: "codex-old-active")
        #expect(store.ingest(
            event: makeV2Event(harness: .codex, eventId: "c1-active", occurredAtMs: t0 + 2, state: .asking, sessionId: "codex-old-active", hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 5_000, connectionId: "conn-1"),
            provenance: .authenticatedHookHTTP
        ).handshake == .verified)
        let oldChildRes = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "c1-child", occurredAtMs: t0 + 3, state: .working, sessionId: "codex-old-child", hostBundle: "com.mitchellh.ghostty", hostPid: 801, hostStartedAt: t0 - 5_000, connectionId: "conn-1", parentSessionId: "orca-late-parent"),
            provenance: .authenticatedHookHTTP
        )
        guard case .acceptedBufferedPendingParent = oldChildRes.outcome else {
            Issue.record("Expected old-generation child to enter 500ms buffer")
            return
        }
        #expect(store.pendingBufferedCount() == 1)

        // Same-generation duplicate registration must fail and must NOT clear verified state or buffers.
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-1", hookWrittenAtMs: t0 + 10))
        #expect(store.connectionSnapshot(for: .codex).isHandshakeVerified)
        #expect(store.sessionSnapshot(for: oldActiveKey)?.urgency == .asking)
        #expect(store.pendingBufferedCount() == 1)

        // Real rotation using DEFAULT beginPendingHandshake (no explicit clearPreviousGenerationSessions: true).
        clock.advance(ms: 100)
        let t1 = clock.now().wallMs
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-2", hookWrittenAtMs: t1))
        #expect(store.pendingBufferedCount() == 0)
        #expect(store.sessionSnapshot(for: oldActiveKey) == nil)
        #expect(store.hostBinding(for: oldActiveKey) == nil)
        #expect(try harness(.codex, in: store.snapshot()).activeSessionCount == 0)
        #expect(try harness(.codex, in: store.snapshot()).badgeCount == 0)

        // Retired ID rejected without disturbing conn-2; new generation conn-2 emits 1 session (reusing same session_id/event_id).
        #expect(!store.beginPendingHandshake(harness: .codex, connectionId: "conn-1", hookWrittenAtMs: t1 + 5))
        let newChildKey = SessionKey(harness: .codex, sessionId: "codex-old-child")
        let freshRes = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "c1-active", occurredAtMs: t1 + 10, state: .working, sessionId: "codex-new-active", connectionId: "conn-2"),
            provenance: .authenticatedHookHTTP
        )
        #expect(freshRes.handshake == .verified)
        #expect(try harness(.codex, in: freshRes.snapshot).activeSessionCount == 1)

        // Advance +600ms and sweep + sleep/wake: retired buffered child MUST NOT promote (count stays 1, not 2!).
        clock.sleep(ms: 600)
        let sweepAfter = store.sweep()
        #expect(sweepAfter.promotedBufferedChildren == 0)
        #expect(store.sessionSnapshot(for: newChildKey) == nil)
        let codexAfterSweep = try harness(.codex, in: sweepAfter.snapshot)
        #expect(codexAfterSweep.activeSessionCount == 1)
        let wakeAfter = store.wake()
        #expect(wakeAfter.promotedBufferedChildren == 0)
        let codexAfterWake = try harness(.codex, in: wakeAfter.snapshot)
        #expect(codexAfterWake.activeSessionCount == 1)

        // Late parent arrival MUST NOT resurrect or fold the retired old-generation child.
        let lateParent = store.ingest(
            event: makeV2Event(source: .orca, harness: .orca, eventId: "lp-rot", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "orca-late-parent", bot: "alpha"),
            provenance: .authenticatedOrcaPlugin
        )
        #expect(lateParent.foldedCountChanged == 0)
        #expect(store.foldedChildren(for: SessionKey(harness: .orca, sessionId: "orca-late-parent", botNamespace: "alpha")).isEmpty)

        // Unrelated claude-code session remained completely intact and verified.
        #expect(store.connectionSnapshot(for: .claudeCode).isHandshakeVerified)
        #expect(store.sessionSnapshot(for: ccKey)?.urgency == .working)
        #expect(store.hostBinding(for: ccKey)?.pid == 901)

        // Disconnect (even with clearSessions: false) followed by reconnect must still purge retired buffered/active state.
        let bufBeforeDisc = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "c2-buf", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "codex-c2-buf", connectionId: "conn-2", parentSessionId: "orca-never"),
            provenance: .authenticatedHookHTTP
        )
        guard case .acceptedBufferedPendingParent = bufBeforeDisc.outcome else {
            Issue.record("Expected conn-2 child to buffer")
            return
        }
        _ = store.disconnect(harness: .codex, clearSessions: false)
        clock.advance(ms: 50)
        let t2 = clock.now().wallMs
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn-3", hookWrittenAtMs: t2))
        #expect(store.pendingBufferedCount() == 0)
        clock.advance(ms: 600)
        #expect(store.sweep().promotedBufferedChildren == 0)
        let codexAfterReconnectSweep = try harness(.codex, in: store.snapshot())
        #expect(codexAfterReconnectSweep.activeSessionCount == 0)

        // Non-rotation path: conn-3 buffered child still folds cleanly within 500ms when parent arrives.
        let nonRotChild = store.ingest(
            event: makeV2Event(harness: .codex, eventId: "c3-child", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "codex-c3-child", connectionId: "conn-3", parentSessionId: "orca-p-ok"),
            provenance: .authenticatedHookHTTP
        )
        guard case .acceptedBufferedPendingParent = nonRotChild.outcome else {
            Issue.record("Expected non-rotated conn-3 child to buffer")
            return
        }
        clock.advance(ms: 200)
        let parentOk = store.ingest(
            event: makeV2Event(source: .orca, harness: .orca, eventId: "po-ok", occurredAtMs: clock.now().wallMs, state: .working, sessionId: "orca-p-ok", bot: "alpha"),
            provenance: .authenticatedOrcaPlugin
        )
        #expect(parentOk.foldedCountChanged == 1)
        let codexAfterFold = try harness(.codex, in: parentOk.snapshot)
        #expect(codexAfterFold.activeSessionCount == 0)
        #expect(store.pendingBufferedCount() == 0)
    }

    @Test("v1.1 SessionStore: waiting vs asking split, folded child escalation, 8-tool proud promotion, and bare working asking preservation")
    func testV11SessionStoreSemantics() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let t0 = clock.now().wallMs

        // P0-1: state=.waiting without asking activity keeps activity=nil and formats waiting-only bubble.
        _ = store.ingest(event: makeV2Event(
            harness: .codex,
            eventId: "wait-1",
            occurredAtMs: t0,
            state: .waiting,
            sessionId: "s-wait"
        ), provenance: .authenticatedHookHTTP)
        let waitSnap = store.snapshot()
        let waitCodex = waitSnap.harnesses.first { $0.harness == .codex }
        #expect(waitCodex?.urgency == .asking)
        #expect(waitCodex?.activity == nil)
        #expect(waitCodex?.sessions.first?.state == .waiting)
        #expect(SessionStore.formatBubbleText(
            urgency: .asking,
            basename: nil,
            badgeCount: 1,
            language: .zh,
            state: waitCodex?.sessions.first?.state,
            activity: waitCodex?.activity
        ) == "等待响应中")

        // P1-11: Explicit asking is preserved on same-turn bare working heartbeat, cleared only on new non-asking tool.
        _ = store.ingest(event: makeV2Event(
            harness: .claudeCode,
            eventId: "ask-1",
            occurredAtMs: t0 + 10,
            state: .asking,
            sessionId: "s-ask",
            turnId: "turn-a",
            activity: .asking
        ), provenance: .authenticatedHookHTTP)
        _ = store.ingest(event: makeV2Event(
            harness: .claudeCode,
            eventId: "hb-1",
            occurredAtMs: t0 + 20,
            state: .working,
            sessionId: "s-ask",
            turnId: "turn-a",
            activity: nil
        ), provenance: .authenticatedHookHTTP)
        let stillAsking = store.snapshot().harnesses.first { $0.harness == .claudeCode }
        #expect(stillAsking?.urgency == .asking)
        #expect(stillAsking?.activity == .asking)

        _ = store.ingest(event: makeV2Event(
            harness: .claudeCode,
            eventId: "tool-clear",
            occurredAtMs: t0 + 30,
            state: .working,
            sessionId: "s-ask",
            turnId: "turn-a",
            activity: .reading
        ), provenance: .authenticatedHookHTTP)
        let cleared = store.snapshot().harnesses.first { $0.harness == .claudeCode }
        #expect(cleared?.urgency == .working)
        #expect(cleared?.activity == .reading)

        // P1-9: 8 distinct tool calls in same turn promote done (outcome=success) to .proud.
        for i in 1...8 {
            _ = store.ingest(event: makeV2Event(
                harness: .cursor,
                eventId: "cur-\(i)",
                occurredAtMs: t0 + Int64(100 + i),
                state: .working,
                sessionId: "s-proud",
                turnId: "turn-p",
                activity: .coding,
                callId: "call-\(i)"
            ), provenance: .authenticatedHookHTTP)
        }
        _ = store.ingest(event: makeV2Event(
            harness: .cursor,
            eventId: "cur-done",
            occurredAtMs: t0 + 200,
            state: .done,
            sessionId: "s-proud",
            turnId: "turn-p",
            outcome: .success
        ), provenance: .authenticatedHookHTTP)
        let proudSnap = store.snapshot().harnesses.first { $0.harness == .cursor }
        #expect(proudSnap?.urgency == .done)
        #expect(proudSnap?.activity == .proud)

        // P0-3: Folded child asking & summary propagate to parent snapshot without inflating badgeCount.
        _ = store.ingest(event: makeV2Event(
            source: .orca,
            harness: .orca,
            eventId: "orca-parent",
            occurredAtMs: t0 + 300,
            state: .working,
            sessionId: "parent-sess",
            activity: .thinking,
            bot: "sakiko"
        ), provenance: .authenticatedOrcaPlugin)
        _ = store.ingest(event: makeV2Event(
            harness: .codex,
            eventId: "child-ask",
            occurredAtMs: t0 + 310,
            state: .asking,
            sessionId: "child-sess",
            activity: .asking,
            parentSessionId: "parent-sess",
            summary: "子代理需要授权确认"
        ), provenance: .authenticatedHookHTTP)
        let orcaSnap = store.snapshot().harnesses.first { $0.harness == .orca }
        #expect(orcaSnap?.urgency == .asking)
        #expect(orcaSnap?.activity == .asking)
        #expect(orcaSnap?.badgeCount == 1)
        #expect(orcaSnap?.sessions.first?.summary == "子代理需要授权确认")
    }
}

private final class CallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class SessionTestInspector: HostProcessInspecting, @unchecked Sendable {
    let uid: UInt32
    let candidates: [HostProcessCandidate]

    init(uid: UInt32, candidates: [HostProcessCandidate]) {
        self.uid = uid
        self.candidates = candidates
    }

    func currentUserID() -> UInt32 { uid }
    func runningCandidates() -> [HostProcessCandidate] { candidates }
    func frontmostCandidate() -> HostProcessCandidate? { candidates.first }
}

private final class SessionTestActivator: HostAppActivating, @unchecked Sendable {
    private(set) var calls: [(pid: Int32, bundleId: String)] = []

    func activate(pid: Int32, bundleId: String) -> Bool {
        calls.append((pid: pid, bundleId: bundleId))
        return true
    }
}

extension SessionTests {
    @Test func incompleteMembershipDoesNotPrune() throws {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        _ = store.applySync(.init(entries: [.init(bot: "alpha", state: .working, sessionId: "live")]))
        let key = SessionKey(harness: .orca, sessionId: "live", botNamespace: "alpha")
        #expect(store.sessionSnapshot(for: key) != nil)
        let incomplete: [[String: Any]] = [
            ["bots": [], "complete": false], ["bots": []],
            ["bots": [["bot": "broken"]], "complete": true]
        ]
        for payload in incomplete {
            var raw = payload
            raw["type"] = "sync"
            raw["source"] = "orca"
            _ = store.ingest(data: try jsonData(raw), provenance: .authenticatedOrcaPlugin)
            #expect(store.sessionSnapshot(for: key) != nil)
        }
        let full: [String: Any] = ["type": "sync", "source": "orca", "bots": [], "complete": true]
        _ = store.ingest(data: try jsonData(full), provenance: .authenticatedOrcaPlugin)
        #expect(store.sessionSnapshot(for: key) == nil)
    }

    @Test func incompletePollsNeverAccumulateGenerationMisses() {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let start = clock.now().wallMs
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "gen", hookWrittenAtMs: start)
        for state in [AgentEventState.working, .asking] {
            let event = makeV2Event(source: .orca, harness: .orca, eventId: state.rawValue,
                occurredAtMs: start, state: state, sessionId: state.rawValue, connectionId: "gen", bot: "alpha")
            #expect(store.ingest(event: event, provenance: .authenticatedOrcaPlugin).isAccepted)
        }
        clock.advance(ms: 60_000)
        for _ in 0..<4 {
            clock.advance(ms: 10_000)
            _ = store.applySync(.init(entries: [], isComplete: false))
        }
        for state in [AgentEventState.working, .asking] {
            let key = SessionKey(harness: .orca, sessionId: state.rawValue, botNamespace: "alpha")
            #expect(store.sessionSnapshot(for: key) != nil)
        }
    }
}

extension SessionTests {
    @Test func legacyDisconnectAndObservationOrder() {
        let clock = ManualSessionClock()
        let store = SessionStore(clock: clock)
        let start = clock.now().wallMs
        let live = LegacySyncPayload(focusedBot: "alpha", entries: [.init(bot: "alpha", state: .working, sessionId: "live")], occurredAtMs: start)
        let key = SessionKey(harness: .orca, sessionId: "live", botNamespace: "alpha")
        _ = store.disconnect(harness: .orca)
        _ = store.applySync(live)
        _ = store.applyWorkspaceChanged(.init(bot: "beta"))
        #expect(store.focusedBotForOrca() == nil)
        #expect(store.sessionSnapshot(for: key) == nil)
        _ = store.beginPendingHandshake(harness: .orca, connectionId: "new", hookWrittenAtMs: start)
        _ = store.applySync(live)
        #expect(store.sessionSnapshot(for: key) == nil)
        let event = makeV2Event(source: .orca, harness: .orca, eventId: "verify", occurredAtMs: start,
            state: .working, sessionId: "verify", connectionId: "new", bot: "beta")
        #expect(store.ingest(event: event, provenance: .authenticatedOrcaPlugin).isAccepted)
        _ = store.applyWorkspaceChanged(.init(bot: "beta"))
        #expect(store.focusedBotForOrca() == "beta")
        _ = store.applySync(live)
        _ = store.applySync(.init(focusedBot: "old", occurredAtMs: start - 1000))
        #expect(store.focusedBotForOrca() == "alpha")
        #expect(store.sessionSnapshot(for: key) != nil)
        clock.advance(ms: 1000)
        _ = store.applySync(.init(occurredAtMs: start + 1000))
        #expect(store.sessionSnapshot(for: key) == nil)
    }
}
