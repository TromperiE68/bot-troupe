import Foundation
import Testing
@testable import OrcaPetStageCore

private final class StubOrcaCLIRunner: OrcaCLIRunning, @unchecked Sendable {
    private let lock = NSLock()
    var executablePath: String? = "/usr/local/bin/orca"
    var handler: ([String], TimeInterval) -> OrcaCLIResult
    var calls: [[String]] = []
    var activeCalls: Int = 0
    var maxConcurrentCalls: Int = 0

    init(handler: @escaping ([String], TimeInterval) -> OrcaCLIResult) {
        self.handler = handler
    }

    func resolveExecutablePath() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return executablePath
    }

    func runJSON(executablePath: String, arguments: [String], timeoutSec: TimeInterval) -> OrcaCLIResult {
        lock.lock()
        calls.append(arguments)
        activeCalls += 1
        if activeCalls > maxConcurrentCalls {
            maxConcurrentCalls = activeCalls
        }
        let fn = handler
        lock.unlock()

        let result = fn(arguments, timeoutSec)

        lock.lock()
        activeCalls -= 1
        lock.unlock()
        return result
    }

    func countCalls(prefix: [String]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { Array($0.prefix(prefix.count)) == prefix }.count
    }

    func resetCalls() {
        lock.lock()
        defer { lock.unlock() }
        calls.removeAll()
    }
}

private func makeEnvelopeJSON(_ result: [String: Any]) -> Data {
    let envelope: [String: Any] = ["ok": true, "result": result]
    return try! JSONSerialization.data(withJSONObject: envelope, options: [])
}

private func makeTempDir() throws -> URL {
    let dir = try FileManager.default.url(
        for: .itemReplacementDirectory,
        in: .userDomainMask,
        appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()),
        create: true
    )
    return dir
}

private final class FixedSessionClock: SessionClock, @unchecked Sendable {
    var wallMs: Int64
    var continuousMs: Int64
    var uptimeMs: Int64

    init(wallMs: Int64) {
        self.wallMs = wallMs
        self.continuousMs = wallMs
        self.uptimeMs = wallMs
    }

    func now() -> SessionClockReading {
        SessionClockReading(wallMs: wallMs, continuousMs: continuousMs, uptimeMs: uptimeMs)
    }
}

@Suite("OrcaInboxAdapter & Interactions Diagnostics")
struct OrcaInboxAdapterTests {

    @Test("First startup anchors cursor without replaying history; increments advance; restart does not replay")
    func testCursorInitIncrementAndRestart() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cursorURL = dir.appendingPathComponent("inbox-cursor.json")

        let initialMessages: [[String: Any]] = [
            [
                "id": "msg_old_1",
                "sequence": 100,
                "type": "handoff",
                "from_handle": "orca_session_id:uuid-sakiko",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Old message",

                "created_at": "2026-12-21T20:00:00Z"
            ],
            [
                "id": "msg_old_2",
                "sequence": 105,
                "type": "handoff",
                "from_handle": "orca_session_id:uuid-sakiko",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Second old message",

                "created_at": "2026-12-21T20:05:00Z"
            ]
        ]

        var currentMessages = initialMessages
        let runner = StubOrcaCLIRunner { args, _ in
            if args.starts(with: ["orchestration", "inbox"]) {
                return .success(makeEnvelopeJSON(["count": currentMessages.count, "messages": currentMessages]))
            }
            if args == ["bot", "list", "--json"] {
                return .success(makeEnvelopeJSON(["bots": [["name": "Sakiko"], ["name": "Nyamu"]]]))
            }
            if args == ["bot", "chats", "--bot", "Sakiko", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": "uuid-sakiko", "home": true]]]))
            }
            if args == ["bot", "chats", "--bot", "Nyamu", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": "uuid-nyamu", "home": true]]]))
            }
            return .failed(exitCode: 1)
        }

        let audit = InteractionAuditBuffer(emitOSLog: false)
        var emitted: [InteractionEvent] = []
        let adapter = OrcaInboxAdapter(
            cliRunner: runner,
            cursorStore: OrcaInboxCursorStore(fileURL: cursorURL),
            auditBuffer: audit,
            onInteraction: { emitted.append($0) }
        )

        // 1. First poll anchors at 105 without emitting history.
        let firstOutcome = adapter.pollOnce()
        #expect(firstOutcome == .initializedCursor(lastSequence: 105))
        #expect(emitted.isEmpty)
        #expect(adapter.currentCursor == OrcaInboxCursorState(initialized: true, lastSequence: 105))

