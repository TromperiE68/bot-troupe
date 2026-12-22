import CryptoKit
import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Paseo First-Class Adapter Phase 1")
struct PaseoAdapterTests {
    private let testPort: UInt16 = 29991
    private let testToken = String(repeating: "c3d4e5f6", count: 8)
    private let baseWallMs: Int64 = 1_797_927_700_000

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: data)
        return try #require(obj as? [String: Any])
    }

    private func encodeJSON(_ obj: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private func makeRequest(method: String, path: String, body: [String: Any]? = nil) throws -> ParsedHTTPRequest {
        var headers: [String: String] = ["host": "127.0.0.1:\(testPort)", "authorization": "Bearer \(testToken)"]
        let data: Data
        if let body {
            data = try encodeJSON(body)
            headers["content-type"] = "application/json"
        } else {
            data = Data()
        }
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: data)
    }

    private func makeEnv(
        nowMsBox: Box<Int64>,
        certifiedProviders: Set<String> = [],
        hookStatus: @escaping @Sendable (String) -> StandaloneHookInstallState = { _ in .notInstalled },
        verifiedHandshakes: Box<[(HarnessID, String, Int64)]> = Box([]),
        extraDetected: Box<Set<HarnessID>> = Box([])
    ) -> (SessionStore, ManualSessionClock, AdapterRegistry, StageRouteDispatcher) {
        let clock = ManualSessionClock(wallMs: nowMsBox.value, continuousMs: 1_000_000, uptimeMs: 1_000_000)
        let store = SessionStore(clock: clock)
        let registry = AdapterRegistry(
            certifiedOverlapProviders: certifiedProviders,
            standaloneHookStatusProvider: hookStatus
        )
        store.setLeaseExpirySweeper { [weak store, weak registry] in
            guard let store, let registry else { return false }
            return !registry.sweepExpiredLeases(nowMs: nowMsBox.value) { expiredIds in
                _ = store.removeSessions(harness: .paseo, sessionIds: expiredIds, notify: false)
            }.isEmpty
        }
        let dispatcher = StageRouteDispatcher(
            port: testPort,
            authToken: testToken,
            version: "1.1.0",
            sessionStore: store,
            snapshotContextProvider: {
                var detected = extraDetected.value
                if registry.hasLiveLease(for: .paseo, nowMs: nowMsBox.value) {
                    detected.insert(.paseo)
                }
                return SnapshotContext(detectedHarnesses: detected)
            },
            onVerifiedHandshake: { harness, connId, ts in
                verifiedHandshakes.value.append((harness, connId, ts))
            },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            nowProvider: { Double(nowMsBox.value) / 1000.0 },
            adapterRegistry: registry
        )
        return (store, clock, registry, dispatcher)
    }

    private func registerPaseo(
        _ dispatcher: StageRouteDispatcher,
        instanceId: String = "inst-alpha",
        nonce: String = String(repeating: "a", count: 32)
    ) throws -> (connectionId: String, generation: UInt64, matchingKey: String) {
        let res = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/register",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": instanceId,
                "writer_nonce": nonce,
                "capabilities": ["directory_v1", "hooks_v1"]
            ]
        ))
        #expect(res.statusCode == 200)
        let json = try decodeJSON(res.body)
        #expect(json["ok"] as? Bool == true)
        #expect(json["lease_duration_ms"] as? Int == 30_000)
        #expect(json["renew_interval_ms"] as? Int == 10_000)
        let connId = try #require(json["connection_id"] as? String)
        let gen = try #require((json["generation"] as? NSNumber)?.uint64Value)
        let matchingKey = try #require(json["matching_key"] as? String)
        #expect(AdapterTupleDigest.isLowercaseHex64(matchingKey))
        return (connId, gen, matchingKey)
    }

    // MARK: - 1. Clean No-Orca Registration, Ingestion & Visibility

    @Test("Clean install omits Paseo until registered or active, works with zero Orca")
    func testCleanNoOrcaLifecycleAndVisibility() throws {
        let nowBox = Box(baseWallMs)
        let handshakes = Box<[(HarnessID, String, Int64)]>([])
        let (store, _, _, dispatcher) = makeEnv(nowMsBox: nowBox, verifiedHandshakes: handshakes)

        // Before registration: clean install snapshot has zero Paseo noise.
        let initialSnap = store.snapshot()
        #expect(!initialSnap.harnesses.contains { $0.harness == .paseo })
        #expect(!HarnessID.sevenTools.contains(.paseo))
        #expect(HarnessID.paseo.displayName == "Paseo")
        #expect(HarnessID.paseo.integrationKey == nil)
        #expect(!HarnessID.paseo.supportsPreToolHook)

        // Register Paseo with no Orca anywhere.
        let reg = try registerPaseo(dispatcher)

        // Ingest Paseo working event.
        let sid = AdapterTupleDigest.sessionId(profileKey: "pk", instanceId: "inst-alpha", serverId: "srv1", agentId: "ag1")
        let tid = AdapterTupleDigest.turnId(profileKey: "pk", sessionId: sid, nativeTurnIdOrGeneration: "turn-1")
        let eid = AdapterTupleDigest.eventId(profileKey: "pk", sessionId: sid, turnId: tid, transition: "working", ordinal: 1)
        let evRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": tid,
                "seq": 1,
                "event_id": eid,
                "occurred_at_ms": nowBox.value,
                "state": "working",
                "adapter_provider": "claude-code"
            ]
        ))
        #expect(evRes.statusCode == 200)
        let evJson = try decodeJSON(evRes.body)
        #expect(evJson["ok"] as? Bool == true)
        #expect(evJson["accepted"] as? Bool == true)
        #expect(evJson["handshake_verified"] as? Bool == false)
        #expect(handshakes.value.isEmpty)

        // Snapshot now includes Paseo with working urgency and badge_count == 1.
        let activeSnap = store.snapshot()
        let paseoSnap = try #require(activeSnap.harnesses.first { $0.harness == .paseo })
        #expect(paseoSnap.displayName == "Paseo")
        #expect(paseoSnap.urgency == .working)
        #expect(paseoSnap.badgeCount == 1)
        #expect(paseoSnap.activeSessionCount == 1)
    }

    // MARK: - 2. Orca + Paseo Coexistence & Sync Isolation

    @Test("Orca and Paseo coexist without false Orca handshake verification; POST /sync rejects Paseo")
    func testOrcaPaseoCoexistence() throws {
        let nowBox = Box(baseWallMs)
        let handshakes = Box<[(HarnessID, String, Int64)]>([])
        let (store, _, _, dispatcher) = makeEnv(nowMsBox: nowBox, verifiedHandshakes: handshakes)

        let orcaConnId = "orca-live-conn-1"
        _ = store.beginPendingHandshake(harness: .orca, connectionId: orcaConnId, hookWrittenAtMs: nowBox.value)
        let reg = try registerPaseo(dispatcher)

        // Paseo event must NOT verify Orca's pending handshake.
        let evRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": "paseo_s_\(String(repeating: "1", count: 32))",
                "turn_id": "paseo_t_\(String(repeating: "2", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "3", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(evRes.statusCode == 200)
        #expect(store.connectionSnapshot(for: .orca).state == .pendingHandshake)
        #expect(!store.connectionSnapshot(for: .orca).isHandshakeVerified)
        #expect(handshakes.value.isEmpty)

        // POST /sync strictly rejects source: "paseo".
        let syncRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/sync",
            body: [
                "v": 1,
                "type": "sync",
                "source": "paseo",
                "bots": []
            ]
        ))
        #expect(syncRes.statusCode == 403)
    }

    // MARK: - 3. Multi-Instance Isolation, Writer Conflict, Idempotency & Reconciliation

    @Test("Multi-instance leases isolate sessions, enforce writer_conflict, and support idempotent retry")
    func testMultiInstanceAndConflict() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)

        let nonceA = String(repeating: "a", count: 32)
        let nonceB = String(repeating: "b", count: 32)
        let regA1 = try registerPaseo(dispatcher, instanceId: "inst-a", nonce: nonceA)
        // Idempotent same-nonce retry returns identical connection_id and generation.
        let regA2 = try registerPaseo(dispatcher, instanceId: "inst-a", nonce: nonceA)
        #expect(regA1.connectionId == regA2.connectionId)
        #expect(regA1.generation == regA2.generation)

        // Competing writer for same instance_id gets 409 writer_conflict.
        let conflictRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/register",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-a",
                "writer_nonce": nonceB,
                "capabilities": ["directory_v1"]
            ]
        ))
        #expect(conflictRes.statusCode == 409)
        #expect((try decodeJSON(conflictRes.body))["error"] as? String == "writer_conflict")

        // Second distinct instance succeeds concurrently.
        let regB = try registerPaseo(dispatcher, instanceId: "inst-b", nonce: nonceB)
        #expect(regB.connectionId != regA1.connectionId)

        let sidA = "paseo_s_\(String(repeating: "a", count: 32))"
        let sidB = "paseo_s_\(String(repeating: "b", count: 32))"
        for (conn, sid, tag) in [(regA1.connectionId, sidA, "1"), (regB.connectionId, sidB, "2")] {
            let res = dispatcher.handle(try makeRequest(
                method: "POST",
                path: "/event",
                body: [
                    "v": 2,
                    "type": "agent.status",
                    "source": "paseo",
                    "harness": "paseo",
                    "connection_id": conn,
                    "session_id": sid,
                    "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                    "seq": 1,
                    "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                    "occurred_at_ms": nowBox.value,
                    "state": "working"
                ]
            ))
            #expect(res.statusCode == 200)
        }

        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.activeSessionCount == 2)

        // Renew instance A with empty active_session_ids -> drops ONLY sidA, leaves sidB untouched.
        nowBox.value += 5_000
        clock.advance(ms: 5_000)
        let renewRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-a",
                "connection_id": regA1.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        #expect(renewRes.statusCode == 200)
        let renewJson = try decodeJSON(renewRes.body)
        #expect(renewJson["reconciled_dropped"] as? Int == 1)

        let afterRenew = try #require(store.snapshot().harnesses.first { $0.harness == .paseo })
        #expect(afterRenew.activeSessionCount == 1)
        #expect(afterRenew.sessions.first?.key.sessionId == sidB)
    }

    // MARK: - 4. Release vs Expiry Distinction & Generation Increment

    @Test("Release and expiry return distinct 409 codes BEFORE dedup and increment generation on re-register")
    func testReleaseVsExpiryAndGenerationIncrement() throws {
        let nowBox = Box(baseWallMs)
        let (_, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)

        let nonceA = String(repeating: "1", count: 32)
        let reg1 = try registerPaseo(dispatcher, instanceId: "inst-rel", nonce: nonceA)

        // Missing connection_id on source: "paseo" -> 409 missing_connection_id BEFORE dedup.
        let missingRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "session_id": "paseo_s_\(String(repeating: "4", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "4", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(missingRes.statusCode == 409)
        #expect((try decodeJSON(missingRes.body))["error"] as? String == "missing_connection_id")

        // Release explicitly -> revoked state.
        let relRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/release",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-rel",
                "connection_id": reg1.connectionId,
                "writer_nonce": nonceA
            ]
        ))
        #expect(relRes.statusCode == 200)
        #expect((try decodeJSON(relRes.body))["revoked"] as? Bool == true)

        // Subsequent event on revoked connection -> 409 lease_revoked.
        let afterRevokeRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg1.connectionId,
                "session_id": "paseo_s_\(String(repeating: "4", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "4", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(afterRevokeRes.statusCode == 409)
        #expect((try decodeJSON(afterRevokeRes.body))["error"] as? String == "lease_revoked")

        // Re-register after revocation -> generation increments to 2.
        let reg2 = try registerPaseo(dispatcher, instanceId: "inst-rel", nonce: String(repeating: "2", count: 32))
        #expect(reg2.generation == 2)
        #expect(reg2.connectionId != reg1.connectionId)

        // Advance past 30s lease TTL -> 409 lease_expired.
        nowBox.value += 31_000
        clock.advance(ms: 31_000)
        let afterExpiryRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg2.connectionId,
                "session_id": "paseo_s_\(String(repeating: "5", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "5", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(afterExpiryRes.statusCode == 409)
        #expect((try decodeJSON(afterExpiryRes.body))["error"] as? String == "lease_expired")

        // Re-register after expiry -> generation increments to 3.
        let reg3 = try registerPaseo(dispatcher, instanceId: "inst-rel", nonce: String(repeating: "3", count: 32))
        #expect(reg3.generation == 3)
    }

    // MARK: - 5. Secret Redaction in /state & /health

    @Test("GET /state and GET /health never leak matching_key or Paseo lease secrets")
    func testStateAndHealthNeverLeakSecrets() throws {
        let nowBox = Box(baseWallMs)
        let (_, _, registry, dispatcher) = makeEnv(nowMsBox: nowBox)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-secret")

        let stateRes = dispatcher.handle(try makeRequest(method: "GET", path: "/state"))
        #expect(stateRes.statusCode == 200)
        let stateStr = String(decoding: stateRes.body, as: UTF8.self)
        #expect(!stateStr.contains(registry.matchingKey))
        #expect(!stateStr.contains(reg.connectionId))
        #expect(!stateStr.contains("matching_key"))

        let healthRes = dispatcher.handle(try makeRequest(method: "GET", path: "/health"))
        #expect(healthRes.statusCode == 200)
        let healthStr = String(decoding: healthRes.body, as: UTF8.self)
        #expect(!healthStr.contains(registry.matchingKey))
        #expect(!healthStr.contains(reg.connectionId))
    }

    // MARK: - 6. Strict EventDecoder v2 Validation

    @Test("EventDecoder enforces strict paseo pairing, field formats, and safe v1 fallback")
    func testStrictEventDecoderValidation() throws {
        let goodDigest = String(repeating: "0a", count: 32)
        // Mismatched source=paseo / harness=codex -> invalid_source_harness_pair
        let res1 = EventDecoder.decodeObject([
            "v": 2,
            "type": "agent.status",
            "source": "paseo",
            "harness": "codex",
            "event_id": "evt_1",
            "occurred_at_ms": baseWallMs,
            "state": "working"
        ])
        if case .failure(let err) = res1 {
            #expect(err.description == "invalid_source_harness_pair")
        } else {
            Issue.record("Expected invalid_source_harness_pair for source=paseo, harness=codex")
        }

        // Mismatched source=hook / harness=paseo -> invalid_source_harness_pair
        let res2 = EventDecoder.decodeObject([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "paseo",
            "event_id": "evt_2",
            "occurred_at_ms": baseWallMs,
            "state": "working"
        ])
        if case .failure(let err) = res2 {
            #expect(err.description == "invalid_source_harness_pair")
        } else {
            Issue.record("Expected invalid_source_harness_pair for source=hook, harness=paseo")
        }

        // Non-paseo authenticated provenance cannot impersonate source=paseo.
        let res3 = EventDecoder.decodeObject(
            [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "event_id": "evt_3",
                "occurred_at_ms": baseWallMs,
                "state": "working"
            ],
            provenance: .authenticatedHookHTTP
        )
        if case .failure(let err) = res3 {
            #expect(err.description == "invalid_source_harness_pair")
        } else {
            Issue.record("Expected invalid_source_harness_pair for hook provenance impersonating paseo")
        }

        // Uppercase or short provider_session_digest rejected.
        let badDigest = EventDecoder.decodeObject([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "claude-code",
            "event_id": "evt_4",
            "occurred_at_ms": baseWallMs,
            "state": "working",
            "provider_session_digest": String(repeating: "A", count: 64)
        ])
        if case .failure = badDigest {
            // expected
        } else {
            Issue.record("Expected failure for uppercase provider_session_digest")
        }

        // adapter_provider disallowed on source=hook.
        let badProviderSource = EventDecoder.decodeObject([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "claude-code",
            "event_id": "evt_5",
            "occurred_at_ms": baseWallMs,
            "state": "working",
            "adapter_provider": "claude-code"
        ])
        if case .failure = badProviderSource {
            // expected
        } else {
            Issue.record("Expected failure for adapter_provider on source=hook")
        }

        // Valid digest on hook succeeds.
        let okHook = EventDecoder.decodeObject([
            "v": 2,
            "type": "agent.status",
            "source": "hook",
            "harness": "claude-code",
            "event_id": "evt_6",
            "occurred_at_ms": baseWallMs,
            "state": "working",
            "provider_session_digest": goodDigest
        ])
        if case .success(.agentStatus(let decoded)) = okHook {
            #expect(decoded.event.providerSessionDigest == goodDigest)
        } else {
            Issue.record("Expected success for valid provider_session_digest")
        }

        // Legacy v1 unknown/paseo source never maps to .paseo.
        let legacyRes = EventDecoder.decodeObject([
            "source": "paseo",
            "harness": "paseo",
            "state": "working"
        ])
        if case .success(.agentStatus(let decoded)) = legacyRes {
            #expect(decoded.event.source != .paseo)
            #expect(decoded.event.harness != .paseo)
        } else {
            Issue.record("Expected safe legacy v1 fallback")
        }
    }

    // MARK: - 7. Canonical Tuple HMAC-SHA256 Golden Vector Parity

    @Test("AdapterTupleDigest matches exact byte-length-prefixed NUL-joined HMAC-SHA256 spec")
    func testCanonicalTupleGoldenVector() {
        let key = "test-key-v1"
        let parts = ["provider-session", "claude-code", "Sess:ABC/é"]
        let expectedBytes = Data(
            "16:provider-session".utf8
                + [0x00]
                + "11:claude-code".utf8
                + [0x00]
                + "11:Sess:ABC/é".utf8
        )
        #expect(AdapterTupleDigest.canonicalTuple(parts) == expectedBytes)

        let mac = HMAC<SHA256>.authenticationCode(for: expectedBytes, using: SymmetricKey(data: Data(key.utf8)))
        let expectedHex = mac.map { String(format: "%02x", $0) }.joined()
        let actualHex = AdapterTupleDigest.providerSessionDigest(
            matchingKey: key,
            provider: "claude",
            rawProviderSessionId: "Sess:ABC/é"
        )
        #expect(actualHex == expectedHex)
        #expect(actualHex.count == 64)
        #expect(AdapterTupleDigest.canonicalProvider("gemini") == "gemini-cli")
        #expect(AdapterTupleDigest.canonicalProvider("deepseek") == "deepseek-harness")
    }

    // MARK: - 8. Certified Claim Suppression & Conservative Unverified Overlap

    @Test("Certified claim suppresses standalone CLI atomically without verifying handshake and fails open after release")
    func testCertifiedClaimSuppressionAndFailOpen() throws {
        let nowBox = Box(baseWallMs)
        let handshakes = Box<[(HarnessID, String, Int64)]>([])
        let (store, _, _, dispatcher) = makeEnv(
            nowMsBox: nowBox,
            certifiedProviders: ["claude-code"],
            hookStatus: { _ in .installed },
            verifiedHandshakes: handshakes
        )

        let claudeConn = "claude-hook-conn-1"
        _ = store.beginPendingHandshake(harness: .claudeCode, connectionId: claudeConn, hookWrittenAtMs: nowBox.value)

        let nonce = String(repeating: "d", count: 32)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-cert", nonce: nonce)
        let sid = "paseo_s_\(String(repeating: "c", count: 32))"
        let rawCliSession = "claude-sess-xyz-1"
        let digest = AdapterTupleDigest.providerSessionDigest(
            matchingKey: reg.matchingKey,
            provider: "claude-code",
            rawProviderSessionId: rawCliSession
        )
        let agentDigest = AdapterTupleDigest.agentIdDigest(
            matchingKey: reg.matchingKey,
            instanceId: "inst-cert",
            serverId: "srv1",
            agentId: "ag1"
        )

        // 1. Admit Paseo event first.
        let paseoEv = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: "c", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "c", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working",
                "adapter_provider": "claude-code"
            ]
        ))
        #expect(paseoEv.statusCode == 200)
        #expect((try decodeJSON(paseoEv.body))["accepted"] as? Bool == true)

        // 2. Register certified claim via renew.
        let renewRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-cert",
                "connection_id": reg.connectionId,
                "writer_nonce": nonce,
                "active_session_ids": [sid],
                "claims": [[
                    "session_id": sid,
                    "agent_id_digest": agentDigest,
                    "provider": "claude-code",
                    "provider_session_digest": digest,
                    "certified": true
                ]]
            ]
        ))
        #expect(renewRes.statusCode == 200)

        // 3. Matching standalone CLI event is suppressed atomically WITHOUT verifying CLI handshake.
        let cliSuppressed = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "claude-code",
                "connection_id": claudeConn,
                "session_id": rawCliSession,
                "turn_id": "cli-turn-1",
                "event_id": "cli_e_1",
                "occurred_at_ms": nowBox.value,
                "state": "working",
                "provider_session_digest": digest
            ]
        ))
        #expect(cliSuppressed.statusCode == 200)
        let supJson = try decodeJSON(cliSuppressed.body)
        #expect(supJson["accepted"] as? Bool == true)
        #expect(supJson["suppressed"] as? String == "adapter_claim")
        #expect(supJson["handshake_verified"] as? Bool == false)
        #expect(handshakes.value.isEmpty)
        #expect(!store.connectionSnapshot(for: .claudeCode).isHandshakeVerified)

        // 4. Release Paseo lease -> subsequent CLI event fails open and IS admitted & verifies handshake.
        let rel = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/release",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-cert",
                "connection_id": reg.connectionId,
                "writer_nonce": nonce
            ]
        ))
        #expect(rel.statusCode == 200)

        let cliFailOpen = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "claude-code",
                "connection_id": claudeConn,
                "session_id": rawCliSession,
                "turn_id": "cli-turn-2",
                "event_id": "cli_e_2",
                "occurred_at_ms": nowBox.value + 1000,
                "state": "working",
                "provider_session_digest": digest
            ]
        ))
        #expect(cliFailOpen.statusCode == 200)
        let openJson = try decodeJSON(cliFailOpen.body)
        #expect(openJson["suppressed"] == nil)
        #expect(openJson["handshake_verified"] as? Bool == true)
        #expect(store.connectionSnapshot(for: .claudeCode).isHandshakeVerified)
    }

    @Test("Unverified overlap defers to standalone when hook installed or unknown, admits immediately when hook absent")
    func testConservativeUnverifiedOverlapPolicy() throws {
        // Case A: hook installed -> defer Paseo + report overlap_diagnostics.
        let nowBoxA = Box(baseWallMs)
        let (_, _, _, dispA) = makeEnv(
            nowMsBox: nowBoxA,
            certifiedProviders: [],
            hookStatus: { _ in .installed }
        )
        let nonceA = String(repeating: "7", count: 32)
        let regA = try registerPaseo(dispA, instanceId: "inst-ov-a", nonce: nonceA)
        let evA = dispA.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": "paseo_s_\(String(repeating: "7", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "7", count: 32))",
                "occurred_at_ms": nowBoxA.value,
                "state": "working",
                "adapter_provider": "claude-code"
            ]
        ))
        #expect(evA.statusCode == 200)
        let jsonA = try decodeJSON(evA.body)
        #expect(jsonA["accepted"] as? Bool == false)
        #expect(jsonA["reason"] as? String == "unverified_overlap_deferred_to_standalone")

        let renewA = dispA.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-ov-a",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": [[
                    "session_id": "paseo_s_\(String(repeating: "7", count: 32))",
                    "agent_id_digest": String(repeating: "8", count: 64),
                    "provider": "claude-code",
                    "provider_session_digest": String(repeating: "9", count: 64),
                    "certified": false
                ]]
            ]
        ))
        let diags = try #require((try decodeJSON(renewA.body))["overlap_diagnostics"] as? [[String: Any]])
        #expect(diags.first?["action"] as? String == "suppress_paseo_unverified_overlap")

        // Case B: hook absent -> Paseo event admitted immediately even when uncertified.
        let nowBoxB = Box(baseWallMs)
        let (_, _, _, dispB) = makeEnv(
            nowMsBox: nowBoxB,
            certifiedProviders: [],
            hookStatus: { _ in .notInstalled }
        )
        let regB = try registerPaseo(dispB, instanceId: "inst-ov-b", nonce: String(repeating: "6", count: 32))
        let evB = dispB.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": "paseo_s_\(String(repeating: "6", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "6", count: 32))",
                "occurred_at_ms": nowBoxB.value,
                "state": "working",
                "adapter_provider": "claude-code"
            ]
        ))
        #expect(evB.statusCode == 200)
        #expect((try decodeJSON(evB.body))["accepted"] as? Bool == true)
    }

    // MARK: - 9. Cancellation Maps to Idle (Never Done)

    @Test("Paseo cancellation maps to idle urgency with cancellation outcome, never done")
    func testCancellationIsIdleNotDone() throws {
        let nowBox = Box(baseWallMs)
        let (store, _, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-cancel")
        let sid = "paseo_s_\(String(repeating: "e", count: 32))"
        let tid = "paseo_t_\(String(repeating: "e", count: 32))"

        let workRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": tid,
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "1", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(workRes.statusCode == 200)

        let cancelRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": tid,
                "seq": 2,
                "event_id": "paseo_e_\(String(repeating: "2", count: 32))",
                "occurred_at_ms": nowBox.value + 500,
                "state": "idle",
                "outcome": "cancellation"
            ]
        ))
        #expect(cancelRes.statusCode == 200)
        // Session cleared on cancellation; with registered lease context, Paseo shows idle (never done).
        let paseo = try #require(
            store.snapshot(context: SnapshotContext(detectedHarnesses: [.paseo]))
                .harnesses.first { $0.harness == .paseo }
        )
        #expect(paseo.urgency == .idle)
        #expect(paseo.urgency != .done)
        #expect(paseo.activeSessionCount == 0)
    }

    // MARK: - 10. StageHelper Optional Corroboration (Fail-Open)

    private final class MockCapAndPostClient: HookHTTPPosting, HookCapabilitiesFetching, @unchecked Sendable {
        var capabilitiesData: Data?
        var capabilitiesCalls = 0
        var postedBodies: [Data] = []
        var postResult: HookHTTPResult = .delivered(statusCode: 200)

        func getCapabilities(bearerToken: String, policy: HookTransportPolicy) -> Data? {
            capabilitiesCalls += 1
            return capabilitiesData
        }

        func post(endpoint: String, body: Data, bearerToken: String, policy: HookTransportPolicy) -> HookHTTPResult {
            postedBodies.append(body)
            return postResult
        }
    }

    @Test("StageHelper skips capabilities GET by default and attaches cached digest only when opted in")
    func testStageHelperCorroboration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paseo-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let tokenURL = dir.appendingPathComponent("token")
        try Data(testToken.utf8).write(to: tokenURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)

        let matchingKey = String(repeating: "f", count: 64)
        let mockClient = MockCapAndPostClient()
        mockClient.capabilitiesData = try encodeJSON([
            "ok": true,
            "v": 1,
            "matching_key": matchingKey,
            "matching_algorithm": AdapterTupleDigest.matchingAlgorithm
        ])
        let policy = HookTransportPolicy(port: testPort, tokenPath: tokenURL)
        let stdinJSON = Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"cli-s-42"}"#.utf8)
        let invocation = HookInvocation(mode: .claude, event: "UserPromptSubmit")

        // P1: Default dispatch skips synchronous GET /adapters/capabilities (1 HTTP call total: POST /event).
        let defaultDispatcher = LoopbackHookDispatcher(
            httpClient: mockClient,
            nowMsProvider: { 1_797_927_700_000 },
            capabilitiesCache: AdapterCapabilitiesCache()
        )
        let defaultCtx = HookDispatchContext(
            transport: policy,
            stdin: HookStdinReadResult(data: stdinJSON, truncated: false, readError: false),
            detectedEvent: "UserPromptSubmit",
            environment: [:]
        )
        #expect(defaultDispatcher.dispatch(command: .hook(invocation), context: defaultCtx) == .delivered)
        #expect(mockClient.capabilitiesCalls == 0)
        #expect(mockClient.postedBodies.count == 1)
        let defaultPosted = try decodeJSON(try #require(mockClient.postedBodies.first))
        #expect(defaultPosted["provider_session_digest"] == nil)

        // Opt-in flag enables capabilities probe + cached provider_session_digest.
        let optInClient = MockCapAndPostClient()
        optInClient.capabilitiesData = mockClient.capabilitiesData
        let optInDispatcher = LoopbackHookDispatcher(
            httpClient: optInClient,
            nowMsProvider: { 1_797_927_700_000 },
            capabilitiesCache: AdapterCapabilitiesCache()
        )
        let optInCtx = HookDispatchContext(
            transport: policy,
            stdin: HookStdinReadResult(data: stdinJSON, truncated: false, readError: false),
            detectedEvent: "UserPromptSubmit",
            environment: [LoopbackHookDispatcher.adapterCorroborationEnvKey: "1"]
        )

        #expect(optInDispatcher.dispatch(command: .hook(invocation), context: optInCtx) == .delivered)
        #expect(optInDispatcher.dispatch(command: .hook(invocation), context: optInCtx) == .delivered)
        // Cached in memory after first fetch!
        #expect(optInClient.capabilitiesCalls == 1)
        #expect(optInClient.postedBodies.count == 2)

        let posted = try decodeJSON(try #require(optInClient.postedBodies.first))
        let expectedDigest = AdapterTupleDigest.providerSessionDigest(
            matchingKey: matchingKey,
            provider: "claude-code",
            rawProviderSessionId: "cli-s-42"
        )
        #expect(posted["provider_session_digest"] as? String == expectedDigest)

        // When capabilities unavailable under opt-in -> still delivers cleanly without provider_session_digest.
        let offlineClient = MockCapAndPostClient()
        offlineClient.capabilitiesData = nil
        let offlineDispatcher = LoopbackHookDispatcher(
            httpClient: offlineClient,
            nowMsProvider: { 1_797_927_700_000 },
            capabilitiesCache: AdapterCapabilitiesCache()
        )
        #expect(offlineDispatcher.dispatch(command: .hook(invocation), context: optInCtx) == .delivered)
        #expect(offlineClient.capabilitiesCalls == 1)
        let offlinePosted = try decodeJSON(try #require(offlineClient.postedBodies.first))
        #expect(offlinePosted["provider_session_digest"] == nil)
    }

    // MARK: - 11. Ambiguous Multi-Lease Match Fail-Open & Capabilities Schema

    @Test("Ambiguous multi-lease certified claims fail open to standalone CLI and capabilities match contract")
    func testAmbiguousMultiLeaseAndCapabilitiesSchema() throws {
        let nowBox = Box(baseWallMs)
        let (store, _, registry, dispatcher) = makeEnv(
            nowMsBox: nowBox,
            certifiedProviders: ["claude-code"],
            hookStatus: { _ in .installed }
        )

        let capRes = dispatcher.handle(try makeRequest(method: "GET", path: "/adapters/capabilities"))
        #expect(capRes.statusCode == 200)
        let capJson = try decodeJSON(capRes.body)
        #expect(capJson["ok"] as? Bool == true)
        #expect(capJson["v"] as? Int == 1)
        #expect(capJson["matching_algorithm"] as? String == "hmac-sha256-tuple-v1")
        #expect(capJson["overlap_policy"] as? String == "conservative_standalone_on_unverified")
        #expect(capJson["supported_adapters"] as? [String] == ["paseo"])
        #expect(capJson["matching_key"] as? String == registry.matchingKey)

        let nonce1 = String(repeating: "a", count: 32)
        let nonce2 = String(repeating: "b", count: 32)
        let reg1 = try registerPaseo(dispatcher, instanceId: "inst-amb-1", nonce: nonce1)
        let reg2 = try registerPaseo(dispatcher, instanceId: "inst-amb-2", nonce: nonce2)

        let sid1 = "paseo_s_\(String(repeating: "1", count: 32))"
        let sid2 = "paseo_s_\(String(repeating: "2", count: 32))"
        let sharedDigest = AdapterTupleDigest.providerSessionDigest(
            matchingKey: reg1.matchingKey,
            provider: "claude-code",
            rawProviderSessionId: "shared-raw-session"
        )
        let agentDigest1 = AdapterTupleDigest.agentIdDigest(matchingKey: reg1.matchingKey, instanceId: "inst-amb-1", serverId: "s1", agentId: "a1")
        let agentDigest2 = AdapterTupleDigest.agentIdDigest(matchingKey: reg2.matchingKey, instanceId: "inst-amb-2", serverId: "s2", agentId: "a2")

        for (conn, sid, inst, nonce, ad, tag) in [
            (reg1.connectionId, sid1, "inst-amb-1", nonce1, agentDigest1, "1"),
            (reg2.connectionId, sid2, "inst-amb-2", nonce2, agentDigest2, "2")
        ] {
            let ev = dispatcher.handle(try makeRequest(
                method: "POST",
                path: "/event",
                body: [
                    "v": 2,
                    "type": "agent.status",
                    "source": "paseo",
                    "harness": "paseo",
                    "connection_id": conn,
                    "session_id": sid,
                    "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                    "occurred_at_ms": nowBox.value,
                    "state": "working",
                    "adapter_provider": "claude-code"
                ]
            ))
            #expect(ev.statusCode == 200)
            let renew = dispatcher.handle(try makeRequest(
                method: "POST",
                path: "/adapters/renew",
                body: [
                    "v": 1,
                    "source": "paseo",
                    "instance_id": inst,
                    "connection_id": conn,
                    "writer_nonce": nonce,
                    "active_session_ids": [sid],
                    "claims": [[
                        "session_id": sid,
                        "agent_id_digest": ad,
                        "provider": "claude-code",
                        "provider_session_digest": sharedDigest,
                        "certified": true
                    ]]
                ]
            ))
            #expect(renew.statusCode == 200)
        }

        let cliRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "claude-code",
                "session_id": "shared-raw-session",
                "event_id": "cli_e_amb",
                "occurred_at_ms": nowBox.value,
                "state": "working",
                "provider_session_digest": sharedDigest
            ]
        ))
        #expect(cliRes.statusCode == 200)
        let cliJson = try decodeJSON(cliRes.body)
        // Ambiguous multi-lease match MUST fail open to standalone CLI.
        #expect(cliJson["suppressed"] == nil)
        #expect(cliJson["accepted"] as? Bool == true)
        #expect(store.snapshot().harnesses.first { $0.harness == .claudeCode }?.activeSessionCount == 1)
    }

    // MARK: - 12. Read-Only HookInstaller Overlap Status Helper

    @Test("HookInstaller standaloneHookInstallState is read-only and maps unknown providers to unknown")
    func testReadOnlyHookOverlapHelper() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("paseo-hook-ro-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }

        let installer = HookInstaller(config: HookInstallerConfig(homeURL: home, executableInPath: { _ in false }))
        #expect(installer.standaloneHookInstallState(forProvider: "claude-code") == .notInstalled)
        #expect(installer.standaloneHookInstallState(forProvider: "unknown-provider") == .unknown)
        #expect(HookInstaller.relativeConfigPath(for: .paseo) == nil)
        // Must not create any files in user home.
        let contents = try FileManager.default.contentsOfDirectory(atPath: home.path)
        #expect(contents.isEmpty)
    }

    // MARK: - 13. Cross-Language Golden Conformance Vectors (vectors.json)

    private func loadConformanceVectorsURL() -> URL {
        // PaseoAdapterTests.swift is at:
        //   orca-pet-stage/stage-app/Tests/OrcaPetStageCoreTests/PaseoAdapterTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("tests/paseo-conformance/vectors.json")
    }

    private func dataToLowerHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func errorCodeMatches(_ actual: EventDecodeError, expected: String) -> Bool {
        let desc = actual.description
        if desc == expected { return true }
        return desc.hasPrefix("\(expected)(")
    }

    @Test("Cross-language parity: vectors.json HMAC, collisions, providers, IDs, and event v2 fixtures")
    func testCrossLanguageConformanceVectors() throws {
        let url = loadConformanceVectorsURL()
        let raw = try Data(contentsOf: url)
        let root = try decodeJSON(raw)

        let keys = try #require(root["keys"] as? [String: String])
        let profileKey = try #require(keys["profile_key"])
        let matchingKey = try #require(keys["matching_key"])

        // 1. All 20 canonical tuple HMAC vectors
        let tupleVectors = try #require(root["canonical_tuple_vectors"] as? [[String: Any]])
        #expect(tupleVectors.count == 20)
        var tupleByName: [String: (keyName: String, hex: String, hmac: String)] = [:]
        for vec in tupleVectors {
            let name = try #require(vec["name"] as? String)
            let keyName = try #require(vec["key_name"] as? String)
            let key = try #require(keys[keyName])
            let parts = try #require(vec["parts"] as? [String])
            let expectedLen = try #require((vec["canonical_utf8_byte_length"] as? NSNumber)?.intValue)
            let expectedHex = try #require(vec["canonical_hex"] as? String)
            let expectedHmac = try #require(vec["hmac_sha256_hex"] as? String)

            let tupleData = AdapterTupleDigest.canonicalTuple(parts)
            #expect(tupleData.count == expectedLen, "canonical length mismatch for \(name)")
            let actualHex = dataToLowerHex(tupleData)
            #expect(actualHex == expectedHex, "canonical hex mismatch for \(name)")
            let actualHmac = AdapterTupleDigest.hmacHex(key: key, parts: parts)
            #expect(actualHmac == expectedHmac, "hmac mismatch for \(name)")
            tupleByName[name] = (keyName: keyName, hex: actualHex, hmac: actualHmac)
        }

        // 2. All 12 collision resistance pairs
        let collisionPairs = try #require(root["collision_resistance_pairs"] as? [[String]])
        #expect(collisionPairs.count == 12)
        for pair in collisionPairs {
            #expect(pair.count == 2)
            let left = try #require(tupleByName[pair[0]])
            let right = try #require(tupleByName[pair[1]])
            #expect(left.hmac != right.hmac, "collision digest match for \(pair)")
            if left.keyName == right.keyName {
                #expect(left.hex != right.hex, "collision bytes match for \(pair)")
            }
        }

        // 3. All 15 canonical provider mappings
        let providerVectors = try #require(root["canonical_provider_vectors"] as? [[String: String]])
        #expect(providerVectors.count == 15)
        for vec in providerVectors {
            let input = try #require(vec["input"])
            let expected = try #require(vec["expected"])
            #expect(AdapterTupleDigest.canonicalProvider(input) == expected, "provider mismatch for \(input)")
        }

        // 4. All 8 derived identity vectors
        let identityVectors = try #require(root["identity_vectors"] as? [[String: Any]])
        #expect(identityVectors.count == 8)
        for vec in identityVectors {
            let name = try #require(vec["name"] as? String)
            let instanceId = try #require(vec["instance_id"] as? String)
            let serverId = try #require(vec["server_id"] as? String)
            let agentId = try #require(vec["agent_id"] as? String)
            let nativeTurnId = try #require(vec["native_turn_id"] as? String)
            let transition = try #require(vec["transition"] as? String)
            let ordinal = try #require((vec["ordinal"] as? NSNumber)?.intValue)
            let providerInput = try #require(vec["provider_input"] as? String)
            let rawProviderSessionId = try #require(vec["raw_provider_session_id"] as? String)
            let expected = try #require(vec["expected"] as? [String: String])

            let sid = AdapterTupleDigest.sessionId(
                profileKey: profileKey,
                instanceId: instanceId,
                serverId: serverId,
                agentId: agentId
            )
            let tid = AdapterTupleDigest.turnId(
                profileKey: profileKey,
                sessionId: sid,
                nativeTurnIdOrGeneration: nativeTurnId
            )
            let eid = AdapterTupleDigest.eventId(
                profileKey: profileKey,
                sessionId: sid,
                turnId: tid,
                transition: transition,
                ordinal: ordinal
            )
            let aid = AdapterTupleDigest.agentIdDigest(
                matchingKey: matchingKey,
                instanceId: instanceId,
                serverId: serverId,
                agentId: agentId
            )
            let pid = AdapterTupleDigest.providerSessionDigest(
                matchingKey: matchingKey,
                provider: providerInput,
                rawProviderSessionId: rawProviderSessionId
            )

            #expect(sid == expected["session_id"], "\(name) session_id")
            #expect(tid == expected["turn_id"], "\(name) turn_id")
            #expect(eid == expected["event_id"], "\(name) event_id")
            #expect(aid == expected["agent_id_digest"], "\(name) agent_id_digest")
            #expect(pid == expected["provider_session_digest"], "\(name) provider_session_digest")
            #expect(sid.count == 40)
            #expect(tid.count == 40)
            #expect(eid.count == 40)
            #expect(AdapterTupleDigest.isLowercaseHex64(aid))
            #expect(AdapterTupleDigest.isLowercaseHex64(pid))
        }

        // 5. All 7 valid & 24 invalid POST /event v2 fixtures
        let eventFixtures = try #require(root["event_v2_fixtures"] as? [String: Any])
        let validEvents = try #require(eventFixtures["valid"] as? [[String: Any]])
        let invalidEvents = try #require(eventFixtures["invalid"] as? [[String: Any]])
        #expect(validEvents.count == 7)
        #expect(invalidEvents.count == 24)

        for item in validEvents {
            let name = try #require(item["name"] as? String)
            let payload = try #require(item["payload"] as? [String: Any])
            let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let result = EventDecoder.decode(
                body,
                provenance: .authenticatedHTTP,
                nowMs: nil,
                fallbackTimestampMs: baseWallMs
            )
            switch result {
            case .success:
                break
            case .failure(let err):
                Issue.record("Valid fixture \(name) unexpectedly rejected: \(err.description)")
            }
        }

        let nowBox = Box(baseWallMs)
        let (_, _, _, dispatcher) = makeEnv(nowMsBox: nowBox)

        for item in invalidEvents {
            let name = try #require(item["name"] as? String)
            let expectedStatus = try #require((item["expected_status"] as? NSNumber)?.intValue)
            let expectedError = try #require(item["expected_error"] as? String)
            let payload = try #require(item["payload"] as? [String: Any])

            if name == "missing_connection_id_on_paseo" {
                // Enforced at lease-check layer inside StageRouteDispatcher before dedup.
                let res = dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: payload))
                #expect(res.statusCode == expectedStatus, "\(name) status mismatch")
                let json = try decodeJSON(res.body)
                #expect(json["error"] as? String == expectedError, "\(name) error mismatch")
                continue
            }

            let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let result = EventDecoder.decode(
                body,
                provenance: .authenticatedHTTP,
                nowMs: nil,
                fallbackTimestampMs: baseWallMs
            )
            switch result {
            case .success:
                Issue.record("Invalid fixture \(name) unexpectedly accepted (expected \(expectedError))")
            case .failure(let err):
                #expect(
                    errorCodeMatches(err, expected: expectedError),
                    "\(name) error mismatch: got \(err.description), expected \(expectedError)"
                )
            }
        }
    }

    // MARK: - 14. End-to-End Loopback Wire Conformance (Mode 3)

    @Test("Isolated loopback StageRouteDispatcher passes run-conformance.mjs Mode 3")
    func testLiveLoopbackConformanceMode3() throws {
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        guard listenFD >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // Ephemeral port; never touches live 19882
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRc == 0)
        guard bindRc == 0, Darwin.listen(listenFD, 16) == 0 else {
            Darwin.close(listenFD)
            return
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRc = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        #expect(nameRc == 0)
        let ephemeralPort = UInt16(bigEndian: boundAddr.sin_port)
        #expect(ephemeralPort > 0)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paseo-mode3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let token = AdapterTupleDigest.randomHex(bytes: 32)
        let tokenFile = tmpDir.appendingPathComponent("auth.token")
        try Data((token + "\n").utf8).write(to: tokenFile, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)

        let clock = SystemSessionClock()
        let store = SessionStore(clock: clock)
        let registry = AdapterRegistry(
            certifiedOverlapProviders: [],
            standaloneHookStatusProvider: { _ in .notInstalled }
        )
        let dispatcher = StageRouteDispatcher(
            port: ephemeralPort,
            authToken: token,
            version: "1.1.0",
            sessionStore: store,
            snapshotContextProvider: {
                let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
                return SnapshotContext(detectedHarnesses: registry.hasLiveLease(for: .paseo, nowMs: nowMs) ? [.paseo] : [])
            },
            onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            nowProvider: { Date().timeIntervalSince1970 },
            adapterRegistry: registry
        )

        let stopFlag = Box(false)
        let serverDone = DispatchSemaphore(value: 0)
        let serverQueue = DispatchQueue(label: "paseo.mode3.test.loopback")
        serverQueue.async {
            defer { serverDone.signal() }
            while !stopFlag.value {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenFD, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if stopFlag.value { break }
                    continue
                }
                var tv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 8192)
                var parsedReq: ParsedHTTPRequest?
                var parseError: (Int, String, String)?
                while buffer.count < 300_000 {
                    let n = Darwin.read(clientFD, &chunk, chunk.count)
                    if n <= 0 { break }
                    buffer.append(contentsOf: chunk[0..<n])
                    switch HTTPRequestParser.parse(buffer) {
                    case .incomplete:
                        continue
                    case .parsed(let req):
                        parsedReq = req
                    case .error(let code, let text, let err):
                        parseError = (code, text, err)
                    }
                    break
                }

                let response: StageRouteResponse
                if let req = parsedReq {
                    response = dispatcher.handle(req)
                } else if let (code, text, err) = parseError {
                    response = .error(err, statusCode: code, statusText: text)
                } else {
                    response = .error("bad_request", statusCode: 400, statusText: "Bad Request")
                }

                let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
                    + "Content-Type: application/json\r\n"
                    + "Content-Length: \(response.body.count)\r\n"
                    + "Connection: close\r\n\r\n"
                var wire = Data(header.utf8)
                wire.append(response.body)
                wire.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    var sent = 0
                    while sent < wire.count {
                        let written = Darwin.write(clientFD, base.advanced(by: sent), wire.count - sent)
                        if written <= 0 { break }
                        sent += written
                    }
                }
                Darwin.close(clientFD)
            }
        }

        defer {
            stopFlag.value = true
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            _ = serverDone.wait(timeout: .now() + 2)
        }

        let scriptURL = loadConformanceVectorsURL()
            .deletingLastPathComponent()
            .appendingPathComponent("run-conformance.mjs")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "node",
            scriptURL.path,
            "--live-url", "http://127.0.0.1:\(ephemeralPort)",
            "--token-file", tokenFile.path
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "run-conformance.mjs Mode 3 failed:\n\(stdout)\n\(stderr)")
        #expect(stdout.contains("=== Mode 3: Live / Isolated HTTP Conformance ==="))
        #expect(stdout.contains(", 0 failed."))
    }

    // MARK: - 15. Blind Review Regression Tests (B1, B2, R2, S1)

    @Test("B1: Competing instance cannot wipe or hijack another instance's live session")
    func testBlindB1CrossInstanceOwnershipProtection() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)

        let nonceA = String(repeating: "a", count: 32)
        let nonceB = String(repeating: "b", count: 32)
        let regA = try registerPaseo(dispatcher, instanceId: "inst-owner-a", nonce: nonceA)
        let regB = try registerPaseo(dispatcher, instanceId: "inst-owner-b", nonce: nonceB)

        let sid = "paseo_s_\(String(repeating: "f", count: 32))"
        let tidA = "paseo_t_\(String(repeating: "1", count: 32))"
        let eidA = "paseo_e_\(String(repeating: "1", count: 32))"
        let eidB = "paseo_e_\(String(repeating: "2", count: 32))"

        // Instance A ingests live working session S.
        let evA = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": sid,
                "turn_id": tidA,
                "seq": 1,
                "event_id": eidA,
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(evA.statusCode == 200)

        // Instance B tries to ingest the same session S -> 409 session_owner_conflict.
        let hijackRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": sid,
                "turn_id": tidA,
                "seq": 1,
                "event_id": eidB,
                "occurred_at_ms": nowBox.value + 100,
                "state": "idle"
            ]
        ))
        #expect(hijackRes.statusCode == 409)
        #expect((try decodeJSON(hijackRes.body))["error"] as? String == "session_owner_conflict")

        // Instance B renews claiming [S], then renews with [] -> must NEVER adopt or wipe A's session S.
        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        let renewClaim = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-owner-b",
                "connection_id": regB.connectionId,
                "writer_nonce": nonceB,
                "active_session_ids": [sid],
                "claims": []
            ]
        ))
        #expect(renewClaim.statusCode == 200)

        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        let renewDrop = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-owner-b",
                "connection_id": regB.connectionId,
                "writer_nonce": nonceB,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        #expect(renewDrop.statusCode == 200)
        #expect((try decodeJSON(renewDrop.body))["reconciled_dropped"] as? Int == 0)

        // Instance B releases -> cleared_sessions must be 0, and A's session S remains working.
        let relB = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/release",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-owner-b",
                "connection_id": regB.connectionId,
                "writer_nonce": nonceB
            ]
        ))
        #expect(relB.statusCode == 200)
        #expect((try decodeJSON(relB.body))["cleared_sessions"] as? Int == 0)

        let paseoSnap = try #require(store.snapshot().harnesses.first { $0.harness == .paseo })
        #expect(paseoSnap.urgency == .working)
        #expect(paseoSnap.activeSessionCount == 1)
        #expect(paseoSnap.sessions.first?.key.sessionId == sid)
    }

    @Test("B2: Expired lease clears ghost working session on sweep and GET /state with zero subsequent traffic")
    func testBlindB2SilentLeaseExpiryClearsGhostSession() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, registry, dispatcher) = makeEnv(nowMsBox: nowBox)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-silent")
        let sid = "paseo_s_\(String(repeating: "9", count: 32))"

        let evRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: "9", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "9", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(evRes.statusCode == 200)
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.urgency == .working)

        // Advance wall + monotonic clocks 31s past the 30s lease TTL with ZERO subsequent HTTP requests.
        nowBox.value += 31_000
        clock.advance(ms: 31_000)
        _ = store.sweep()

        #expect(!registry.hasLiveLease(for: .paseo, nowMs: nowBox.value))
        let afterSweep = store.snapshot()
        let paseoAfterSweep = afterSweep.harnesses.first { $0.harness == .paseo }
        #expect(paseoAfterSweep == nil || (paseoAfterSweep?.urgency == .idle && paseoAfterSweep?.activeSessionCount == 0))

        // Also verify GET /state sweeps stale leases when no sweep() fired first.
        let reg2 = try registerPaseo(dispatcher, instanceId: "inst-silent-2", nonce: String(repeating: "2", count: 32))
        let evRes2 = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg2.connectionId,
                "session_id": "paseo_s_\(String(repeating: "8", count: 32))",
                "event_id": "paseo_e_\(String(repeating: "8", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(evRes2.statusCode == 200)
        nowBox.value += 31_000
        clock.advance(ms: 31_000)
        let stateRes = dispatcher.handle(try makeRequest(method: "GET", path: "/state"))
        #expect(stateRes.statusCode == 200)
        let stateJson = try decodeJSON(stateRes.body)
        let harnesses = try #require(stateJson["harnesses"] as? [[String: Any]])
        if let paseoObj = harnesses.first(where: { $0["harness"] as? String == "paseo" }) {
            #expect(paseoObj["urgency"] as? String == "idle")
            #expect(paseoObj["active_session_count"] as? Int == 0)
        }
    }

    @Test("R2: Paseo v2 events reject missing or malformed session_id, event_id, and turn_id before ingest")
    func testBlindR2CanonicalPaseoIdEnforcement() throws {
        let nowBox = Box(baseWallMs)
        let (store, _, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-r2")
        let validSid = "paseo_s_\(String(repeating: "a", count: 32))"
        let validEid = "paseo_e_\(String(repeating: "b", count: 32))"

        let invalidPayloads: [[String: Any]] = [
            // Missing session_id
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "event_id": validEid,
                "occurred_at_ms": nowBox.value, "state": "working"
            ],
            // Null session_id
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "session_id": NSNull(), "event_id": validEid,
                "occurred_at_ms": nowBox.value, "state": "working"
            ],
            // Malformed session_id (non-canonical / wrong prefix / uppercase)
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "session_id": "raw-session-123", "event_id": validEid,
                "occurred_at_ms": nowBox.value, "state": "working"
            ],
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "session_id": "paseo_s_\(String(repeating: "A", count: 32))", "event_id": validEid,
                "occurred_at_ms": nowBox.value, "state": "working"
            ],
            // Malformed event_id
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "session_id": validSid, "event_id": "paseo_e_short",
                "occurred_at_ms": nowBox.value, "state": "working"
            ],
            // Malformed turn_id when present
            [
                "v": 2, "type": "agent.status", "source": "paseo", "harness": "paseo",
                "connection_id": reg.connectionId, "session_id": validSid, "turn_id": "turn-not-canonical",
                "event_id": validEid, "occurred_at_ms": nowBox.value, "state": "working"
            ]
        ]

        for payload in invalidPayloads {
            let res = dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: payload))
            #expect(res.statusCode == 400)
        }

        // Zero anonymous or malformed sessions stored.
        let paseoSnap = store.snapshot().harnesses.first { $0.harness == .paseo }
        #expect(paseoSnap == nil || paseoSnap?.activeSessionCount == 0)
    }

    @Test("S1: Churning >600 registrations, revocations, and expirations keeps internal lease maps strictly bounded")
    func testBlindS1BoundedLeaseMapsUnderChurn() throws {
        var nowMs = baseWallMs
        let registry = AdapterRegistry(standaloneHookStatusProvider: { _ in .notInstalled })

        for i in 0..<650 {
            let inst = "inst-churn-\(i)"
            let nonce = String(format: "%032x", i + 1)
            let regRes = registry.register(
                source: .paseo,
                instanceId: inst,
                writerNonce: nonce,
                capabilities: ["directory_v1"],
                nowMs: nowMs
            ).result
            guard case .success(let reg) = regRes else {
                Issue.record("Unexpected register failure on churn iteration \(i)")
                return
            }
            let sid = "paseo_s_\(String(format: "%032x", i + 1))"
            registry.recordAdmittedSession(connectionId: reg.connectionId, sessionId: sid)

            if i % 2 == 0 {
                _ = registry.release(
                    source: .paseo,
                    instanceId: inst,
                    connectionId: reg.connectionId,
                    writerNonce: nonce,
                    nowMs: nowMs
                )
            } else {
                nowMs += 31_000
                _ = registry.expireStaleLeases(nowMs: nowMs)
            }
        }

        let counts = registry.internalCounts()
        #expect(counts.activeLeases == 0)
        #expect(counts.reverseMappings == 0)
        #expect(counts.sessionOwners == 0)
        #expect(counts.revokedHistory <= AdapterRegistry.maxHistoryIds)
        #expect(counts.expiredHistory <= AdapterRegistry.maxHistoryIds)
        #expect(counts.inactiveGenerations <= AdapterRegistry.maxInactiveLeaseRecords)
    }

    // MARK: - 16. Round 2 Blind Review Regression (N6)

    @Test("N6: Renew reconciliation drops abandoned working sessions while preserving fresh done/failed terminal linger until TTL")
    func testBlindN6RenewPreservesTerminalLinger() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonce = String(repeating: "7", count: 32)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-n6", nonce: nonce)

        let workingSid = "paseo_s_\(String(repeating: "1", count: 32))"
        let doneSid = "paseo_s_\(String(repeating: "2", count: 32))"
        let failedSid = "paseo_s_\(String(repeating: "3", count: 32))"

        for (sid, state, outcome, tag) in [
            (workingSid, "working", Optional<String>.none, "1"),
            (doneSid, "done", Optional<String>.some("success"), "2"),
            (failedSid, "failed", Optional<String>.some("failure"), "3")
        ] {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": state
            ]
            if let outcome {
                body["outcome"] = outcome
            }
            let res = dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body))
            #expect(res.statusCode == 200)
        }

        // Advance 1s and renew omitting all three IDs (matching reducer.ts after terminal emission).
        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        let renew = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-n6",
                "connection_id": reg.connectionId,
                "writer_nonce": nonce,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        #expect(renew.statusCode == 200)

        // Abandoned working session must be dropped immediately (3 -> 2); fresh done/failed linger must remain.
        let afterRenew = store.snapshot()
        let paseoAfterRenew = try #require(afterRenew.harnesses.first { $0.harness == .paseo })
        #expect(paseoAfterRenew.activeSessionCount == 2)
        #expect(paseoAfterRenew.urgency == .done || paseoAfterRenew.urgency == .failed)

        // Advance past done TTL (6s) + sweep -> failed (12s TTL) must still linger (2 -> 1).
        nowBox.value += 6_000
        clock.advance(ms: 6_000)
        _ = store.sweep()
        let afterDoneTTL = store.snapshot().harnesses.first { $0.harness == .paseo }
        #expect(afterDoneTTL?.activeSessionCount == 1)
        #expect(afterDoneTTL?.urgency == .failed)

        // Advance past failed TTL (12s total) + sweep -> both terminal records expire naturally (1 -> 0).
        nowBox.value += 6_000
        clock.advance(ms: 6_000)
        _ = store.sweep()
        let afterFailedTTL = store.snapshot().harnesses.first { $0.harness == .paseo }
        #expect(afterFailedTTL == nil || (afterFailedTTL?.activeSessionCount == 0 && afterFailedTTL?.urgency == .idle))
    }

    // MARK: - 17. Final Round 3 Blind Review Regressions (F2 / F5)

    @Test("F2 case 1: Immediate release after renew with preserved done/failed terminals clears ALL Paseo sessions")
    func testBlindF2ImmediateReleaseClearsPreservedTerminals() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonceA = String(repeating: "a", count: 32)
        let regA = try registerPaseo(dispatcher, instanceId: "inst-f2-rel", nonce: nonceA)

        for (state, outcome, tag) in [
            ("working", Optional<String>.none, "1"),
            ("done", Optional<String>.some("success"), "2"),
            ("failed", Optional<String>.some("failure"), "3")
        ] {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": "paseo_s_\(String(repeating: tag, count: 32))",
                "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": state
            ]
            if let outcome { body["outcome"] = outcome }
            #expect(dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body)).statusCode == 200)
        }

        // 1s later: renew with empty active_session_ids (working dropped, done & failed preserved).
        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        let renewRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-f2-rel",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        #expect(renewRes.statusCode == 200)
        let renewJson = try decodeJSON(renewRes.body)
        #expect(renewJson["reconciled_dropped"] as? Int == 1)
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.activeSessionCount == 2)

        // Immediately release A -> MUST clear BOTH preserved terminal sessions (zero residual).
        let relRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/release",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-f2-rel",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA
            ]
        ))
        #expect(relRes.statusCode == 200)
        let relJson = try decodeJSON(relRes.body)
        #expect(relJson["cleared_sessions"] as? Int == 2)
        let afterRelease = store.snapshot().harnesses.first { $0.harness == .paseo }
        #expect(afterRelease == nil || afterRelease?.activeSessionCount == 0)
    }

    @Test("F2 case 2: Renew-preserved failed session rejects cross-instance hijack with 409 until natural TTL expiry")
    func testBlindF2CrossInstanceHijackRejectedUntilTTLExpiry() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonceA = String(repeating: "a", count: 32)
        let nonceB = String(repeating: "b", count: 32)
        let regA = try registerPaseo(dispatcher, instanceId: "inst-f2-owner", nonce: nonceA)
        let regB = try registerPaseo(dispatcher, instanceId: "inst-f2-rival", nonce: nonceB)
        let failedSid = "paseo_s_\(String(repeating: "f", count: 32))"

        for (sid, state, outcome, tag) in [
            ("paseo_s_\(String(repeating: "d", count: 32))", "working", Optional<String>.none, "1"),
            ("paseo_s_\(String(repeating: "e", count: 32))", "done", Optional<String>.some("success"), "2"),
            (failedSid, "failed", Optional<String>.some("failure"), "3")
        ] {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": state
            ]
            if let outcome { body["outcome"] = outcome }
            #expect(dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body)).statusCode == 200)
        }

        // 1s later: A renews with empty active_session_ids (done & failed preserved and STILL owned by A).
        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        let renewRes = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-f2-owner",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        #expect(renewRes.statusCode == 200)

        // Instance B attempts to hijack A's preserved failed session ID -> MUST be 409 session_owner_conflict!
        let hijack = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": failedSid,
                "turn_id": "paseo_t_\(String(repeating: "9", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "9", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(hijack.statusCode == 409)
        let hijackJson = try decodeJSON(hijack.body)
        #expect(hijackJson["error"] as? String == "session_owner_conflict")
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.urgency == .failed)

        // Keep A alive past the 12s failed TTL and sweep -> ownership MUST be reclaimed cleanly!
        nowBox.value += 13_000
        clock.advance(ms: 13_000)
        _ = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-f2-owner",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        ))
        _ = store.sweep()
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.activeSessionCount ?? 0 == 0)

        // Now that TTL expired naturally and ownership was swept, B can cleanly claim the ID.
        let afterExpiry = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": failedSid,
                "turn_id": "paseo_t_\(String(repeating: "8", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "8", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(afterExpiry.statusCode == 200)
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.urgency == .working)
    }

    // MARK: - 18. Sign-Off Review Regressions (G1 / G4 / G5)

    @Test("G1 variant 1: Periodic 0.1s timer sweep reclaims expired Paseo ownership without manual sweep()")
    func testSignOffG1PeriodicTimerSweepReclaimsOwnership() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonceA = String(repeating: "a", count: 32)
        let nonceB = String(repeating: "b", count: 32)
        let regA = try registerPaseo(dispatcher, instanceId: "inst-g1-timer-a", nonce: nonceA)
        let regB = try registerPaseo(dispatcher, instanceId: "inst-g1-timer-b", nonce: nonceB)
        let failedSid = "paseo_s_\(String(repeating: "7", count: 32))"

        for (sid, state, outcome, tag) in [
            ("paseo_s_\(String(repeating: "5", count: 32))", "working", Optional<String>.none, "1"),
            ("paseo_s_\(String(repeating: "6", count: 32))", "done", Optional<String>.some("success"), "2"),
            (failedSid, "failed", Optional<String>.some("failure"), "3")
        ] {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": state
            ]
            if let outcome { body["outcome"] = outcome }
            #expect(dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body)).statusCode == 200)
        }

        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        #expect(dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-g1-timer-a",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        )).statusCode == 200)

        // Advance past failed TTL (12s) and keep A alive, then rely ONLY on real periodic 0.1s timer sweep.
        nowBox.value += 13_000
        clock.advance(ms: 13_000)
        #expect(dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-g1-timer-a",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        )).statusCode == 200)

        store.startPeriodicSweep(intervalSec: 0.1)
        defer { store.stopPeriodicSweep() }
        Thread.sleep(forTimeInterval: 0.35)

        let afterTimer = store.snapshot().harnesses.first { $0.harness == .paseo }
        #expect(afterTimer == nil || afterTimer?.activeSessionCount == 0)

        // Instance B must now cleanly claim the expired failed ID (200, NOT 409).
        let claimB = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": failedSid,
                "turn_id": "paseo_t_\(String(repeating: "c", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "c", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(claimB.statusCode == 200)
    }

    @Test("G1 variant 2: Ingest-triggered sweep reclaims expired Paseo ownership without deadlock or manual sweep()")
    func testSignOffG1IngestSweepReclaimsOwnership() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonceA = String(repeating: "a", count: 32)
        let nonceB = String(repeating: "b", count: 32)
        let regA = try registerPaseo(dispatcher, instanceId: "inst-g1-ing-a", nonce: nonceA)
        let regB = try registerPaseo(dispatcher, instanceId: "inst-g1-ing-b", nonce: nonceB)
        let failedSid = "paseo_s_\(String(repeating: "e", count: 32))"

        for (sid, state, outcome, tag) in [
            ("paseo_s_\(String(repeating: "1", count: 32))", "working", Optional<String>.none, "1"),
            ("paseo_s_\(String(repeating: "2", count: 32))", "done", Optional<String>.some("success"), "2"),
            (failedSid, "failed", Optional<String>.some("failure"), "3")
        ] {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": sid,
                "turn_id": "paseo_t_\(String(repeating: tag, count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: tag, count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": state
            ]
            if let outcome { body["outcome"] = outcome }
            #expect(dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body)).statusCode == 200)
        }

        nowBox.value += 1_000
        clock.advance(ms: 1_000)
        #expect(dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-g1-ing-a",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        )).statusCode == 200)

        // Advance past failed TTL (12s) and keep A alive.
        nowBox.value += 13_000
        clock.advance(ms: 13_000)
        #expect(dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/adapters/renew",
            body: [
                "v": 1,
                "source": "paseo",
                "instance_id": "inst-g1-ing-a",
                "connection_id": regA.connectionId,
                "writer_nonce": nonceA,
                "active_session_ids": [],
                "claims": []
            ]
        )).statusCode == 200)

        // Trigger internal sweep purely via ingest of another valid event (no manual store.sweep()).
        let otherSid = "paseo_s_\(String(repeating: "9", count: 32))"
        let trigger = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regA.connectionId,
                "session_id": otherSid,
                "turn_id": "paseo_t_\(String(repeating: "9", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "9", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(trigger.statusCode == 200)
        #expect(store.snapshot().harnesses.first { $0.harness == .paseo }?.activeSessionCount == 1)

        // Ownership of expired failedSid must have been drained outside operationLock -> B gets 200!
        let claimB = dispatcher.handle(try makeRequest(
            method: "POST",
            path: "/event",
            body: [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": regB.connectionId,
                "session_id": failedSid,
                "turn_id": "paseo_t_\(String(repeating: "d", count: 32))",
                "seq": 1,
                "event_id": "paseo_e_\(String(repeating: "d", count: 32))",
                "occurred_at_ms": nowBox.value,
                "state": "working"
            ]
        ))
        #expect(claimB.statusCode == 200)
    }

    @Test("G1 stress: Concurrent periodic sweep, ingest, renew, and GET /state never deadlock")
    func testSignOffG1ConcurrentNoDeadlock() throws {
        let nowBox = Box(baseWallMs)
        let (store, clock, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let nonce = String(repeating: "5", count: 32)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-g1-stress", nonce: nonce)

        store.startPeriodicSweep(intervalSec: 0.1)
        defer { store.stopPeriodicSweep() }

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "g1.stress", attributes: .concurrent)
        for i in 0..<200 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let sid = "paseo_s_\(String(format: "%032x", (i % 10) + 1))"
                let eid = "paseo_e_\(String(format: "%032x", i + 1))"
                let req = try? self.makeRequest(
                    method: "POST",
                    path: "/event",
                    body: [
                        "v": 2,
                        "type": "agent.status",
                        "source": "paseo",
                        "harness": "paseo",
                        "connection_id": reg.connectionId,
                        "session_id": sid,
                        "turn_id": "paseo_t_\(String(format: "%032x", i + 1))",
                        "seq": 1,
                        "event_id": eid,
                        "occurred_at_ms": self.baseWallMs,
                        "state": i % 3 == 0 ? "failed" : "working",
                        "outcome": i % 3 == 0 ? "failure" : NSNull()
                    ]
                )
                if let req { _ = dispatcher.handle(req) }
                if i % 5 == 0 {
                    clock.advance(ms: 100)
                    _ = dispatcher.handle(try! self.makeRequest(method: "GET", path: "/state"))
                }
            }
        }
        let result = group.wait(timeout: .now() + 30)
        #expect(result == .success)
    }

    @Test("Same-turn recovery keeps monotonic seq accepted through terminal done in SessionStore")
    func testSameTurnRecoveryMonotonicSeqAccepted() throws {
        let nowBox = Box(baseWallMs)
        let (_, _, _, dispatcher) = makeEnv(nowMsBox: nowBox)
        let reg = try registerPaseo(dispatcher, instanceId: "inst-recovery-seq", nonce: String(repeating: "6", count: 32))
        let sid = "paseo_s_\(String(repeating: "7", count: 32))"
        let tid = "paseo_t_\(String(repeating: "8", count: 32))"

        let steps: [(state: String, outcome: String?, seq: Int)] = [
            ("working", nil, 1),
            ("asking", nil, 2),
            ("working", nil, 3),
            ("asking", nil, 4),
            ("working", nil, 5),
            ("done", "success", 6)
        ]

        for (index, step) in steps.enumerated() {
            var body: [String: Any] = [
                "v": 2,
                "type": "agent.status",
                "source": "paseo",
                "harness": "paseo",
                "connection_id": reg.connectionId,
                "session_id": sid,
                "turn_id": tid,
                "seq": step.seq,
                "event_id": "paseo_e_\(String(format: "%032x", index + 1))",
                "occurred_at_ms": baseWallMs + Int64(index * 100),
                "state": step.state
            ]
            if let outcome = step.outcome {
                body["outcome"] = outcome
            }
            let resp = dispatcher.handle(try makeRequest(method: "POST", path: "/event", body: body))
            #expect(resp.statusCode == 200, "step \(step.seq) (\(step.state)) must be accepted")
            let json = try decodeJSON(resp.body)
            #expect(json["accepted"] as? Bool == true, "step \(step.seq) (\(step.state)) accepted=true")
        }
    }
}
