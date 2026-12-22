import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Stage Contracts Tests")
struct ContractTests {

    @Test("Event v2 encodes and decodes strict snake_case JSON and drops unknown sensitive fields")
    func testEventV2RoundTripAndSensitiveFieldExclusion() throws {
        let event = Event(
            source: .hook,
            harness: .codex,
            eventId: "evt_001",
            occurredAtMs: 1_766_179_010_123,
            state: .asking,
            sessionId: "sess-alpha",
            turnId: "turn-02",
            seq: 7,
            activity: .asking,
            cwdBasename: "repo-demo",
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 4210,
            hostStartedAt: 1_766_178_000_000,
            connectionId: "conn-1",
            callId: "call-9",
            parentSessionId: nil,
            bot: nil,
            displayName: nil,
            outcome: nil,
            toolCount: 3,
            bigTask: false
        )

        #expect(event.validate(nowMs: 1_766_179_011_000).isEmpty)
        #expect(event.urgency == .asking)
        #expect(event.dedupKey == "codex|evt_001")
        #expect(!event.isNestedUnderParent)

        let data = try JSONEncoder().encode(event)
        let rawObject = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(rawObject["v"] as? Int == 2)
        #expect(rawObject["type"] as? String == "agent.status")
        #expect(rawObject["source"] as? String == "hook")
        #expect(rawObject["harness"] as? String == "codex")
        #expect(rawObject["event_id"] as? String == "evt_001")
        #expect(rawObject["occurred_at_ms"] as? Int64 == 1_766_179_010_123)
        #expect(rawObject["session_id"] as? String == "sess-alpha")
        #expect(rawObject["turn_id"] as? String == "turn-02")
        #expect(rawObject["cwd_basename"] as? String == "repo-demo")
        #expect(rawObject["host_bundle"] as? String == "com.mitchellh.ghostty")
        #expect(rawObject["host_pid"] as? Int == 4210)
        #expect(rawObject["host_started_at"] as? Int64 == 1_766_178_000_000)
        #expect(rawObject["connection_id"] as? String == "conn-1")
        #expect(rawObject["call_id"] as? String == "call-9")
        #expect(rawObject["tool_count"] as? Int == 3)
        #expect(rawObject["big_task"] as? Bool == false)
        for forbidden in StageProtocol.forbiddenSensitiveFieldNames {
            #expect(rawObject[forbidden] == nil)
        }

        let decoded = try JSONDecoder().decode(Event.self, from: data)
        #expect(decoded == event)

        // Incoming payload carrying forbidden legacy fields must not retain or re-encode them.
        var injected = rawObject
        injected["prompt"] = "should-be-dropped"
        injected["message"] = "should-be-dropped"
        injected["cwd"] = "/path/to/private/repo-demo"
        injected["args"] = ["secret": "value"]
        let injectedData = try JSONSerialization.data(withJSONObject: injected)
        let stripped = try JSONDecoder().decode(Event.self, from: injectedData)
        #expect(stripped == event)
        let reencoded = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(stripped)) as? [String: Any]
        )
        #expect(reencoded["prompt"] == nil)
        #expect(reencoded["message"] == nil)
        #expect(reencoded["cwd"] == nil)
        #expect(reencoded["args"] == nil)
    }

    @Test("Event v2 rejects wrong event type, source, and non-canonical harness aliases")
    func testEventStrictV2Decoding() {
        let badTypeJSON = Data("""
        {"v":2,"type":"workspace.changed","source":"orca","harness":"orca","event_id":"e1","occurred_at_ms":1000,"state":"working"}
        """.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Event.self, from: badTypeJSON)
        }

        let badSourceJSON = Data("""
        {"v":2,"type":"agent.status","source":"plugin","harness":"codex","event_id":"e2","occurred_at_ms":1000,"state":"working"}
        """.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Event.self, from: badSourceJSON)
        }

        // Legacy alias "claude" must be rejected by strict v2 contract decoding (handled by decoder slice).
        let aliasHarnessJSON = Data("""
        {"v":2,"type":"agent.status","source":"hook","harness":"claude","event_id":"e3","occurred_at_ms":1000,"state":"working"}
        """.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Event.self, from: aliasHarnessJSON)
        }

        let negativeSeqJSON = Data("""
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"e4","occurred_at_ms":1000,"state":"working","seq":-1}
        """.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Event.self, from: negativeSeqJSON)
        }
    }

    @Test("Event validation enforces version, timestamps, safe basename, bundle ID, PID, seq, and display name")
    func testEventValidationErrors() {
        let invalid = Event(
            v: 1,
            source: .hook,
            harness: .claudeCode,
            eventId: "   ",
            occurredAtMs: 0,
            state: .working,
            seq: StageProtocol.maxSafeJSONInteger + 1,
            cwdBasename: "../secret/repo",
            hostBundle: "bad bundle/id",
            hostPid: -3,
            hostStartedAt: -10,
            bot: "---",
            displayName: "line1\nline2",
            toolCount: -1
        )
        let errors = invalid.validate(nowMs: 1_000_000)
        #expect(errors.contains(.unsupportedVersion(1)))
        #expect(errors.contains(.invalidEventId))
        #expect(errors.contains(.nonPositiveTimestamp(0)))
        #expect(errors.contains(.sequenceOutOfSafeRange(StageProtocol.maxSafeJSONInteger + 1)))
        #expect(errors.contains(.invalidBasename))
        #expect(errors.contains(.invalidHostBundle))
        #expect(errors.contains(.invalidHostPid(-3)))
        #expect(errors.contains(.invalidHostStartedAt(-10)))
        #expect(errors.contains(.negativeToolCount(-1)))
        #expect(errors.contains(.invalidBotIdentifier))
        #expect(errors.contains(.invalidDisplayName))

        let futureEvent = Event(
            source: .hook,
            harness: .codex,
            eventId: "evt_future",
            occurredAtMs: 100_000,
            state: .working
        )
        #expect(futureEvent.validate(nowMs: 50_000) == [.timestampTooFarInFuture(100_000)])
    }

    @Test("Harness registry defines seven tools, Orca, and isolated external namespace")
    func testHarnessRegistryAndFlags() {
        #expect(HarnessID.sevenTools.count == 7)
        #expect(HarnessID.firstClassHarnesses.count == 8)
        #expect(HarnessID.allCases.count == 10)
        #expect(!HarnessID.sevenTools.contains(.orca))
        #expect(!HarnessID.sevenTools.contains(.paseo))
        #expect(!HarnessID.sevenTools.contains(.external))
        #expect(HarnessID.orca.isOrca)
        #expect(HarnessID.external.isIsolatedExternal)
        #expect(!HarnessID.external.isFirstClass)
        #expect(HarnessID.codex.requiresHookTrustStep)
        #expect(!HarnessID.claudeCode.requiresHookTrustStep)
        #expect(!HarnessID.antigravity.supportsPreToolHook)
        #expect(!HarnessID.cursor.supportsPreToolHook)
        #expect(HarnessID.claudeCode.supportsPreToolHook)
        #expect(HarnessID.geminiCLI.integrationKey == "gemini")
        #expect(HarnessID.deepseekHarness.integrationKey == "dsh")
        #expect(HarnessID.orca.integrationKey == nil)
        #expect(HarnessID.external.integrationKey == nil)
        for harness in HarnessID.allCases {
            #expect(BotRGB(hexString: harness.defaultAccentColorHex) != nil)
        }
    }

    @Test("SessionKey aggregates non-Orca by (harness, session_id), namespaces Orca bots, and downgrades anonymous events")
    func testSessionKeyNamespacingAndAnonymousFallback() throws {
        // Non-Orca strips botNamespace even on init or JSON decode.
        let codexKey = SessionKey(harness: .codex, sessionId: "s-1", botNamespace: "ignored-bot")
        #expect(codexKey.botNamespace == nil)
        #expect(codexKey.entityId == "codex")
        #expect(codexKey.canonicalKey == "codex/s-1")
        #expect(!codexKey.isAnonymous)
        #expect(!codexKey.isIsolatedExternal)

        let rawNonOrcaJSON = Data("""
        {"harness":"claude-code","session_id":"s-2","bot_namespace":"worker-a"}
        """.utf8)
        let decodedNonOrca = try JSONDecoder().decode(SessionKey.self, from: rawNonOrcaJSON)
        #expect(decodedNonOrca.botNamespace == nil)
        #expect(decodedNonOrca.canonicalKey == "claude-code/s-2")

        // Orca namespaces named Bots.
        let orcaKey = SessionKey(harness: .orca, sessionId: "s-3", botNamespace: "Worker A")
        #expect(orcaKey.botNamespace == "worker-a")
        #expect(orcaKey.entityId == "orca:worker-a")
        #expect(orcaKey.canonicalKey == "orca/worker-a/s-3")

        // External stays isolated from first-class harnesses.
        let externalKey = SessionKey(harness: .external, sessionId: "s-1")
        #expect(externalKey.isIsolatedExternal)
        #expect(externalKey != codexKey)
        #expect(externalKey.canonicalKey == "external/s-1")

        // Anonymous fallback precedence: connection_id -> (host_pid, host_started_at) -> anon:default.
        let anonConn = SessionKey.anonymous(
            harness: .codex,
            connectionId: "conn-42",
            hostPid: 100,
            hostStartedAtMs: 5000
        )
        #expect(anonConn.isAnonymous)
        #expect(anonConn.sessionId == "anon:conn:conn-42")

        let anonHost = SessionKey.anonymous(
            harness: .codex,
            connectionId: nil,
            hostPid: 100,
            hostStartedAtMs: 5000
        )
        #expect(anonHost.isAnonymous)
        #expect(anonHost.sessionId == "anon:host:100:5000")

        let anonDefault = SessionKey.anonymous(harness: .codex, hostPid: 100, hostStartedAtMs: nil)
        #expect(anonDefault.isAnonymous)
        #expect(anonDefault.sessionId == SessionKey.defaultAnonymousSessionId)

        // Event.sessionKey uses the same rules.
        let anonEvent = Event(
            source: .hook,
            harness: .geminiCLI,
            eventId: "evt_anon",
            occurredAtMs: 2_000,
            state: .working,
            connectionId: "conn-gem"
        )
        #expect(anonEvent.sessionKey.canonicalKey == "gemini-cli/anon:conn:conn-gem")
    }

    @Test("Urgency precedence, watchdog TTLs, badge count, tie-break, and late event rules match spec")
    func testAggregationPolicyConstantsAndArbitration() {
        #expect(UrgencyLevel.asking > UrgencyLevel.failed)
        #expect(UrgencyLevel.failed > UrgencyLevel.working)
        #expect(UrgencyLevel.working > UrgencyLevel.done)
        #expect(UrgencyLevel.done > UrgencyLevel.idle)

        #expect(UrgencyLevel.from(state: .asking) == .asking)
        #expect(UrgencyLevel.from(state: .waiting) == .asking)
        #expect(UrgencyLevel.from(state: .blocked) == .asking)
        #expect(UrgencyLevel.from(state: .failed) == .failed)
        #expect(UrgencyLevel.from(state: .working) == .working)
        #expect(UrgencyLevel.from(state: .done) == .done)
        #expect(UrgencyLevel.from(state: .idle) == .idle)

        #expect(UrgencyLevel.asking.ttlSeconds == 600.0)
        #expect(UrgencyLevel.failed.ttlSeconds == 12.0)
        #expect(UrgencyLevel.working.ttlSeconds == 180.0)
        #expect(UrgencyLevel.done.ttlSeconds == 6.0)
        #expect(UrgencyLevel.idle.ttlSeconds == 0.0)

        #expect(SessionAggregationPolicy.expiresAtMs(urgency: .asking, occurredAtMs: 1_000) == 601_000)
        #expect(SessionAggregationPolicy.expiresAtMs(urgency: .failed, occurredAtMs: 1_000) == 13_000)
        #expect(SessionAggregationPolicy.expiresAtMs(urgency: .working, occurredAtMs: 1_000) == 181_000)
        #expect(SessionAggregationPolicy.expiresAtMs(urgency: .done, occurredAtMs: 1_000) == 7_000)
        #expect(SessionAggregationPolicy.expiresAtMs(urgency: .idle, occurredAtMs: 1_000) == nil)

        // Badge counts only asking + working.
        let urgencies: [UrgencyLevel] = [.asking, .working, .failed, .done, .idle]
        #expect(SessionAggregationPolicy.badgeCount(urgencies: urgencies) == 2)
        #expect(SessionAggregationPolicy.shouldShowBadge(count: 2))
        #expect(!SessionAggregationPolicy.shouldShowBadge(count: 1))
        #expect(SessionAggregationPolicy.badgeCount(urgencies: [.failed, .done, .idle]) == 0)

        let k1 = SessionKey(harness: .codex, sessionId: "s1")
        let k2 = SessionKey(harness: .codex, sessionId: "s2")
        let askingOld = SessionAggregationPolicy.ArbitrationKey(urgency: .asking, occurredAtMs: 100, eventId: "z", sessionKey: k1)
        let workingNew = SessionAggregationPolicy.ArbitrationKey(urgency: .working, occurredAtMs: 999, eventId: "a", sessionKey: k2)
        #expect(SessionAggregationPolicy.isHigherPriority(askingOld, than: workingNew))

        let workingOlder = SessionAggregationPolicy.ArbitrationKey(urgency: .working, occurredAtMs: 500, eventId: "a", sessionKey: k1)
        #expect(SessionAggregationPolicy.isHigherPriority(workingNew, than: workingOlder))

        let workingSameTsIdA = SessionAggregationPolicy.ArbitrationKey(urgency: .working, occurredAtMs: 999, eventId: "a", sessionKey: k2)
        let workingSameTsIdB = SessionAggregationPolicy.ArbitrationKey(urgency: .working, occurredAtMs: 999, eventId: "b", sessionKey: k1)
        #expect(SessionAggregationPolicy.isHigherPriority(workingSameTsIdA, than: workingSameTsIdB))

        // Late-event checks: sequence wins within same turn; timestamp otherwise.
        #expect(SessionAggregationPolicy.isLateEvent(
            incomingTurnId: "t1", incomingSeq: 3, incomingOccurredAtMs: 9_000,
            currentTurnId: "t1", currentSeq: 4, currentOccurredAtMs: 8_000
        ))
        #expect(!SessionAggregationPolicy.isLateEvent(
            incomingTurnId: "t1", incomingSeq: 5, incomingOccurredAtMs: 7_000,
            currentTurnId: "t1", currentSeq: 4, currentOccurredAtMs: 8_000
        ))
        #expect(SessionAggregationPolicy.isLateEvent(
            incomingTurnId: "t1", incomingSeq: nil, incomingOccurredAtMs: 7_000,
            currentTurnId: "t2", currentSeq: nil, currentOccurredAtMs: 8_000
        ))
    }

    @Test("HostBinding guards against PID reuse and never falls back to Orca")
    func testHostBindingSafety() throws {
        #expect(!StageProtocol.allowHostFallbackToOrca)

        let exact = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 4210,
            hostStartedAtMs: 1_000_000,
            displayName: "Ghostty"
        )
        #expect(exact.confidence == .exactPID)
        #expect(exact.verified)
        #expect(exact.canSafelyFocus)
        #expect(exact.matchesRunningProcess(
            bundleId: "com.mitchellh.ghostty",
            pid: 4210,
            startedAtMs: 1_000_500
        ) == nil)
        #expect(exact.matchesRunningProcess(
            bundleId: "com.stablyai.orca",
            pid: 4210,
            startedAtMs: 1_000_000
        ) == .bundleMismatch)
        #expect(exact.matchesRunningProcess(
            bundleId: "com.mitchellh.ghostty",
            pid: 4210,
            startedAtMs: 2_500_000
        ) == .pidMismatch)

        let bundleOnly = HostBinding.fromEvent(
            hostBundle: "com.googlecode.iterm2",
            hostPid: nil,
            hostStartedAtMs: nil
        )
        #expect(bundleOnly.confidence == .bundleOnly)
        #expect(bundleOnly.canSafelyFocus)

        let unbound = HostBinding.unbound
        #expect(!unbound.canSafelyFocus)
        #expect(unbound.matchesRunningProcess(
            bundleId: "com.stablyai.orca",
            pid: 99,
            startedAtMs: 100
        ) == .unbound)

        let encoded = try JSONEncoder().encode(exact)
        let decoded = try JSONDecoder().decode(HostBinding.self, from: encoded)
        #expect(decoded == exact)
    }

    @Test("HostBinding rejects half-missing and invalid host metadata to align with slice 04")
    func testHostBindingPartialAndInvalidAlignment() throws {
        // Two half-missing cases (pid only, started_at only) with valid bundle.
        let pidOnly = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 4210,
            hostStartedAtMs: nil
        )
        #expect(!pidOnly.canSafelyFocus)
        #expect(!pidOnly.isExactPIDCandidate)
        #expect(!pidOnly.isPureBundleCandidate)
        #expect(pidOnly.hasPartialOrInvalidPIDMetadata)
        #expect(!pidOnly.verified)
        #expect(pidOnly.pid == 4210)
        #expect(pidOnly.startedAtMs == nil)
        #expect(pidOnly.matchesRunningProcess(
            bundleId: "com.mitchellh.ghostty",
            pid: 4210,
            startedAtMs: 1_000_000
        ) == .unbound)

        let startedOnly = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: nil,
            hostStartedAtMs: 1_000_000
        )
        #expect(!startedOnly.canSafelyFocus)
        #expect(!startedOnly.isExactPIDCandidate)
        #expect(!startedOnly.isPureBundleCandidate)
        #expect(startedOnly.hasPartialOrInvalidPIDMetadata)
        #expect(!startedOnly.verified)
        #expect(startedOnly.pid == nil)
        #expect(startedOnly.startedAtMs == 1_000_000)
        #expect(startedOnly.matchesRunningProcess(
            bundleId: "com.mitchellh.ghostty",
            pid: 4210,
            startedAtMs: 1_000_000
        ) == .unbound)

        // Half-missing without bundle collapses to unbound.
        let pidOnlyNoBundle = HostBinding.fromEvent(hostBundle: nil, hostPid: 4210, hostStartedAtMs: nil)
        let startedOnlyNoBundle = HostBinding.fromEvent(hostBundle: nil, hostPid: nil, hostStartedAtMs: 1_000_000)
        #expect(pidOnlyNoBundle == .unbound)
        #expect(startedOnlyNoBundle == .unbound)
        #expect(!pidOnlyNoBundle.canSafelyFocus)
        #expect(!startedOnlyNoBundle.canSafelyFocus)

        // Invalid numeric values must never scrub into a clean bundle-only candidate.
        let zeroPid = HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 0, hostStartedAtMs: nil)
        let negPid = HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: -5, hostStartedAtMs: 1_000_000)
        let zeroStart = HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 4210, hostStartedAtMs: 0)
        let negStart = HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: nil, hostStartedAtMs: -9)
        for bad in [zeroPid, negPid, zeroStart, negStart] {
            #expect(!bad.canSafelyFocus)
            #expect(!bad.isExactPIDCandidate)
            #expect(!bad.isPureBundleCandidate)
            #expect(bad.hasPartialOrInvalidPIDMetadata)
            #expect(!bad.verified)
        }
        #expect(zeroPid.pid == 0)
        #expect(negPid.pid == -5)
        #expect(zeroStart.startedAtMs == 0)
        #expect(negStart.startedAtMs == -9)

        // Non-reverse-DNS slug, unsafe bundle, missing bundle with PID pair, unverified flags, and PID-carrying bundle/hint.
        let slug = HostBinding.fromEvent(hostBundle: "codex", hostPid: nil, hostStartedAtMs: nil)
        let unsafeBundle = HostBinding.fromEvent(hostBundle: "bad bundle/id", hostPid: nil, hostStartedAtMs: nil)
        let barePidPair = HostBinding.fromEvent(hostBundle: nil, hostPid: 4210, hostStartedAtMs: 1_000_000)
        let unverifiedExact = HostBinding(bundleId: "com.mitchellh.ghostty", pid: 4210, startedAtMs: 1_000_000, confidence: .exactPID, verified: false)
        let unverifiedBundle = HostBinding(bundleId: "com.mitchellh.ghostty", confidence: .bundleOnly, verified: false)
        let pidInBundleOnly = HostBinding(bundleId: "com.mitchellh.ghostty", pid: 4210, startedAtMs: 1_000_000, confidence: .bundleOnly, verified: true)
        let pidInTerminalHint = HostBinding(bundleId: "com.mitchellh.ghostty", pid: 4210, startedAtMs: 1_000_000, confidence: .terminalHint, verified: true)
        let negPidInit = HostBinding(bundleId: "com.mitchellh.ghostty", pid: -1, startedAtMs: nil, confidence: .bundleOnly, verified: true)
        let slugInit = HostBinding(bundleId: "codex", confidence: .bundleOnly, verified: true)
        for bad in [slug, unsafeBundle, barePidPair, unverifiedExact, unverifiedBundle, pidInBundleOnly, pidInTerminalHint, negPidInit, slugInit] {
            #expect(!bad.canSafelyFocus)
            #expect(!bad.isExactPIDCandidate)
            #expect(!bad.isPureBundleCandidate)
        }
        #expect(pidInBundleOnly.hasPartialOrInvalidPIDMetadata)
        #expect(pidInTerminalHint.hasPartialOrInvalidPIDMetadata)
        #expect(negPidInit.pid == -1)

        // JSON decode must preserve partial/invalid metadata and keep canSafelyFocus == false.
        let decodedPartial = try JSONDecoder().decode(
            HostBinding.self,
            from: Data("""
            {"bundle_id":"com.mitchellh.ghostty","pid":4210,"confidence":"bundle_only","verified":true}
            """.utf8)
        )
        #expect(decodedPartial.pid == 4210)
        #expect(decodedPartial.startedAtMs == nil)
        #expect(!decodedPartial.canSafelyFocus)
        #expect(decodedPartial.hasPartialOrInvalidPIDMetadata)

        // Overflow-safe start timestamp comparison in matchesRunningProcess.
        let extreme = HostBinding(
            bundleId: "com.apple.Terminal",
            pid: 300,
            startedAtMs: 1,
            confidence: .exactPID,
            verified: true
        )
        #expect(extreme.matchesRunningProcess(
            bundleId: "com.apple.Terminal",
            pid: 300,
            startedAtMs: Int64.max
        ) == .pidMismatch)
        #expect(extreme.matchesRunningProcess(
            bundleId: "com.apple.Terminal",
            pid: 0,
            startedAtMs: 1
        ) == .pidMismatch)

        // Pure slice-04 parity check with a stub inspector/activator.
        final class StubInspector: HostProcessInspecting {
            let candidates: [HostProcessCandidate]
            init(candidates: [HostProcessCandidate]) { self.candidates = candidates }
            func currentUserID() -> UInt32 { 501 }
            func frontmostCandidate() -> HostProcessCandidate? { candidates.first }
            func runningCandidates() -> [HostProcessCandidate] { candidates }
        }
        final class StubActivator: HostAppActivating, @unchecked Sendable {
            var calls = 0
            func activate(pid: Int32, bundleId: String) -> Bool {
                calls += 1
                return true
            }
        }
        let ghostty = HostProcessCandidate(
            pid: 4210,
            uid: 501,
            bundleId: "com.mitchellh.ghostty",
            infoPlistBundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            executablePath: "/Applications/Ghostty.app/Contents/MacOS/ghostty",
            startedAtMs: 1_000_000,
            isRegularApp: true,
            isTerminated: false
        )
        let inspector = StubInspector(candidates: [ghostty])
        let activator = StubActivator()
        #expect(WindowTrackerCore.focusHost(binding: pidOnly, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: startedOnly, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: zeroPid, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: negPid, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: zeroStart, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: negStart, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: negPidInit, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: decodedPartial, inspector: inspector, activator: activator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: slugInit, inspector: inspector, activator: activator).failure == .invalidBundleId)
        #expect(activator.calls == 0)

        // Paired valid control focuses exact live PID.
        let paired = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 4210,
            hostStartedAtMs: 1_000_000
        )
        #expect(paired.isExactPIDCandidate)
        #expect(!paired.isPureBundleCandidate)
        #expect(!paired.hasPartialOrInvalidPIDMetadata)
        #expect(paired.canSafelyFocus)
        let pairedOutcome = WindowTrackerCore.focusHost(binding: paired, inspector: inspector, activator: activator)
        #expect(pairedOutcome.focused)
        #expect(activator.calls == 1)

        // Pure bundle control is a candidate only, still requiring live-process verification.
        let pureBundle = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: nil,
            hostStartedAtMs: nil
        )
        #expect(pureBundle.isPureBundleCandidate)
        #expect(!pureBundle.isExactPIDCandidate)
        #expect(!pureBundle.hasPartialOrInvalidPIDMetadata)
        #expect(pureBundle.canSafelyFocus)
        let pureOutcome = WindowTrackerCore.focusHost(binding: pureBundle, inspector: inspector, activator: activator)
        #expect(pureOutcome.focused)
        #expect(activator.calls == 2)

        let pureHint = HostBinding(bundleId: "com.mitchellh.ghostty", confidence: .terminalHint, verified: false)
        #expect(pureHint.isPureBundleCandidate)
        #expect(pureHint.canSafelyFocus)
        #expect(WindowTrackerCore.focusHost(binding: pureHint, inspector: inspector, activator: activator).focused)
        #expect(activator.calls == 3)

        // Untrusted reverse-DNS bundle passes structural check as a candidate, but fails final live verification.
        let untrustedBundle = HostBinding.fromEvent(
            hostBundle: "com.apple.Safari",
            hostPid: nil,
            hostStartedAtMs: nil
        )
        #expect(untrustedBundle.isPureBundleCandidate)
        #expect(untrustedBundle.canSafelyFocus)
        #expect(WindowTrackerCore.focusHost(binding: untrustedBundle, inspector: inspector, activator: activator).failure == .untrustedHost)
        #expect(activator.calls == 3)

        // Pure bundle candidate also fails final live check when multiple regular instances exist.
        let secondGhostty = HostProcessCandidate(
            pid: 4211,
            uid: 501,
            bundleId: "com.mitchellh.ghostty",
            infoPlistBundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            executablePath: "/Applications/Ghostty.app/Contents/MacOS/ghostty",
            startedAtMs: 1_000_000,
            isRegularApp: true,
            isTerminated: false
        )
        #expect(WindowTrackerCore.focusHost(
            binding: pureBundle,
            inspector: StubInspector(candidates: [ghostty, secondGhostty]),
            activator: activator
        ).failure == .ambiguousMultipleInstances)
        #expect(activator.calls == 3)
    }

    @Test("Snapshot enforces real handshake verification, Orca-only named bots, path redaction, and round-trip JSON")
    func testSnapshotHandshakeAndRedaction() throws {
        let pendingConn = HarnessConnectionSnapshot(
            state: .pendingHandshake,
            connectionId: "conn-1",
            hookWrittenAtMs: 10_000,
            lastHandshakeAtMs: nil,
            lastEventAtMs: nil
        )
        #expect(!pendingConn.isHandshakeVerified)

        // Old handshake from before hook reinstall must not pass verification.
        let staleConn = HarnessConnectionSnapshot(
            state: .connected,
            connectionId: "conn-1",
            hookWrittenAtMs: 10_000,
            lastHandshakeAtMs: 9_999,
            lastEventAtMs: 9_999
        )
        #expect(!staleConn.isHandshakeVerified)

        let verifiedConn = HarnessConnectionSnapshot(
            state: .connected,
            connectionId: "conn-2",
            hookWrittenAtMs: 10_000,
            lastHandshakeAtMs: 10_500,
            lastEventAtMs: 12_000
        )
        #expect(verifiedConn.isHandshakeVerified)

        let namedBot = NamedBotSnapshot(
            botId: "Worker A",
            displayName: "Worker A",
            accentColorHex: "#6C9BD2",
            urgency: .asking,
            activity: .asking,
            badgeCount: 1,
            assignedPetPackId: "procedural-worker-a",
            assignedPetName: "Built-in Pixel",
            isProcedural: true
        )
        let codex = HarnessSnapshot(
            harness: .codex,
            detected: true,
            connection: pendingConn,
            urgency: .working,
            activeSessionCount: 2,
            badgeCount: 2,
            sessions: [],
            namedBots: [namedBot],
            assignedPetPackId: "procedural-codex",
            assignedPetName: "Built-in Pixel",
            isProcedural: true
        )
        #expect(codex.namedBots.isEmpty)
        #expect(codex.shouldShowBadge)

        let orca = HarnessSnapshot(
            harness: .orca,
            detected: true,
            connection: verifiedConn,
            urgency: .asking,
            activeSessionCount: 1,
            badgeCount: 1,
            namedBots: [namedBot],
            assignedPetPackId: "procedural-orca",
            assignedPetName: "Built-in Pixel",
            isProcedural: true
        )
        #expect(orca.namedBots.count == 1)
        #expect(!orca.shouldShowBadge)

        let diag = DiagnosticsSummary(
            tokenHealth: .ok,
            uptimeSec: 42.5,
            configPathDisplay: "/Users/example/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
        #expect(diag.configPathDisplay == "~/.config/orca-pet-stage/config.json")

        let legacyInteraction = StageInteraction(
            id: "ix-1",
            fromBot: "planner",
            toBot: "worker-a",
            kind: .handoff,
            summary: "line1\nline2",
            startedAt: 100.0,
            expiresAt: 107.0,
            source: "orca"
        )
        let snapshot = Snapshot(
            generatedAtMs: 12_500,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .en,
            harnesses: [codex, orca],
            activeInteractions: [InteractionSummary(from: legacyInteraction)],
            orcaSplitNamedBots: true,
            diagnostics: diag
        )
        #expect(snapshot.hasAnyAsking)
        #expect(snapshot.totalActiveSessions == 3)
        #expect(snapshot.totalBadgeCount == 3)
        #expect(snapshot.connectedHarnessCount == 1)
        #expect(!snapshot.firstRunOnboardingNeeded)
        #expect(snapshot.activeInteractions.first?.summary == "line1 line2")

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(Snapshot.self, from: data)
        #expect(decoded == snapshot)
        #expect(decoded.harnesses[0].namedBots.isEmpty)
        #expect(decoded.diagnostics.configPathDisplay == "~/.config/orca-pet-stage/config.json")
    }

    @Test("StageAction bridges legacy context menu actions and SettingsIntent redacts custom voice secrets")
    func testStageActionAndSettingsIntent() {
        #expect(StageAction.fromLegacy(.hideBot(botId: "codex")) == .setHidden(target: .harness(.codex), hidden: true))
        #expect(StageAction.fromLegacy(.hideBot(botId: "worker-a")) == .setHidden(target: .orcaBot(botId: "worker-a"), hidden: true))
        #expect(StageAction.fromLegacy(.resetPositions) == .recallAllPets)
        #expect(StageAction.fromLegacy(.closeStage) == .pause(durationSec: nil))
        #expect(StageAction.fromLegacy(.unpeek(botId: "cursor")) == .unpeek(target: .harness(.cursor)))
        #expect(StageAction.fromLegacy(.freeRoam(botId: "orca")) == .freeRoam(target: .harness(.orca)))

        let customVoice = SettingsIntent.setVoice(.custom(endpointOrCommand: "secret-cmd --token abc"))
        #expect(customVoice.tab == .behavior)
        #expect(customVoice.requiresLocalPrivilege)
        #expect(!customVoice.redactedDescription.contains("secret-cmd"))
        #expect(!customVoice.redactedDescription.contains("abc"))

        #expect(!SettingsIntent.setFollowHostApps(follow: true).requiresLocalPrivilege)
        #expect(SettingsIntent.previewIntegration(harness: .codex).tab == .pets)
        #expect(SettingsIntent.applyIntegration(planId: "plan-1").requiresLocalPrivilege)
        #expect(SettingsIntent.openConfigFile.tab == .advanced)
        #expect(SettingsIntent.openConfigFile.requiresLocalPrivilege)
    }

    @Test("IntegrationPlan round-trips diff preview, backup metadata, and Codex trust note")
    func testIntegrationPlanRoundTrip() throws {
        let change = IntegrationFileChange(
            targetPath: "~/.codex/hooks.json",
            changeKind: .modify,
            backupPath: "~/.codex/hooks.json.bak.20261219T000000Z",
            unifiedDiff: "+  \"command\": \"~/.local/share/orca-pet-stage/bin/notify-stage.sh --codex-notify\"",
            preservesExistingEntries: true
        )
        let plan = IntegrationPlan(
            planId: "plan-codex-1",
            harness: .codex,
            operation: .install,
            createdAtMs: 1_766_179_000_000,
            stableHelperPath: "~/.local/share/orca-pet-stage/bin/notify-stage.sh",
            files: [change],
            expectedConnectionId: "conn-codex-1"
        )
        #expect(plan.requiresUserTrustStep)
        #expect(plan.trustInstruction?.contains("/hooks") == true)
        #expect(plan.handshakeRequired)
        #expect(plan.hasFileChanges)

        let planData = try JSONEncoder().encode(plan)
        let decodedPlan = try JSONDecoder().decode(IntegrationPlan.self, from: planData)
        #expect(decodedPlan == plan)

        let result = IntegrationApplyResult(
            planId: plan.planId,
            harness: .codex,
            operation: .install,
            applied: true,
            backupPaths: ["~/.codex/hooks.json.bak.20261219T000000Z"],
            connectionState: .pendingHandshake,
            expectedConnectionId: plan.expectedConnectionId
        )
        let resData = try JSONEncoder().encode(result)
        let decodedRes = try JSONDecoder().decode(IntegrationApplyResult.self, from: resData)
        #expect(decodedRes == result)
        #expect(decodedRes.connectionState == .pendingHandshake)
    }

    @Test("v1.1 contracts: Event.summary, BubbleLineSanitizer, pixelParticlesEnabled, and InteractionSummary.replySummary")
    func testV11ContractsAndSanitization() throws {
        // 1. BubbleLineSanitizer redacts secrets, paths, markdown, code, and caps at 40 chars.
        #expect(BubbleLineSanitizer.sanitize("  **修复**了 `auth` 模块的超时问题  ") == "修复了 模块的超时问题")
        #expect(BubbleLineSanitizer.sanitize("Read /Users/alice/secret/token.txt") == "Read")
        #expect(BubbleLineSanitizer.sanitize("Bearer sk-1234567890abcdef token=xyz") == nil)
        #expect(BubbleLineSanitizer.sanitize("const x = { a: 1; b: 2 };") == nil)
        let longLine = String(repeating: "测", count: 45)
        let sanitizedLong = BubbleLineSanitizer.sanitize(longLine)
        #expect(sanitizedLong?.count == 40)
        #expect(sanitizedLong?.hasSuffix("…") == true)

        // 2. Event v2 accepts sanitized summary and rejects non-string summary.
        let v2Obj: [String: Any] = [
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "codex",
            "event_id": "evt-sum-1",
            "occurred_at_ms": 1_766_179_000_000,
            "state": "done",
            "summary": "完成单测与构建校验"
        ]
        let v2Data = try JSONSerialization.data(withJSONObject: v2Obj)
        if case .success(let envelope) = EventDecoder.decode(v2Data, nowMs: 1_766_179_000_500),
           case .agentStatus(let decoded) = envelope {
            #expect(decoded.event.summary == "完成单测与构建校验")
        } else {
            Issue.record("Expected v2 event with summary to decode")
        }

        var badSummaryObj = v2Obj
        badSummaryObj["summary"] = 123
        let badData = try JSONSerialization.data(withJSONObject: badSummaryObj)
        if case .failure(let err) = EventDecoder.decode(badData, nowMs: 1_766_179_000_500) {
            #expect(err == .invalidFieldType("summary"))
        } else {
            Issue.record("Expected non-string summary in v2 to fail")
        }

        // 3. StageConfig.pixelParticlesEnabled defaults to true and decodes snake_case/camelCase.
        #expect(StageConfig.default.pixelParticlesEnabled == true)
        let legacyCfgData = Data(#"{"schemaVersion":2,"displayMode":"follow"}"#.utf8)
        let legacyCfg = try JSONDecoder().decode(StageConfig.self, from: legacyCfgData)
        #expect(legacyCfg.pixelParticlesEnabled == true)

        let disabledCfgData = Data(#"{"schemaVersion":2,"pixel_particles_enabled":false}"#.utf8)
        let disabledCfg = try JSONDecoder().decode(StageConfig.self, from: disabledCfgData)
        #expect(disabledCfg.pixelParticlesEnabled == false)

        let patchRes = StageConfigPatch.fromHTTPJSONObject(["pixel_particles_enabled": false], allowedPackIds: [])
        #expect(!patchRes.hasRejections)
        #expect(patchRes.patch.pixelParticlesEnabled == false)

        // 4. InteractionSummary decodes reply_summary and camelCase replySummary with 40-char cap.
        let ixData = Data(#"{"id":"ix-1","from_bot":"a","to_bot":"b","kind":"dispatch","summary":"派活","replySummary":"收到，我来接手处理这一步","started_at_ms":1000,"expires_at_ms":7000}"#.utf8)
        let decodedIx = try JSONDecoder().decode(InteractionSummary.self, from: ixData)
        #expect(decodedIx.replySummary == "收到，我来接手处理这一步")
    }
}