        // 2. New message with sequence 106 is emitted exactly once.
        currentMessages.append([
            "id": "msg_new_1",
            "sequence": 106,
            "type": "handoff",
            "from_handle": "orca_session_id:uuid-sakiko",
            "to_handle": "orca_session_id:uuid-nyamu",
            "subject": "Ship Bot Troupe",

            "created_at": InteractionAuditEntry.formatTimestamp(Date())
        ])
        let secondOutcome = adapter.pollOnce()
        guard case .processed(let events2, let lastSeq2) = secondOutcome else {
            Issue.record("Expected processed outcome, got \(secondOutcome)")
            return
        }
        #expect(lastSeq2 == 106)
        #expect(events2.count == 1)
        #expect(events2[0].eventId == "msg_new_1")
        #expect(events2[0].fromBot == "orca:sakiko")
        #expect(events2[0].toBot == "orca:nyamu")
        #expect(events2[0].kind == .handoff)
        #expect(events2[0].summary == "Ship Bot Troupe")
        #expect(audit.snapshot().first?.summary == "Ship Bot Troupe")

        // 3. Restarting with the persisted cursor does NOT replay seq 106.
        var emittedAfterRestart: [InteractionEvent] = []
        let restarted = OrcaInboxAdapter(
            cliRunner: runner,
            cursorStore: OrcaInboxCursorStore(fileURL: cursorURL),
            auditBuffer: audit,
            onInteraction: { emittedAfterRestart.append($0) }
        )
        let thirdOutcome = restarted.pollOnce()
        #expect(thirdOutcome == .processed(emitted: [], lastSequence: 106))
        #expect(emittedAfterRestart.isEmpty)
    }

    @Test("Session UUID cache hit avoids CLI refresh and miss refreshes after Home Chat replacement")
    func testSessionCacheAndHomeChatReplacement() {
        var now: TimeInterval = 1_000.0
        var sakikoChatId = "uuid-sakiko-v1"
        var messages: [[String: Any]] = []

        let runner = StubOrcaCLIRunner { args, _ in
            if args.starts(with: ["orchestration", "inbox"]) {
                return .success(makeEnvelopeJSON(["count": messages.count, "messages": messages]))
            }
            if args == ["bot", "list", "--json"] {
                return .success(makeEnvelopeJSON(["bots": [["name": "Sakiko"], ["name": "Nyamu"]]]))
            }
            if args == ["bot", "chats", "--bot", "Sakiko", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": sakikoChatId, "home": true]]]))
            }
            if args == ["bot", "chats", "--bot", "Nyamu", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": "uuid-nyamu", "home": true]]]))
            }
            return .failed(exitCode: 1)
        }

        let adapter = OrcaInboxAdapter(
            cliRunner: runner,
            cursorStore: OrcaInboxCursorStore(fileURL: nil),
            auditBuffer: InteractionAuditBuffer(emitOSLog: false),
            botRefreshCooldownSec: 10.0,
            nowProvider: { now }
        )

        // Anchor at 0
        #expect(adapter.pollOnce() == .initializedCursor(lastSequence: 0))
        runner.resetCalls()

        // First message triggers one bot list refresh and caches uuid-sakiko-v1.
        messages = [[
            "id": "msg_1",
            "sequence": 1,
            "type": "handoff",
            "from_handle": "orca_session_id:uuid-sakiko-v1",
            "to_handle": "orca_session_id:uuid-nyamu",
            "subject": "First"
        ]]
        guard case .processed(let e1, _) = adapter.pollOnce() else {
            Issue.record("Expected processed")
            return
        }
        #expect(e1.count == 1)
        #expect(runner.countCalls(prefix: ["bot", "list"]) == 1)

        // Second message with cached UUID performs ZERO bot list refreshes.
        now += 2.0
        messages = [[
            "id": "msg_2",
            "sequence": 2,
            "type": "reply",
            "from_handle": "orca_session_id:uuid-sakiko-v1",
            "to_handle": "orca_session_id:uuid-nyamu",
            "subject": "Second"
        ]]
        guard case .processed(let e2, _) = adapter.pollOnce() else {
            Issue.record("Expected processed")
            return
        }
        #expect(e2.count == 1)
        #expect(runner.countCalls(prefix: ["bot", "list"]) == 1)

        // Home Chat replaced with uuid-sakiko-v2 during cooldown -> deferred without storming CLI.
        sakikoChatId = "uuid-sakiko-v2"
        now += 3.0
        messages = [[
            "id": "msg_3",
            "sequence": 3,
            "type": "handoff",
            "from_handle": "orca_session_id:uuid-sakiko-v2",
            "to_handle": "orca_session_id:uuid-nyamu",
            "subject": "During cooldown"
        ]]
        guard case .processed(let e3, _) = adapter.pollOnce() else {
            Issue.record("Expected processed")
            return
        }
        #expect(e3.isEmpty)
        #expect(adapter.currentCursor.lastSequence == 3)
        #expect(runner.countCalls(prefix: ["bot", "list"]) == 1)

        // After cooldown expires -> refreshes once and resolves the new Home Chat UUID.
        now += 15.0
        messages = [[
            "id": "msg_4",
            "sequence": 4,
            "type": "handoff",
            "from_handle": "orca_session_id:uuid-sakiko-v2",
            "to_handle": "orca_session_id:uuid-nyamu",
            "subject": "After Home Chat replacement"
        ]]
        guard case .processed(let e4, _) = adapter.pollOnce() else {
            Issue.record("Expected processed")
            return
        }
        #expect(e4.map(\.eventId) == ["msg_4"])
        #expect(e4[0].fromBot == "orca:sakiko")
        #expect(e4[0].toBot == "orca:nyamu")
        #expect(runner.countCalls(prefix: ["bot", "list"]) == 2)
    }

    @Test("Resolves structworker/run ownership, drops unresolvable/system/self, dedupes event_id, excludes credentials")
    func testWorkerAttributionFilteringAndDedupe() {
        var messages: [[String: Any]] = []
        let runner = StubOrcaCLIRunner { args, _ in
            if args.starts(with: ["orchestration", "inbox"]) {
                return .success(makeEnvelopeJSON(["count": messages.count, "messages": messages]))
            }
            if args == ["bot", "list", "--json"] {
                return .success(makeEnvelopeJSON(["bots": [["name": "Sakiko"], ["name": "Nyamu"]]]))
            }
            if args == ["bot", "chats", "--bot", "Sakiko", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": "uuid-sakiko", "home": true]]]))
            }
            if args == ["bot", "chats", "--bot", "Nyamu", "--json"] {
                return .success(makeEnvelopeJSON(["chats": [["id": "uuid-nyamu", "home": true]]]))
            }
            if args.starts(with: ["orchestration", "worker-list"]) {
                return .success(makeEnvelopeJSON([
                    "workers": [
                        [
                            "dispatchId": "ctx_known",
                            "agentTerminalHandle": "structworker_known",
                            "runId": "run_known",
                            "coordinatedFrom": NSNull()
                        ],
                        [
                            "dispatchId": "ctx_orphan",
                            "agentTerminalHandle": "structworker_orphan",
                            "runId": "run_orphan",
                            "coordinatedFrom": NSNull()
                        ]
                    ]
                ]))
            }
            if args.starts(with: ["orchestration", "run-list"]) {
                return .success(makeEnvelopeJSON([
                    "runs": [
                        ["id": "run_known", "coordinator_handle": "orca_session_id:uuid-sakiko"],
                        ["id": "run_orphan", "coordinator_handle": NSNull()]
                    ]
                ]))
            }
            return .failed(exitCode: 1)
        }

        let audit = InteractionAuditBuffer(emitOSLog: false)
        let adapter = OrcaInboxAdapter(
            cliRunner: runner,
            cursorStore: OrcaInboxCursorStore(fileURL: nil),
            auditBuffer: audit
        )
        #expect(adapter.pollOnce() == .initializedCursor(lastSequence: 0))

        messages = [
            // 1. structworker attributed via run-list -> sakiko -> nyamu (accepted)
            [
                "id": "msg_worker_ok",
                "sequence": 1,
                "type": "worker_done",
                "from_handle": "structworker_known",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Done token=secret123 /Users/alice/repo",

                "run_id": "run_known"
            ],
            // 2. orphan structworker (null coordinator) -> cleanly dropped, never guessed
            [
                "id": "msg_worker_orphan",
                "sequence": 2,
                "type": "worker_done",
                "from_handle": "structworker_orphan",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Orphan"
            ],
            // 3. system sender orca:items -> dropped
            [
                "id": "msg_item_1",
                "sequence": 3,
                "type": "handoff",
                "from_handle": "orca:items",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Item updated"
            ],
            // 4. system sender orca:side-chat -> dropped
            [
                "id": "msg_side_1",
                "sequence": 4,
                "type": "question",
                "from_handle": "orca:side-chat",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Side chat"
            ],
            // 5. from === to -> dropped
            [
                "id": "msg_self_1",
                "sequence": 5,
                "type": "handoff",
                "from_handle": "orca_session_id:uuid-sakiko",
                "to_handle": "orca_session_id:uuid-sakiko",
                "subject": "Self talk"
            ],
            // 6. duplicate event_id with higher sequence -> deduped
            [
                "id": "msg_worker_ok",
                "sequence": 6,
                "type": "worker_done",
                "from_handle": "structworker_known",
                "to_handle": "orca_session_id:uuid-nyamu",
                "subject": "Duplicate delivery"
            ]
        ]

        guard case .processed(let emitted, let lastSeq) = adapter.pollOnce() else {
            Issue.record("Expected processed")
            return
        }
        #expect(lastSeq == 6)
        #expect(emitted.count == 1)
        #expect(emitted[0].eventId == "msg_worker_ok")
        #expect(emitted[0].fromBot == "orca:sakiko")
        #expect(emitted[0].toBot == "orca:nyamu")
        #expect(emitted[0].kind == .worker_done)
        #expect(emitted[0].summary == "")

        let records = audit.snapshot()
        #expect(records.count == 6)
        #expect(!runner.calls.joined().contains("--full"))
        #expect(records.filter { $0.status == .dropped && $0.reason == "system_sender" }.count == 2)
        #expect(records.allSatisfy { $0.summary.isEmpty })
        #expect(records.contains { $0.eventId.isEmpty && $0.status == .dropped && $0.reason == "unresolved_sender" })
        #expect(records.contains { $0.eventId.isEmpty && $0.status == .dropped && $0.reason == "self_interaction" })
        #expect(records.contains { $0.eventId.isEmpty && $0.status == .deduped && $0.reason == "duplicate_event_id" })
    }

    @Test("Single-flight serialization, timeout exponential backoff, and silent backoff when orca CLI is missing")
    func testSingleFlightBackoffAndMissingCLI() {
        var now: TimeInterval = 500.0
        var mode: OrcaCLIResult = .executableMissing
        let runner = StubOrcaCLIRunner { _, _ in mode }
        runner.executablePath = nil

        let adapter = OrcaInboxAdapter(
            cliRunner: runner,
            cursorStore: OrcaInboxCursorStore(fileURL: nil),
            auditBuffer: InteractionAuditBuffer(emitOSLog: false),
            pollIntervalSec: 2.0,
            maxBackoffSec: 16.0,
            missingCLIBackoffSec: 30.0,
            nowProvider: { now }
        )

        // Missing executable -> silent backoff, zero subprocess calls.
        #expect(adapter.pollOnce() == .skippedMissingCLI)
        #expect(runner.calls.isEmpty)
        now += 5.0
        #expect(adapter.pollOnce() == .skippedBackoff)

        // CLI becomes available, returns timeout -> exponential backoff (4s, then 8s).
        now += 30.0
        runner.executablePath = "/usr/local/bin/orca"
        mode = .timeout
        #expect(adapter.pollOnce() == .failed(reason: "cli_timeout"))
        now += 3.0
        #expect(adapter.pollOnce() == .skippedBackoff)
        now += 2.0
        #expect(adapter.pollOnce() == .failed(reason: "cli_timeout"))
        now += 7.0
        #expect(adapter.pollOnce() == .skippedBackoff)

        // Single-flight concurrent calls never overlap CLI execution.
        now += 5.0
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let concurrentRunner = StubOrcaCLIRunner { _, _ in
            started.signal()
            _ = release.wait(timeout: .now() + 10.0)
            return .success(makeEnvelopeJSON(["count": 0, "messages": []]))
        }
        let concurrentAdapter = OrcaInboxAdapter(
            cliRunner: concurrentRunner,
            cursorStore: OrcaInboxCursorStore(fileURL: nil),
            auditBuffer: InteractionAuditBuffer(emitOSLog: false)
        )
        let group = DispatchGroup()
        var outcomes: [OrcaInboxPollOutcome] = []
        let outcomeLock = NSLock()
        group.enter()
        let worker = Thread {
            let res = concurrentAdapter.pollOnce()
            outcomeLock.lock()
            outcomes.append(res)
            outcomeLock.unlock()
            group.leave()
        }
        worker.qualityOfService = .userInitiated
        worker.start()
        #expect(started.wait(timeout: .now() + 10.0) == .success)
        let secondImmediate = concurrentAdapter.pollOnce()
        #expect(secondImmediate == .skippedInFlight)
        release.signal()
        #expect(group.wait(timeout: .now() + 10.0) == .success)
        #expect(concurrentRunner.maxConcurrentCalls == 1)
        #expect(outcomes == [.initializedCursor(lastSequence: 0)])
    }

    @Test("GET /interactions enforces Bearer auth and returns bounded 50-entry ring buffer")
    func testGetInteractionsAuthAndRingBuffer() throws {
        let port: UInt16 = 47812
        let token = "test-secret-token-value-123456"
        let buffer = InteractionAuditBuffer(capacity: 50, emitOSLog: false)
        for i in 1...60 {
            buffer.record(InteractionAuditEntry(
                eventId: "msg_\(i)",
                timestamp: "2026-12-21T22:00:00Z",
                fromBot: "sakiko",
                toBot: "nyamu",
                kind: "handoff",
                summary: "Event \(i)",
                source: "orca-inbox",
                status: .accepted,
                reason: ""
            ))
        }

        let dispatcher = StageRouteDispatcher(
            port: port,
            authToken: token,
            sessionStore: SessionStore(),
            snapshotContextProvider: { .default },
            onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            interactionAuditBuffer: buffer
        )

        // Unauthenticated request rejected.
        let unauthReq = ParsedHTTPRequest(
            method: "GET",
            path: "/interactions",
            headers: ["host": "127.0.0.1:\(port)"],
            body: Data()
        )
        let unauthResp = dispatcher.handle(unauthReq)
        #expect(unauthResp.statusCode == 401 || unauthResp.statusCode == 403)

        // Authenticated request returns last 50 newest-first (msg_60 ... msg_11).
        let authReq = ParsedHTTPRequest(
            method: "GET",
            path: "/interactions",
            headers: [
                "host": "127.0.0.1:\(port)",
                "authorization": "Bearer \(token)"
            ],
            body: Data()
        )
        let authResp = dispatcher.handle(authReq)
        #expect(authResp.statusCode == 200)
        let obj = try #require(try JSONSerialization.jsonObject(with: authResp.body) as? [String: Any])
        #expect(obj["ok"] as? Bool == true)
        #expect(obj["count"] as? Int == 50)
        let items = try #require(obj["interactions"] as? [[String: Any]])
        #expect(items.first?["event_id"] as? String == "msg_60")
        #expect(items.last?["event_id"] as? String == "msg_11")

        // POST /interaction deduplicates identical event_id and records deduped entry.
        let occurred = Int64(Date().timeIntervalSince1970 * 1000) - 250
        let postBody = try JSONSerialization.data(withJSONObject: [
            "event_id": "msg_http_dup",
            "occurred_at_ms": occurred,
            "from_bot": "sakiko",
            "to_bot": "nyamu",
            "kind": "handoff",
            "summary": "Sync"
        ])
        let postReq = ParsedHTTPRequest(
            method: "POST",
            path: "/interaction",
            headers: [
                "host": "127.0.0.1:\(port)",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: postBody
        )
        let post1 = dispatcher.handle(postReq)
        #expect(buffer.snapshot().first?.jsonObject()["occurred_at_ms"] as? Int64 == occurred)
        let post2 = dispatcher.handle(postReq)
        #expect(post1.statusCode == 200)
        #expect(post2.statusCode == 200)
        let post2Obj = try #require(try JSONSerialization.jsonObject(with: post2.body) as? [String: Any])
        #expect(post2Obj["deduped"] as? Bool == true)
        #expect(buffer.snapshot().first?.status == .deduped)
        #expect(buffer.snapshot().first?.reason == "duplicate_event_id")
    }

    @Test("Snapshot interaction enters receiver bot with no prior state.json coordinates")
    func testSummonReceiverWithoutPersistedCoordinates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = StageConfig.default
        cfg.displayMode = .follow
        cfg.interactionEffectsEnabled = true

        // Empty state.json: neither sakiko nor nyamu has historical coordinates.
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(placements: [:], hiddenBots: [], peekEdges: [:]))

        let clock = FixedSessionClock(wallMs: 20_000)
        let sessionStore = SessionStore(clock: clock)
        let ixSnap = sessionStore.applyHandoff(
            id: "msg_1cd23e5fee59",
            fromBot: "sakiko",
            toBot: "nyamu",
            kind: .handoff,
            summary: "Bot Troupe handoff",
            durationSec: 6.0
        )

        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 100, y: 50, width: 1200, height: 800))

        // Orca frontmost with zero active sessions in descriptorIds -> both unhidden partners summon together.
        let frontmostDecision = StageDisplayDecision(
            visible: true,
            visibleEntityIds: [],
            entities: [],
            windowDecision: WindowTrackDecision(
                visible: true,
                orcaFrontmost: true,
                orcaAppKitFrame: CGRect(x: 100, y: 50, width: 1200, height: 800),
                stageAppKitFrame: CGRect(x: 100, y: 50, width: 1200, height: 800),
                reason: "ok"
            ),
            unrecognizedHostHints: [:],
            reason: "ok"
        )

        let now: Double = 20.0
        sm.applySnapshot(ixSnap, displayDecision: frontmostDecision, now: now)

        let sakiko = try #require(sm.bots["orca:sakiko"])
        let nyamu = try #require(sm.bots["orca:nyamu"])
        #expect(sakiko.isVisibleOnStage == true)
        #expect(nyamu.isVisibleOnStage == true)
        #expect(nyamu.placement == nil)
        #expect(nyamu.x.isFinite && nyamu.x > 0 && nyamu.x < 1200.0)
        #expect(sakiko.activeInteractionId == "msg_1cd23e5fee59")
        #expect(nyamu.activeInteractionId == "msg_1cd23e5fee59")
        #expect(sakiko.bubble?.kind == .interaction)
    }
}

extension OrcaInboxAdapterTests {
    @Test func burstAndMappingRetry() {
        var rows: [[String: Any]] = []
        var offline = true
        let runner = StubOrcaCLIRunner { args, _ in
            if args[0] == "orchestration" {
                return .success(makeEnvelopeJSON(["messages": Array(rows.suffix(Int(args[3])!))]))
            }
            if args[1] == "list" { return .success(makeEnvelopeJSON(["bots": [["name": "alpha"]]])) }
            return offline ? .timeout : .success(makeEnvelopeJSON(["chats": [["id": "abc"]]]))
        }
        let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil), botRefreshCooldownSec: 0, nowProvider: { 1700000001 })
        _ = adapter.pollOnce()
        rows = (1...35).map { ["id": "m\($0)", "sequence": $0, "type": "reply",
                               "from_handle": "orca_session_id:abc", "to_handle": "bot:beta",
                               "occurred_at_ms": 1700000000123] }
        _ = adapter.pollOnce()
        #expect(adapter.currentCursor.lastSequence == 35)
        offline = false
        guard case let .processed(events, seq) = adapter.pollOnce() else { Issue.record("retry failed"); return }
        #expect(events.count == 35)
        #expect(seq == 35)
        #expect(events.first?.occurredAtMs == 1700000000123)
    }
}

extension OrcaInboxAdapterTests {
    @Test func deliveryRetryDoesNotBlockSuccessor() {
        var rows: [[String: Any]] = []
        let runner = StubOrcaCLIRunner { _, _ in .success(makeEnvelopeJSON(["messages": rows])) }
        var attempts: [String] = []
        let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil), deliver: {
            attempts.append($0.eventId)
            return attempts.count != 1
        })
        _ = adapter.pollOnce()
        rows = (1...3).map { ["sequence": $0, "id": "x\($0)", "type": $0 == 1 ? "invalid" : "reply",
                               "from_handle": "bot:a", "to_handle": "bot:b"] }
        rows[0].removeValue(forKey: "id")
        _ = adapter.pollOnce()
        #expect(adapter.currentCursor.lastSequence == 3)
        // The failed row is no longer in the CLI window. Its successor must not skip it.
        rows.removeFirst(2)
        _ = adapter.pollOnce()
        #expect(attempts == ["x2", "x3", "x2"])
        #expect(adapter.currentCursor.lastSequence == 3)
    }

    @Test func inboxTimeAndSourceSurviveSnapshot() throws {
        let store = SessionStore(clock: FixedSessionClock(wallMs: 1700000003123))
        let event = InteractionEvent(eventId: "ix", fromBot: "alpha", toBot: "beta", kind: .question,
            summary: "", source: "orca-inbox", occurredAt: "2023-11-14T22:13:20.123Z")
        let snap = store.applyHandoff(id: event.eventId, fromBot: event.fromBot, toBot: event.toBot,
            source: event.source, occurredAtMs: event.occurredAtMs)
        let ix = try #require(snap.activeInteractions.first)
        #expect(ix.source == "orca-inbox")
        #expect(ix.startedAtMs == 1700000000123)
        #expect(ix.expiresAtMs == 1700000006123)
        let late = store.applyHandoff(id: "old", fromBot: "alpha", toBot: "beta", occurredAtMs: 1700000000000 - 6000)
        #expect(!late.activeInteractions.contains { $0.id == "old" })
    }
}

extension OrcaInboxAdapterTests {
    @Test func conciseCLIResolvesDispatchesWithoutRetainingPreview() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("orca")
        let preview = String(repeating: "BODY_CANARY_", count: 16) + "12345678"
        try """
        #!/bin/sh
        echo "$*" >> "$0.calls"
        case "$2" in
          inbox) echo '{"ok":true,"result":{"messages":[{"sequence":2,"id":"msg_2","kind":"reply","from":"ctx_a","to":"ctx_b","payload":{"run_id":"run_a"},"created_at":"1970-01-01T00:16:39Z","subject":"已核对 token count","body":"\(preview)"}]}}' ;;
          worker-list) echo '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_a","runId":"run_a"},{"dispatchId":"ctx_b","coordinatedFrom":"bot:b"}]}}' ;;
          run-list) echo '{"ok":true,"result":{"runs":[{"id":"run_a","coordinator_handle":"bot:a"}]}}' ;;
          *) exit 9 ;;
        esac
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let runner = SystemOrcaCLIRunner(environment: ["ORCA_PET_STAGE_ORCA_CLI": exe.path])
        let cursor = OrcaInboxCursorStore(fileURL: dir.appendingPathComponent("cursor"))
        cursor.save(.init(initialized: true, lastSequence: 1))
        let buffer = InteractionAuditBuffer(emitOSLog: false)
        let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: cursor, auditBuffer: buffer, nowProvider: { 1000 })
        guard case let .processed(events, _) = adapter.pollOnce() else { Issue.record("poll"); return }
        let calls = try String(contentsOfFile: exe.path + ".calls", encoding: .utf8)
        #expect(calls == ["inbox", "worker-list", "run-list"].map { "orchestration \($0) --limit 100 --json\n" }.joined())
        let event = try #require(events.first)
        #expect(event.fromBot == "orca:a" && event.toBot == "orca:b")
        #expect(event.kind == .reply && event.occurredAtMs == 999000)
        #expect(event.summary == "已核对 token count")
        let dispatcher = StageRouteDispatcher(port: 47812, authToken: "test-secret-token-value-123456",
            sessionStore: SessionStore(), snapshotContextProvider: { .default }, onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true }, onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in }, interactionAuditBuffer: buffer)
        let response = dispatcher.handle(.init(method: "GET", path: "/interactions",
            headers: ["host": "127.0.0.1:47812", "authorization": "Bearer test-secret-token-value-123456"], body: Data()))
        #expect(response.statusCode == 200)
        let diagnostics = String(decoding: response.body, as: UTF8.self)
        #expect(diagnostics.contains("msg_2"))
        for output in [String(describing: events), buffer.snapshot().map(InteractionAuditBuffer.logLine).joined(), diagnostics,
                       try String(contentsOf: #require(cursor.fileURL), encoding: .utf8)] {
            #expect(!output.contains("BODY_CANARY"))
        }
        #expect(runner.runJSON(executablePath: exe.path, arguments: ["unknown"], timeoutSec: 1) == .failed(exitCode: 9))
    }

    @Test func runnerBoundsTimeAndOutput() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("orca")
        try """
        #!/bin/sh
        case "$1" in
          hang) exec /bin/sleep 10 ;;
          flood) exec /usr/bin/head -c 2097153 /dev/zero ;;
        esac
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let runner = SystemOrcaCLIRunner()
        #expect(runner.runJSON(executablePath: exe.path, arguments: ["hang"], timeoutSec: 0.2) == .timeout)
        #expect(runner.runJSON(executablePath: exe.path, arguments: ["flood"], timeoutSec: 3) == .failed(exitCode: -1))
    }

    @Test func newDispatchRefreshesWithinEventLifetime() {
        var sequence = 0
        var now = 1000.0
        let runner = StubOrcaCLIRunner { args, _ in
            switch args[1] {
            case "inbox":
                return .success(makeEnvelopeJSON(["messages": [["sequence": sequence, "id": "msg_\(sequence)",
                    "type": "reply", "from": "ctx_\(sequence)", "to": "bot:b"]]]))
            case "worker-list":
                return .success(makeEnvelopeJSON(["workers": [["dispatchId": "ctx_\(sequence)", "coordinatedFrom": "bot:a"]]]))
            default: return .success(makeEnvelopeJSON(["runs": []]))
            }
        }
        let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil), nowProvider: { now })
        _ = adapter.pollOnce()
        for index in 1...2 {
            sequence = index
            now += 2
            guard case let .processed(events, _) = adapter.pollOnce() else { Issue.record("poll"); return }
            #expect(events.map(\.eventId) == ["msg_\(index)"])
        }
    }

    @Test func technicalSummaries() {
        for text in ["已核对 token count", "Basic checks passed", "Review bearer authentication", "Bearer token parsing"] {
            #expect(InteractionSummarySanitizer.sanitize(text) == text)
            #expect(BubbleLineSanitizer.sanitize(text) == text)
        }
        for text in ["Info Authorization: Bearer tiny", "info bearer tiny", "API key: tiny", "token=abc"] {
            #expect(InteractionSummarySanitizer.sanitize(text) == "")
            #expect(BubbleLineSanitizer.sanitize(text) == nil)
        }
    }

    @Test func independentRetryAndExpiry() {
        var now = 1000.0
        var rows: [[String: Any]] = []
        let runner = StubOrcaCLIRunner { args, _ in
            args[1] == "inbox" ? .success(makeEnvelopeJSON(["messages": rows])) : .timeout
        }
        let audit = InteractionAuditBuffer(emitOSLog: false)
        let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil),
            auditBuffer: audit, nowProvider: { now })
        _ = adapter.pollOnce()
        rows = ["orca_session_id:x", "bot:codex", "bot:group-team"].enumerated().map { index, handle in
            ["sequence": index + 1, "id": "test-\(index)", "type": "reply",
             "from_handle": handle, "to_handle": "bot:b", "occurred_at_ms": 1000000]
        }
        guard case let .processed(events, seq) = adapter.pollOnce() else { Issue.record("poll"); return }
        #expect(seq == 3)
        #expect(events.map(\.fromBot) == ["orca:codex"])
        #expect(events.first?.toBot == "orca:b")
        for _ in 1...3 {
            now += 2
            _ = adapter.pollOnce()
        }
        #expect(audit.snapshot().contains { $0.status == .dropped && $0.reason == "expired" })
        #expect(audit.snapshot().filter { $0.status == .accepted }.count == 1)
        #expect(!runner.calls.joined().contains("--full"))
    }

    @Test func bridgePrivacyScopeAndExpiry() throws {
        #expect(InteractionSummarySanitizer.sanitize("Info Authorization: Bearer tiny") == "")
        let store = SessionStore()
        let buffer = InteractionAuditBuffer(emitOSLog: false)
        let dispatcher = StageRouteDispatcher(port: 47812, authToken: "test-secret-token-value-123456",
            sessionStore: store, snapshotContextProvider: { .default }, onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true }, onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in }, interactionAuditBuffer: buffer)
        let ms = Int64(Date().timeIntervalSince1970 * 1000) - 1000
        func post(_ fields: [String: Any]) throws -> Int {
            let base: [String: Any] = ["event_id": "same", "from_bot": "a", "to_bot": "b", "occurredAtMs": ms]
            return dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/interaction",
                headers: ["host": "127.0.0.1:47812", "authorization": "Bearer test-secret-token-value-123456",
                          "content-type": "application/json"],
                body: try JSONSerialization.data(withJSONObject: base.merging(fields) { _, v in v }))).statusCode
        }
        #expect(try post(["event_id": "Bearer tiny"]) == 400)
        #expect(try post(["event_id": String(repeating: "a", count: 129)]) == 400)
        #expect(try post(["kind": "Bearer tiny"]) == 400)
        #expect(try post(["source": "Bearer tiny"]) == 400)
        #expect(try post(["kind": "Bearer tiny", "from_bot": "/private/tiny"]) == 400)
        #expect(!String(describing: buffer.snapshot()).contains("tiny"))
        #expect(try post(["summon": true]) == 400)
        #expect(try post(["occurredAtMs": ms - 30000]) == 400)
        for source in ["one", "two"] { #expect(try post(["source": source]) == 200) }
        let events = store.snapshot(context: .default).activeInteractions
        #expect(events.map(\.source).sorted() == ["one", "two"])
        #expect(events.allSatisfy { $0.startedAtMs == ms })
    }
}

@Test func conciseInboxAnchorsWithoutSequenceAndDoesNotReplay() {
    func row(_ id: String) -> [String: Any] {
        ["id": id, "type": "reply", "from": "bot:a", "to": "bot:b",
         "handled": false, "subject": "Swift 测试通过", "body": "BODY_CANARY"]
    }
    var rows = [row("msg_old")]
    let runner = StubOrcaCLIRunner { _, _ in .success(makeEnvelopeJSON(["messages": rows])) }
    let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil))
    #expect(adapter.pollOnce() == .initializedCursor(lastSequence: 0))
    rows.insert(row("msg_new"), at: 0)
    guard case let .processed(events, _) = adapter.pollOnce() else { Issue.record("poll"); return }
    #expect(events.map(\.eventId) == ["msg_new"])
    #expect(events.first?.summary == "Swift 测试通过")
    #expect(!String(describing: events).contains("BODY_CANARY"))
    rows.reverse()
    #expect(adapter.pollOnce() == .processed(emitted: [], lastSequence: 0))
}

@Test func structuredStatusReplies() {
    var now: TimeInterval = 1000
    var rows: [[String: Any]] = []
    let runner = StubOrcaCLIRunner { args, _ in
        if args[1] == "inbox" { return .success(makeEnvelopeJSON(["messages": rows])) }
        if args[1] == "run-list" { return .success(makeEnvelopeJSON(["runs": [["id": "opaque"]]])) }
        return .success(makeEnvelopeJSON(["workers": []]))
    }
    let adapter = OrcaInboxAdapter(cliRunner: runner, cursorStore: .init(fileURL: nil), nowProvider: { now })
    _ = adapter.pollOnce()
    func status(_ id: String, _ key: Any, to: String = "run:opaque", from: String = "bot:b") -> [String: Any] {
        ["id": id, "type": "status", "from": from, "to": to, "payload": ["requestId": key], "subject": "ignored"]
    }
    rows = [status("direct", "arbitrary key", to: "bot:a"), status("blank", "  ", to: "bot:a"),
            status("number", 123, to: "bot:a"), ["id": "plain", "type": "status", "from": "bot:b", "to": "bot:a"],
            status("same-poll", "opaque-key"),
            ["id": "opaque-key", "type": "question", "from": "bot:a", "to": "bot:b"]]
    guard case let .processed(first, _) = adapter.pollOnce() else { Issue.record("poll"); return }
    #expect(first.map(\.eventId) == ["direct", "opaque-key", "same-poll"])
    #expect(first.first?.kind == .reply)
    #expect(first.first?.summary == "")
    rows = [status("matched", "opaque-key"), status("unknown", "missing"), status("wrong", "opaque-key", from: "bot:c")]
    guard case let .processed(events, _) = adapter.pollOnce() else { Issue.record("poll"); return }
    #expect(events.map(\.eventId) == ["matched"])
    #expect(events.first?.kind == .reply)
    #expect(events.first?.fromBot == "orca:b")
    #expect(events.first?.toBot == "orca:a")
    now += 601
    rows = [status("expired", "opaque-key")]
    #expect(adapter.pollOnce() == .processed(emitted: [], lastSequence: 0))
}
