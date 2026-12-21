import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Security Routes, Handshake Ordering, Entity Keys & Trust Wiring")
struct RouteTests {
    private let testPort: UInt16 = 29882
    private let testToken = String(repeating: "a1b2c3d4", count: 8) // 64 hex chars

    private func makeIsolatedTempDir(_ prefix: String = "orca-route-tests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: data)
        return try #require(obj as? [String: Any])
    }

    private func authHeaders(
        contentType: String? = "application/json",
        token: String? = nil,
        host: String? = nil,
        origin: String? = nil,
        secFetchSite: String? = nil,
        headerToken: String? = nil
    ) -> [String: String] {
        var headers: [String: String] = ["host": host ?? "127.0.0.1:\(testPort)"]
        if let contentType {
            headers["content-type"] = contentType
        }
        if let token {
            headers["authorization"] = "Bearer \(token)"
        }
        if let headerToken {
            headers["x-orca-pet-token"] = headerToken
        }
        if let origin {
            headers["origin"] = origin
        }
        if let secFetchSite {
            headers["sec-fetch-site"] = secFetchSite
        }
        return headers
    }

    private func makeDispatcher(
        sessionStore: SessionStore,
        contextProvider: @escaping () -> SnapshotContext = { .default },
        onVerifiedHandshake: @escaping (HarnessID, String, Int64) -> Void = { _, _, _ in },
        onOpenSettings: @escaping () -> Bool = { true },
        onSetOrcaPresentation: @escaping (Bool) -> Result<Bool, HTTPErrorDetail> = { .success($0) },
        onSnapshotUpdated: @escaping (Snapshot, Double) -> Void = { _, _ in },
        now: Double = 1_766_179_000.0
    ) -> StageRouteDispatcher {
        StageRouteDispatcher(
            port: testPort,
            authToken: testToken,
            version: "1.1.0",
            sessionStore: sessionStore,
            snapshotContextProvider: contextProvider,
            onVerifiedHandshake: onVerifiedHandshake,
            onOpenSettings: onOpenSettings,
            onSetOrcaPresentation: onSetOrcaPresentation,
            onSnapshotUpdated: onSnapshotUpdated,
            nowProvider: { now }
        )
    }

    // MARK: - HTTP Parser & Security Guard Hardening

    @Test("HTTPRequestParser rejects invalid request lines, control chars, unknown HTTP versions, and oversized bodies")
    func testParserHardening() {
        let badVersion = Data("GET /health HTTP/2.0\r\nHost: 127.0.0.1:29882\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(badVersion) == .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line"))

        let relativeTarget = Data("GET health HTTP/1.1\r\nHost: 127.0.0.1:29882\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(relativeTarget) == .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line"))

        let badHeaderChar = Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:29882\r\nX-Test: a\u{07}b\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(badHeaderChar) == .error(statusCode: 400, statusText: "Bad Request", code: "malformed_header"))

        let oversized = Data("POST /event HTTP/1.1\r\nHost: 127.0.0.1:29882\r\nContent-Length: 262145\r\n\r\n".utf8)
        #expect(HTTPRequestParser.parse(oversized) == .error(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))

        // Traversal path is preserved verbatim so /config/../health never aliases public /health.
        let aliasAttempt = Data("GET /config/../health HTTP/1.1\r\nHost: 127.0.0.1:29882\r\n\r\n".utf8)
        guard case .parsed(let parsed) = HTTPRequestParser.parse(aliasAttempt) else {
            Issue.record("Expected parsed request")
            return
        }
        #expect(parsed.path == "/config/../health")
        #expect(HTTPSecurityGuard.validate(request: parsed, port: testPort, expectedToken: testToken)?.statusCode == 401)
    }

    @Test("HTTPSecurityGuard enforces Host, Origin, Sec-Fetch-Site, strong auth on all non-/health routes, and Content-Type rules")
    func testSecurityGuardMatrix() {
        // Public GET /health passes without token when Host/Origin/Sec-Fetch-Site are valid.
        let healthOK = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil), body: Data())
        #expect(HTTPSecurityGuard.validate(request: healthOK, port: testPort, expectedToken: testToken) == nil)

        // GET /health still blocks DNS rebinding Host, cross-site fetch, external Origin, null Origin, and userinfo Origin.
        let badHost = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil, host: "evil.test:\(testPort)"), body: Data())
        #expect(HTTPSecurityGuard.validate(request: badHost, port: testPort, expectedToken: testToken)?.statusCode == 403)

        let crossSite = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil, secFetchSite: "cross-site"), body: Data())
        #expect(HTTPSecurityGuard.validate(request: crossSite, port: testPort, expectedToken: testToken)?.statusCode == 403)

        for badOrigin in ["https://evil.example", "null", "orca://user:pass@app", "http://127.0.0.1.evil.test"] {
            let req = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil, origin: badOrigin), body: Data())
            #expect(HTTPSecurityGuard.validate(request: req, port: testPort, expectedToken: testToken)?.statusCode == 403)
        }

        for goodOrigin in ["orca://app", "app://settings", "http://127.0.0.1:5173", "http://localhost:3000"] {
            let req = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil, origin: goodOrigin), body: Data())
            #expect(HTTPSecurityGuard.validate(request: req, port: testPort, expectedToken: testToken) == nil)
        }

        // Every non-/health endpoint requires auth (401 without token or mismatched dual headers).
        let protectedCases: [(String, String, Data, String?)] = [
            ("GET", "/state", Data(), nil),
            ("POST", "/event", Data("{}".utf8), "application/json"),
            ("POST", "/sync", Data("{}".utf8), "application/json"),
            ("POST", "/interaction", Data("{}".utf8), "application/json"),
            ("POST", "/bubble", Data("{}".utf8), "application/json"),
            ("POST", "/ui/open-settings", Data(), nil),
            ("POST", "/orca/presentation", Data("{\"orca_split_named_bots\":true}".utf8), "application/json"),
            ("POST", "/config", Data("{}".utf8), "application/json"),
            ("POST", "/simulate", Data("{}".utf8), "application/json"),
            ("HEAD", "/health", Data(), nil)
        ]
        for (method, path, body, ct) in protectedCases {
            let req = ParsedHTTPRequest(method: method, path: path, headers: authHeaders(contentType: ct), body: body)
            #expect(HTTPSecurityGuard.validate(request: req, port: testPort, expectedToken: testToken)?.statusCode == 401)
        }

        let conflictingTokens = ParsedHTTPRequest(
            method: "GET",
            path: "/state",
            headers: authHeaders(contentType: nil, token: testToken, headerToken: String(repeating: "f", count: 64)),
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: conflictingTokens, port: testPort, expectedToken: testToken)?.statusCode == 401)

        // POST /ui/open-settings permits 0-byte empty body with no Content-Type header (when authenticated).
        let openEmptyOK = ParsedHTTPRequest(
            method: "POST",
            path: "/ui/open-settings",
            headers: authHeaders(contentType: nil, token: testToken),
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: openEmptyOK, port: testPort, expectedToken: testToken) == nil)

        // Non-JSON Content-Type on POST /ui/open-settings or /orca/presentation is rejected (415).
        let openText = ParsedHTTPRequest(
            method: "POST",
            path: "/ui/open-settings",
            headers: authHeaders(contentType: "text/plain", token: testToken),
            body: Data()
        )
        #expect(HTTPSecurityGuard.validate(request: openText, port: testPort, expectedToken: testToken)?.statusCode == 415)

        let presNoCT = ParsedHTTPRequest(
            method: "POST",
            path: "/orca/presentation",
            headers: authHeaders(contentType: nil, token: testToken),
            body: Data("{\"orca_split_named_bots\":false}".utf8)
        )
        #expect(HTTPSecurityGuard.validate(request: presNoCT, port: testPort, expectedToken: testToken)?.statusCode == 415)
    }

    @Test("AuthTokenManager writes 0600 files atomically and rejects symlinks, hardlinks, and writable modes")
    func testAuthTokenFileHardening() throws {
        let dir = try makeIsolatedTempDir("orca-token")
        defer { try? FileManager.default.removeItem(at: dir) }

        let tokenURL = dir.appendingPathComponent("auth.token")
        let mgr = AuthTokenManager(fileURL: tokenURL)
        #expect(mgr.tokenHealth() == .missing)

        let token = mgr.loadOrCreateToken()
        #expect(token.count == 64)
        #expect(mgr.tokenHealth() == .ok)

        let attrs = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        #expect((mode & 0o777) == 0o600)

        // Group/world-writable token file rejected.
        chmod(tokenURL.path, 0o666)
        #expect(mgr.loadValidToken() == nil)
        #expect(mgr.tokenHealth() == .unreadable)
        chmod(tokenURL.path, 0o600)

        // Hardlinked token file rejected.
        let hardlinkURL = dir.appendingPathComponent("auth.token.hard")
        try FileManager.default.linkItem(at: tokenURL, to: hardlinkURL)
        #expect(mgr.loadValidToken() == nil)
        #expect(mgr.tokenHealth() == .unreadable)
        try FileManager.default.removeItem(at: hardlinkURL)

        // Symlinked token file rejected.
        let symlinkURL = dir.appendingPathComponent("auth.token.sym")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: tokenURL)
        let symMgr = AuthTokenManager(fileURL: symlinkURL)
        #expect(symMgr.loadValidToken() == nil)
        #expect(symMgr.tokenHealth() == .unreadable)
    }

    // MARK: - /health Minimal & /state Redacted v2 Summary

    @Test("GET /health is minimal and leaks zero paths, tokens, PIDs, ports, or session data")
    func testHealthMinimalResponse() throws {
        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000))
        let dispatcher = makeDispatcher(sessionStore: store)
        let req = ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil), body: Data())
        let resp = dispatcher.handle(req)
        #expect(resp.statusCode == 200)

        let json = try decodeJSON(resp.body)
        #expect(Set(json.keys) == ["ok", "status", "schema_version", "version"])
        #expect(json["ok"] as? Bool == true)
        #expect(json["status"] as? String == "ok")
        #expect(json["schema_version"] as? Int == 2)
        #expect(json["version"] as? String == "1.1.0")

        let text = String(decoding: resp.body, as: UTF8.self)
        #expect(!text.contains(testToken))
        #expect(!text.contains("/Users/"))
        #expect(!text.contains("session"))
        #expect(!text.contains("pid"))
        #expect(!text.contains("port"))
    }

    @Test("GET /state returns redacted v2 summary matching Orca protocol without leaking sensitive fields")
    func testStateRedactedSummary() throws {
        let clock = ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn_codex_secret", hookWrittenAtMs: 1_766_178_990_000))
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "conn_orca_live", hookWrittenAtMs: 1_766_178_990_000))

        // Ingest active Orca named bot session with sensitive-looking directory & secret session ID.
        let orcaEvent = Event(
            type: .agentStatus,
            source: .orca,
            harness: .orca,
            eventId: "evt_orca_1",
            occurredAtMs: 1_766_179_000_000,
            state: .asking,
            sessionId: "sess_ultra_secret_id",
            activity: .asking,
            cwdBasename: "secret-repo-name",
            connectionId: "conn_orca_live",
            bot: "internal-bot-slug",
            displayName: "InternalSecretName"
        )
        let orcaRes = store.ingest(event: orcaEvent, provenance: .authenticatedOrcaPlugin)
        #expect(orcaRes.handshake == .verified)

        let ctx = SnapshotContext(
            runtimeState: .running,
            language: .zh,
            detectedHarnesses: [.codex, .orca],
            diagnostics: DiagnosticsSummary(
                port: testPort,
                tokenHealth: .ok,
                uptimeSec: 12.3,
                configPathDisplay: "/Users/exampleuser/.config/orca-pet-stage/config.json",
                petAssetsCount: 3,
                usingProceduralFallback: false,
                lastConfigError: "secret path /Users/exampleuser/file"
            )
        )
        let dispatcher = makeDispatcher(sessionStore: store, contextProvider: { ctx })

        // Unauthenticated GET /state -> 401
        let unauth = ParsedHTTPRequest(method: "GET", path: "/state", headers: authHeaders(contentType: nil), body: Data())
        #expect(dispatcher.handle(unauth).statusCode == 401)

        // Authenticated GET /state -> 200 slim summary
        let req = ParsedHTTPRequest(method: "GET", path: "/state", headers: authHeaders(contentType: nil, token: testToken), body: Data())
        let resp = dispatcher.handle(req)
        #expect(resp.statusCode == 200)

        let json = try decodeJSON(resp.body)
        #expect(json["schema_version"] as? Int == 2)
        #expect(json["ok"] as? Bool == true)
        #expect(json["runtime_state"] as? String == "running")
        #expect(json["language"] as? String == "zh")
        #expect(json["connected_harness_count"] as? Int == 1)
        #expect(json["total_active_sessions"] as? Int == 1)
        #expect(json["has_any_asking"] as? Bool == true)
        #expect(json["orca_split_named_bots"] as? Bool == true)

        let orcaConn = try #require(json["orca_connection"] as? [String: Any])
        #expect(orcaConn["state"] as? String == "connected")
        #expect(orcaConn["connection_id"] as? String == "conn_orca_live")

        let text = String(decoding: resp.body, as: UTF8.self)
        for forbidden in [
            testToken,
            "sess_ultra_secret_id",
            "secret-repo-name",
            "internal-bot-slug",
            "InternalSecretName",
            "conn_codex_secret",
            "/Users/exampleuser",
            "config_path_display",
            "last_config_error",
            "\"sessions\"",
            "\"named_bots\"",
            "prompt"
        ] {
            #expect(!text.contains(forbidden), "GET /state leaked forbidden substring: \(forbidden)")
        }

        // Disconnected Orca omits connection_id from GET /state.
        _ = store.disconnect(harness: .orca, clearSessions: true, reason: .userDisconnected, context: ctx)
        let afterDiscResp = dispatcher.handle(req)
        let afterDiscJSON = try decodeJSON(afterDiscResp.body)
        let discConn = try #require(afterDiscJSON["orca_connection"] as? [String: Any])
        #expect(discConn["state"] as? String == "not_connected")
        #expect(discConn["connection_id"] == nil)
    }

    // MARK: - POST /config Total Rejection & Legacy Endpoint Removal

    @Test("POST /config and all /config methods unconditionally return 403 without modifying ConfigStore")
    func testConfigEndpointForbidden() throws {
        let dir = try makeIsolatedTempDir("orca-config-403")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.json")
        let configStore = ConfigStore(fileURL: configURL)
        let initial = StageConfig.default.pinning(botId: "codex", pinned: true)
        _ = try configStore.write(initial)

        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000))
        let dispatcher = makeDispatcher(sessionStore: store)

        let payloads: [Data] = [
            Data("{}".utf8),
            Data("{\"enabled\":false}".utf8),
            Data("{\"hostMode\":\"orca\"}".utf8),
            Data("{\"ttsSpeakCommand\":\"/bin/sh -c id\"}".utf8),
            Data("not-json".utf8)
        ]
        for body in payloads {
            let req = ParsedHTTPRequest(
                method: "POST",
                path: "/config",
                headers: authHeaders(token: testToken),
                body: body
            )
            let resp = dispatcher.handle(req)
            #expect(resp.statusCode == 403)
            let json = try decodeJSON(resp.body)
            #expect(json["error"] as? String == "config_write_forbidden")
        }

        for method in ["GET", "PUT", "PATCH", "DELETE"] {
            let req = ParsedHTTPRequest(
                method: method,
                path: "/config",
                headers: authHeaders(contentType: method == "GET" ? nil : "application/json", token: testToken),
                body: method == "GET" ? Data() : Data("{}".utf8)
            )
            #expect(dispatcher.handle(req).statusCode == 403)
        }

        // Config file stays intact.
        #expect(configStore.load().pinnedBots == ["codex"])
        #expect(configStore.load().enabled == true)
    }

    @Test("Removed legacy routes (/simulate, /reload, /reset-positions, /pet/action, /tts-preview) return 404")
    func testRemovedLegacyRoutes() {
        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000))
        let dispatcher = makeDispatcher(sessionStore: store)
        for path in ["/simulate", "/reload", "/reset-positions", "/pet/action", "/tts-preview"] {
            let req = ParsedHTTPRequest(
                method: "POST",
                path: path,
                headers: authHeaders(token: testToken),
                body: Data("{}".utf8)
            )
            #expect(dispatcher.handle(req).statusCode == 404)
        }
    }

    // MARK: - New Endpoints: /ui/open-settings & /orca/presentation

    @Test("POST /ui/open-settings accepts only empty or {} body and works while paused or disabled")
    func testOpenSettingsRoute() {
        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000))
        var openCount = 0
        let pausedCtx = SnapshotContext(runtimeState: .paused, pausedUntilMs: 1_766_182_600_000)
        let dispatcher = makeDispatcher(
            sessionStore: store,
            contextProvider: { pausedCtx },
            onOpenSettings: {
                openCount += 1
                return true
            }
        )

        // Empty body, no Content-Type
        let emptyReq = ParsedHTTPRequest(
            method: "POST",
            path: "/ui/open-settings",
            headers: authHeaders(contentType: nil, token: testToken),
            body: Data()
        )
        #expect(dispatcher.handle(emptyReq).statusCode == 200)
        #expect(openCount == 1)

        // Empty JSON object `{}`
        let braceReq = ParsedHTTPRequest(
            method: "POST",
            path: "/ui/open-settings",
            headers: authHeaders(token: testToken),
            body: Data("{}".utf8)
        )
        #expect(dispatcher.handle(braceReq).statusCode == 200)
        #expect(openCount == 2)

        // Reject extra keys, arrays, or malformed JSON
        for badBody in ["{\"tab\":\"advanced\"}", "[]", "\"open\"", "{bad"] {
            let badReq = ParsedHTTPRequest(
                method: "POST",
                path: "/ui/open-settings",
                headers: authHeaders(token: testToken),
                body: Data(badBody.utf8)
            )
            #expect(dispatcher.handle(badReq).statusCode == 400)
        }
        #expect(openCount == 2)
    }

    @Test("POST /orca/presentation accepts strictly single boolean orca_split_named_bots and rejects extra/forged fields")
    func testOrcaPresentationRoute() throws {
        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000), initialOrcaSplitNamedBots: true)
        var appliedValues: [Bool] = []
        let dispatcher = makeDispatcher(
            sessionStore: store,
            onSetOrcaPresentation: { split in
                appliedValues.append(split)
                _ = store.setOrcaSplitNamedBots(split)
                return .success(split)
            }
        )

        let mergeReq = ParsedHTTPRequest(
            method: "POST",
            path: "/orca/presentation",
            headers: authHeaders(token: testToken),
            body: Data("{\"orca_split_named_bots\":false}".utf8)
        )
        let mergeResp = dispatcher.handle(mergeReq)
        #expect(mergeResp.statusCode == 200)
        let mergeJSON = try decodeJSON(mergeResp.body)
        #expect(mergeJSON["ok"] as? Bool == true)
        #expect(mergeJSON["orca_split_named_bots"] as? Bool == false)
        #expect(store.snapshot().orcaSplitNamedBots == false)

        let splitReq = ParsedHTTPRequest(
            method: "POST",
            path: "/orca/presentation",
            headers: authHeaders(token: testToken),
            body: Data("{\"orca_split_named_bots\":true}".utf8)
        )
        #expect(dispatcher.handle(splitReq).statusCode == 200)
        #expect(appliedValues == [false, true])

        // Reject wrong type (int/string/null), missing key, extra key, duplicate key, empty body.
        for bad in [
            "",
            "{}",
            "{\"orca_split_named_bots\":1}",
            "{\"orca_split_named_bots\":\"true\"}",
            "{\"orca_split_named_bots\":null}",
            "{\"orca_split_named_bots\":true,\"extra\":1}",
            "{\"orca_split_named_bots\":true,\"orca_split_named_bots\":false}"
        ] {
            let req = ParsedHTTPRequest(
                method: "POST",
                path: "/orca/presentation",
                headers: authHeaders(token: testToken),
                body: Data(bad.utf8)
            )
            #expect(dispatcher.handle(req).statusCode == 400)
        }

        // Reject forged / privileged config keys with 403.
        for forged in [
            "{\"orca_split_named_bots\":true,\"enabled\":false}",
            "{\"orca_split_named_bots\":true,\"ttsSpeakCommand\":\"/bin/sh\"}",
            "{\"orca_split_named_bots\":true,\"schema_version\":1}"
        ] {
            let req = ParsedHTTPRequest(
                method: "POST",
                path: "/orca/presentation",
                headers: authHeaders(token: testToken),
                body: Data(forged.utf8)
            )
            #expect(dispatcher.handle(req).statusCode == 403)
        }
        #expect(appliedValues == [false, true])
    }

    // MARK: - /event v2 & v1, /sync Non-Handshake, and Generation Anti-Preemption

    @Test("Handshake generation gate prevents preemption from /health, /config, /sync, /interaction, /bubble, v1, pre-hook, and superseded IDs")
    func testHandshakeAntiPreemptionAndReinstall() throws {
        let home = try makeIsolatedTempDir("orca-handshake-home")
        defer { try? FileManager.default.removeItem(at: home) }

        let nowMs: Int64 = 1_766_179_000_000
        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 10_000)
        let store = SessionStore(clock: clock)
        let installer = HookInstaller(config: HookInstallerConfig(
            homeURL: home,
            requireInstalledHelper: false,
            persistConnectionState: true,
            nowMs: { nowMs },
            connectionIdGenerator: { "conn_gen_1" }
        ))

        // Install Codex hook in isolated fake home.
        let plan1 = try installer.previewInstall(for: .codex)
        let apply1 = try installer.apply(planId: plan1.planId)
        #expect(apply1.applied == true)
        let conn1 = try #require(installer.currentConnectionId(for: .codex))
        let writtenAt = try #require(installer.currentConnection(for: .codex).hookWrittenAtMs)

        // Mandatory order: register generation in SessionStore BEFORE exposing HTTP.
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: conn1, hookWrittenAtMs: writtenAt))

        var verifiedCallbacks: [(HarnessID, String, Int64)] = []
        let dispatcher = makeDispatcher(
            sessionStore: store,
            onVerifiedHandshake: { harness, connId, occurredAtMs in
                verifiedCallbacks.append((harness, connId, occurredAtMs))
                _ = installer.recordVerifiedHandshake(harness: harness, connectionId: connId, eventOccurredAtMs: occurredAtMs)
            },
            now: Double(nowMs) / 1000.0
        )

        // 1) GET /health must NOT verify.
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "GET", path: "/health", headers: authHeaders(contentType: nil), body: Data())).statusCode == 200)
        // 2) POST /config must return 403 and NOT verify.
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/config", headers: authHeaders(token: testToken), body: Data("{\"enabled\":true}".utf8))).statusCode == 403)
        // 3) POST /sync must NOT verify.
        let syncBody = """
        {"source":"orca","bots":[{"bot":"codex","state":"working","occurred_at_ms":\(nowMs)}]}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(syncBody.utf8))).statusCode == 200)
        // 4) POST /interaction and /bubble must NOT verify.
        let ixBody = "{\"from_bot\":\"orca\",\"to_bot\":\"codex\",\"kind\":\"handoff\",\"summary\":\"hi\"}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/interaction", headers: authHeaders(token: testToken), body: Data(ixBody.utf8))).statusCode == 200)
        let bubbleBody = "{\"bot\":\"codex\",\"text\":\"hello\",\"playing\":true}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/bubble", headers: authHeaders(token: testToken), body: Data(bubbleBody.utf8))).statusCode == 200)
        // 5) Legacy v1 event without connection_id must NOT verify.
        let v1Body = "{\"bot\":\"codex\",\"state\":\"working\",\"source\":\"hook\",\"occurred_at_ms\":\(nowMs)}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(v1Body.utf8))).statusCode == 200)
        // 6) Pre-hook timestamp v2 event must be rejected (409) and NOT verify.
        let preHookBody = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_pre","occurred_at_ms":\(writtenAt - 1),"state":"working","session_id":"s1","connection_id":"\(conn1)"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(preHookBody.utf8))).statusCode == 409)
        // 7) Mismatched connection_id must be rejected (409) and NOT verify.
        let wrongConnBody = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_wrong","occurred_at_ms":\(nowMs),"state":"working","session_id":"s1","connection_id":"conn_fake"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(wrongConnBody.utf8))).statusCode == 409)

        #expect(verifiedCallbacks.isEmpty)
        #expect(installer.currentConnection(for: .codex).state == .pendingHandshake)
        #expect(store.connectionSnapshot(for: .codex).isHandshakeVerified == false)

        // 8) Real authenticated v2 event carrying conn1 verifies handshake EXACTLY ONCE.
        let validBody = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_ok_1","occurred_at_ms":\(nowMs),"state":"working","session_id":"sess-1","connection_id":"\(conn1)"}
        """
        let okResp = dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(validBody.utf8)))
        #expect(okResp.statusCode == 200)
        #expect(verifiedCallbacks.count == 1)
        #expect(installer.currentConnection(for: .codex).state == .connected)
        #expect(store.connectionSnapshot(for: .codex).isHandshakeVerified == true)

        // Duplicate delivery and refreshed second event must NOT invoke onVerifiedHandshake again.
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(validBody.utf8))).statusCode == 200)
        let secondBody = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_ok_2","occurred_at_ms":\(nowMs + 100),"state":"asking","session_id":"sess-1","connection_id":"\(conn1)"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(secondBody.utf8))).statusCode == 200)
        #expect(verifiedCallbacks.count == 1)

        // 9) Disconnect + reinstall rotates generation with clearPreviousGenerationSessions: true and rejects retired conn1.
        _ = try installer.disconnect(harness: .codex)
        _ = store.disconnect(harness: .codex, clearSessions: true, reason: .userDisconnected)
        #expect(store.connectionSnapshot(for: .codex).state == .notConnected)

        let conn2 = "conn_gen_2"
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: conn2, hookWrittenAtMs: nowMs + 500, clearPreviousGenerationSessions: true))
        let retiredBody = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_retired","occurred_at_ms":\(nowMs + 600),"state":"working","session_id":"sess-1","connection_id":"\(conn1)"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(retiredBody.utf8))).statusCode == 409)
        #expect(store.connectionSnapshot(for: .codex).state == .pendingHandshake)
    }

    @Test("POST /sync never overwrites Orca asking state and rejects non-Orca sources, v2 envelopes, and forged config keys")
    func testSyncSafety() {
        let nowMs: Int64 = 1_766_179_000_000
        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "conn_orca_1", hookWrittenAtMs: nowMs - 1_000))
        let askingEvent = Event(
            type: .agentStatus,
            source: .orca,
            harness: .orca,
            eventId: "evt_ask",
            occurredAtMs: nowMs,
            state: .asking,
            sessionId: "s-ask",
            connectionId: "conn_orca_1",
            bot: "alpha"
        )
        _ = store.ingest(event: askingEvent, provenance: .authenticatedOrcaPlugin)

        var handshakeCount = 0
        let dispatcher = makeDispatcher(
            sessionStore: store,
            onVerifiedHandshake: { _, _, _ in handshakeCount += 1 },
            now: Double(nowMs) / 1000.0
        )

        // Attempt to downgrade alpha from asking -> idle via /sync.
        let downgrade = """
        {"source":"orca","bots":[{"bot":"alpha","state":"idle","occurred_at_ms":\(nowMs + 50)}]}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(downgrade.utf8))).statusCode == 200)
        #expect(store.snapshot().harnesses.first(where: { $0.harness == .orca })?.urgency == .asking)
        #expect(handshakeCount == 0)

        // Non-Orca source rejected with 403.
        let hookSync = "{\"source\":\"hook\",\"bots\":[]}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(hookSync.utf8))).statusCode == 403)

        // v2 envelope rejected with 400.
        let v2Sync = "{\"v\":2,\"source\":\"orca\",\"bots\":[]}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(v2Sync.utf8))).statusCode == 400)

        // Forged config key rejected with 403.
        let forgedSync = "{\"source\":\"orca\",\"enabled\":false,\"bots\":[]}"
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(forgedSync.utf8))).statusCode == 403)
    }

    @Test("POST /event rejects sensitive v2 fields and forged config keys without mutating state")
    func testEventSensitiveAndForgedRejection() {
        let nowMs: Int64 = 1_766_179_000_000
        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 10_000)
        let store = SessionStore(clock: clock)
        let dispatcher = makeDispatcher(sessionStore: store, now: Double(nowMs) / 1000.0)

        let sensitiveV2 = """
        {"v":2,"type":"agent.status","source":"hook","harness":"codex","event_id":"evt_s","occurred_at_ms":\(nowMs),"state":"working","prompt":"secret prompt"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(sensitiveV2.utf8))).statusCode == 400)

        let forgedV1 = """
        {"bot":"codex","state":"working","ttsSpeakCommand":"/bin/sh -c id"}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(forgedV1.utf8))).statusCode == 403)
        #expect(store.snapshot().totalActiveSessions == 0)
    }

    // MARK: - EntityKeyBridge & MenuBuildOptions.pinnedOrcaBots

    @Test("EntityKeyBridge separates orca:<slug> from first-class harnesses and prevents hidden double-counting")
    func testEntityKeyBridgeAndSplitHiddenSeparation() {
        let pinned = ["codex", "claude", "orca:codex", "helper-bot", "orca"]
        let pinnedHarnesses = EntityKeyBridge.pinnedHarnesses(from: pinned)
        #expect(pinnedHarnesses == [.codex, .claudeCode, .orca])

        let pinnedOrca = EntityKeyBridge.pinnedOrcaBots(from: pinned)
        #expect(pinnedOrca == ["orca:codex", "helper-bot"])
        #expect(!pinnedOrca.contains("codex"))
        #expect(!pinnedOrca.contains("claude"))
        #expect(!pinnedOrca.contains("claude-code"))
        #expect(!pinnedOrca.contains("orca"))

        // Never calls PetTarget.fromLegacyBotId on "orca:codex"
        #expect(EntityKeyBridge.petTarget(from: "orca:codex") == .orcaBot(botId: "codex"))
        #expect(EntityKeyBridge.petTarget(from: "codex") == .harness(.codex))
        #expect(EntityKeyBridge.petTarget(from: "orca") == .harness(.orca))
        #expect(EntityKeyBridge.petTarget(from: "helper-bot") == .orcaBot(botId: "helper-bot"))
        #expect(EntityKeyBridge.petTarget(from: "orca:a:b") == nil)

        // Independent hide flags in split mode
        let hidden = EntityKeyBridge.hiddenTargets(from: ["orca:alpha"])
        #expect(hidden == [.orcaBot(botId: "alpha")])
        #expect(!hidden.contains(.harness(.orca)))

        let orcaHiddenOnly = EntityKeyBridge.hiddenTargets(from: ["orca"])
        #expect(orcaHiddenOnly == [.harness(.orca)])
        #expect(!orcaHiddenOnly.contains(.orcaBot(botId: "alpha")))

        // Ephemeral onboarding guide is never persisted.
        let dirtyState = PersistedStageState(
            placements: ["stage-guide": PetPlacement(anchorX: 100, anchorY: 100), "codex": PetPlacement(anchorX: 200, anchorY: 100)],
            hiddenBots: ["stage-guide", "orca:alpha"],
            peekEdges: ["stage-guide": .left, "codex": .right]
        )
        let cleanState = EntityKeyBridge.sanitizePersistedState(dirtyState)
        #expect(cleanState.placements.keys.sorted() == ["codex"])
        #expect(cleanState.hiddenBots == ["orca:alpha"])
        #expect(cleanState.peekEdges.keys.sorted() == ["codex"])
    }

    // MARK: - Dynamic TTS Trust Gate (.untrustedEvent Always Blocked)

    @Test("External / untrusted events can never execute a confirmed local TTS command, and disk edits revoke trust immediately")
    func testDynamicTTSTrustBlocksUntrustedEvents() throws {
        let dir = try makeIsolatedTempDir("orca-tts-trust")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.json")
        let trustURL = dir.appendingPathComponent("tts-command-trust.json")
        let configStore = ConfigStore(fileURL: configURL)
        let trustStore = LocalTTSCommandTrustStore(fileURL: trustURL)

        let rawCmd = "/usr/bin/say --rate 180 {text}"
        guard case .success(let validated) = TTSCommandValidator.validateCommand(rawCmd) else {
            Issue.record("Expected valid command template")
            return
        }

        var cfg = StageConfig.default.settingVoiceMode(.custom)
        cfg.ttsSpeakCommand = rawCmd
        cfg = cfg.confirmingTTSCommand()
        let written = try configStore.write(cfg)

        try trustStore.saveRecord(TTSCommandTrustRecord(
            commandSHA256: validated.sha256,
            configRevision: written.revision,
            confirmedAtMs: 1_766_179_000_000
        ))

        let liveValidator = TTSCommandAuthorization.makeLiveTrustValidator(
            configStore: configStore,
            trustStore: trustStore
        )

        // Direct user click succeeds while receipt matches disk revision.
        #expect(TTSCommandAuthorization.canExecute(
            command: validated,
            invocationSource: .userClick,
            trustValidator: liveValidator,
            legacyStaticConfirmed: false
        ) == true)

        // External / hook event MUST always be rejected even with valid receipt AND legacyStaticConfirmed == true.
        #expect(TTSCommandAuthorization.canExecute(
            command: validated,
            invocationSource: .untrustedEvent,
            trustValidator: liveValidator,
            legacyStaticConfirmed: true
        ) == false)

        // Without dynamic trustValidator, static true MUST fail closed.
        #expect(TTSCommandAuthorization.canExecute(
            command: validated,
            invocationSource: .userClick,
            trustValidator: nil,
            legacyStaticConfirmed: true
        ) == false)

        // External edit to config.json invalidates revision-bound trust immediately.
        var edited = written.config
        edited.spriteScale = 1.25
        _ = try configStore.write(edited)
        #expect(TTSCommandAuthorization.canExecute(
            command: validated,
            invocationSource: .userClick,
            trustValidator: liveValidator,
            legacyStaticConfirmed: true
        ) == false)
    }

    // MARK: - Recall, Timed Pause Expiry & Locomotion Extended Key Contract

    @Test("Recall clears hidden/placements/peeks without persisting stage-guide, timed pause auto-resumes, and preferredExtendedKey separates movement")
    func testRecallPauseAndPreferredExtendedKey() throws {
        let dir = try makeIsolatedTempDir("orca-recall-pause")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configStore = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let stateStore = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sm = StageStateMachine(
            config: StageConfig.default.pinning(botId: "codex", pinned: true),
            stageWidth: 1200,
            registry: BotRegistry(scanImmediately: false),
            stateStore: stateStore
        )

        let t0 = 10_000.0
        sm.pause(durationSec: 5.0, now: t0)
        #expect(sm.config.paused == true)
        #expect(sm.config.pauseUntil == t0 + 5.0)
        _ = try configStore.write(sm.config)

        let before = (sm.config.paused, sm.config.pauseUntil)
        sm.tick(dt: 0.1, now: t0 + 6.0)
        let after = (sm.config.paused, sm.config.pauseUntil)
        #expect(before != after)
        #expect(sm.config.paused == false)
        #expect(sm.config.pauseUntil == nil)
        _ = try configStore.write(sm.config)
        #expect(configStore.load().paused == false)

        // Hide and recall clears state without persisting stage-guide.
        sm.setHidden(target: .harness(.codex), hidden: true, now: t0 + 7.0)
        #expect(sm.hiddenBots.contains("codex"))
        _ = sm.recallAllPets(now: t0 + 8.0)
        let cleanState = EntityKeyBridge.sanitizePersistedState(PersistedStageState(
            placements: sm.placements,
            hiddenBots: Array(sm.hiddenBots).sorted(),
            peekEdges: sm.persistedPeekEdges
        ))
        _ = try stateStore.write(cleanState)
        #expect(stateStore.load().hiddenBots.isEmpty)
        #expect(!stateStore.load().placements.keys.contains(BotRegistry.onboardingGuideProfileId))
        #expect(sm.config.pinnedBots == ["codex"])

        // Stationary working bot exposes activity key; moving bot returns nil.
        let snap = SessionStore(clock: ManualSessionClock(wallMs: Int64(t0 * 1000), continuousMs: 1_000))
        #expect(snap.beginPendingHandshake(harness: .codex, connectionId: "conn_c1", hookWrittenAtMs: Int64(t0 * 1000) - 100))
        _ = snap.ingest(event: Event(
            type: .agentStatus,
            source: .hook,
            harness: .codex,
            eventId: "e_work",
            occurredAtMs: Int64(t0 * 1000),
            state: .working,
            sessionId: "s_work",
            activity: .coding,
            connectionId: "conn_c1"
        ), provenance: .authenticatedHookHTTP)
        _ = sm.applySnapshot(snap.snapshot(), now: t0 + 9.0)
        #expect(sm.preferredExtendedKey(for: "codex") == "coding")
        #expect(sm.bots["codex"]?.isMoving == false)
    }

    @Test("Paused with enabled=true reports visibility_reason=paused, and stage-guide uses unified context menu")
    func testPausedVisibilityReasonAndStageGuideUnifiedMenu() throws {
        var cfg = StageConfig.default
        cfg.paused = true
        cfg.enabled = true
        let store = SessionStore(clock: ManualSessionClock(wallMs: 1_766_179_000_000, continuousMs: 1_000))
        let pausedSnap = store.snapshot(context: SnapshotContext(
            runtimeState: .paused,
            visible: false,
            visibilityReason: "paused",
            language: .zh
        ))
        let decision = WindowTrackerCore.evaluateDisplay(
            snapshot: pausedSnap,
            context: StageDisplayContext(
                displayMode: cfg.displayMode,
                enabled: cfg.enabled || cfg.paused,
                frontmost: nil,
                runningCandidates: [],
                windows: [],
                ownPID: 999,
                currentUID: Darwin.getuid(),
                primaryScreenHeight: 900,
                activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
            )
        )
        #expect(decision.visible == false)
        #expect(decision.reason == "paused")

        let guideTarget = try #require(EntityKeyBridge.petTarget(from: BotRegistry.onboardingGuideProfileId))
        let entries = UnifiedMenuModel.buildMenu(
            snapshot: pausedSnap,
            presentation: .contextMenu(target: guideTarget),
            options: MenuBuildOptions(pinnedOrcaBots: EntityKeyBridge.pinnedOrcaBots(from: cfg.pinnedBots))
        )
        #expect(entries.contains { entry in
            if case .header(let id, _, _, _, _) = entry { return id == "guide-header" }
            return false
        })
        #expect(entries.contains { entry in
            if case .action(_, _, let action, _, _, _, _, _) = entry { return action == .resume }
            return false
        })
        #expect(!entries.contains { entry in
            if case .action(_, let title, _, _, _, _, _, _) = entry {
                return title == "关闭" || title == "Close"
            }
            return false
        })
    }

    @Test("End-to-end ORCA_AGENT_SESSION_ID folds nested Codex hook under Orca without double-acting; independent CLI stays visible")
    func testOrcaNestedParentFoldingEndToEnd() throws {
        let nowMs: Int64 = 1_766_179_000_000
        let nowSec = Double(nowMs) / 1000.0
        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 10_000)
        let store = SessionStore(clock: clock, initialOrcaSplitNamedBots: true)
        let orcaSessionUUID = "11111111-2222-4333-8444-555555555555"

        #expect(store.beginPendingHandshake(harness: .orca, connectionId: "conn_orca_parent", hookWrittenAtMs: nowMs - 1_000))
        #expect(store.beginPendingHandshake(harness: .codex, connectionId: "conn_codex_child", hookWrittenAtMs: nowMs - 1_000))

        // Register active Orca parent session sharing the same directory basename.
        let orcaParent = Event(
            type: .agentStatus,
            source: .orca,
            harness: .orca,
            eventId: "evt_orca_parent_1",
            occurredAtMs: nowMs,
            state: .working,
            sessionId: orcaSessionUUID,
            cwdBasename: "shared-repo",
            connectionId: "conn_orca_parent",
            bot: "alpha",
            displayName: "Alpha"
        )
        let parentIngest = store.ingest(event: orcaParent, provenance: .authenticatedOrcaPlugin)
        #expect(parentIngest.handshake == .verified)

        let sm = StageStateMachine(
            config: StageConfig.default,
            stageWidth: 1200,
            registry: BotRegistry(scanImmediately: false)
        )

        // 1) Codex hook WITH ORCA_AGENT_SESSION_ID matching the active Orca UUID -> folded, no standalone pet.
        let nestedInv = HookInvocation(
            mode: .codex,
            event: "UserPromptSubmit",
            overrides: HookOverrides(connectionId: "conn_codex_child")
        )
        let nestedRaw = Data("{\"session_id\":\"codex-nested-1\",\"cwd\":\"/Users/exampleuser/shared-repo\"}".utf8)
        let nestedEvent = try #require(HookEventNormalizer.normalizeHook(
            invocation: nestedInv,
            rawJSON: nestedRaw,
            hostMetadata: nil,
            nowMs: nowMs + 100,
            currentHome: "/Users/exampleuser",
            environment: ["ORCA_AGENT_SESSION_ID": orcaSessionUUID]
        ))
        #expect(nestedEvent.parentSessionId == orcaSessionUUID)
        let nestedWire = try #require(HookEventNormalizer.encodeEvent(nestedEvent))
        guard case .success(.agentStatus(let nestedDecoded)) = EventDecoder.decode(
            nestedWire,
            provenance: .authenticatedHookHTTP,
            fallbackTimestampMs: nowMs + 100
        ) else {
            Issue.record("Expected strict v2 EventDecoder success for nested Codex hook")
            return
        }
        let nestedResult = store.ingest(nestedDecoded)
        let parentKey = SessionKey(harness: .orca, sessionId: orcaSessionUUID, botNamespace: "alpha")
        let nestedKey = SessionKey(harness: .codex, sessionId: "codex-nested-1")
        #expect(nestedResult.outcome == .acceptedFolded(child: nestedKey, parent: parentKey))
        #expect(store.foldedChildren(for: parentKey).contains { $0.key == nestedKey })
        #expect(nestedResult.snapshot.harnesses.first(where: { $0.harness == .codex })?.activeSessionCount == 0)

        let desktopCtx = StageDisplayContext(
            displayMode: .desktop,
            enabled: true,
            frontmost: nil,
            runningCandidates: [],
            windows: [],
            ownPID: 999,
            currentUID: Darwin.getuid(),
            primaryScreenHeight: 900,
            activeScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let nestedDecision = WindowTrackerCore.evaluateDisplay(snapshot: nestedResult.snapshot, context: desktopCtx)
        #expect(nestedDecision.visibleEntityIds.contains("orca:alpha"))
        #expect(!nestedDecision.visibleEntityIds.contains("codex"))
        let nestedReport = sm.applySnapshot(nestedResult.snapshot, displayDecision: nestedDecision, now: nowSec + 0.1)
        #expect(nestedReport.visibleEntityIds.contains("orca:alpha"))
        #expect(!nestedReport.visibleEntityIds.contains("codex"))

        // 2) Independent Codex CLI in the SAME directory WITHOUT ORCA_AGENT_SESSION_ID -> visible alongside Orca.
        let indepRaw = Data("{\"session_id\":\"codex-indep-2\",\"cwd\":\"/Users/exampleuser/shared-repo\"}".utf8)
        let indepEvent = try #require(HookEventNormalizer.normalizeHook(
            invocation: nestedInv,
            rawJSON: indepRaw,
            hostMetadata: nil,
            nowMs: nowMs + 200,
            currentHome: "/Users/exampleuser",
            environment: [:]
        ))
        #expect(indepEvent.parentSessionId == nil)
        let indepWire = try #require(HookEventNormalizer.encodeEvent(indepEvent))
        guard case .success(.agentStatus(let indepDecoded)) = EventDecoder.decode(
            indepWire,
            provenance: .authenticatedHookHTTP,
            fallbackTimestampMs: nowMs + 200
        ) else {
            Issue.record("Expected strict v2 EventDecoder success for independent Codex hook")
            return
        }
        let indepResult = store.ingest(indepDecoded)
        let indepKey = SessionKey(harness: .codex, sessionId: "codex-indep-2")
        #expect(indepResult.outcome == .acceptedActive(indepKey))
        #expect(indepResult.snapshot.harnesses.first(where: { $0.harness == .codex })?.activeSessionCount == 1)

        let indepDecision = WindowTrackerCore.evaluateDisplay(snapshot: indepResult.snapshot, context: desktopCtx)
        #expect(indepDecision.visibleEntityIds.contains("orca:alpha"))
        #expect(indepDecision.visibleEntityIds.contains("codex"))
        let indepReport = sm.applySnapshot(indepResult.snapshot, displayDecision: indepDecision, now: nowSec + 0.2)
        #expect(indepReport.visibleEntityIds.contains("orca:alpha"))
        #expect(indepReport.visibleEntityIds.contains("codex"))
    }

    @Test("LoginItem adapter 3-state mapping handles default kickstart, RUN_AT_LOAD=1 managed, and dual-enabled unregister")
    func testLoginAdapterThreeStateMapping() {
        final class FakeLoginService: LoginServiceProviding {
            var currentStatus: LoginItemStatus
            var registerCalls = 0
            var unregisterCalls = 0

            init(_ status: LoginItemStatus) {
                self.currentStatus = status
            }

            func register() throws {
                registerCalls += 1
                currentStatus = .enabled
            }

            func unregister() throws {
                unregisterCalls += 1
                currentStatus = .notRegistered
            }

            func openSystemSettingsLoginItems() {}
        }

        // Mirrors StageController.AppDelegateLoginControllerAdapter.map(snapshot:)
        func mapAdapterState(_ snapshot: LoginItemSnapshot) -> LaunchAtLoginState {
            if (snapshot.isManagedByLaunchAgent || snapshot.lastError == .managedByLaunchAgent) && !snapshot.canToggle {
                return .managedByLaunchAgent
            }
            switch snapshot.status {
            case .enabled: return .enabled
            case .notRegistered: return .disabled
            case .requiresApproval: return .requiresApproval
            case .notFound: return .notFound
            case .unknown: return .error
            }
        }

        // 1) Default install.sh kickstart (RUN_AT_LOAD=0, SMAppService notRegistered) -> .disabled and toggle-on allowed.
        let defaultEnv = [
            "XPC_SERVICE_NAME": "com.local.orca-pet-stage",
            "ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD": "0"
        ]
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: defaultEnv) == false)
        let defaultService = FakeLoginService(.notRegistered)
        let defaultCore = LoginControllerCore(
            service: defaultService,
            isAppBundle: true,
            isManagedByLaunchAgent: LoginItemEnvironment.isManagedByLaunchAgent(environment: defaultEnv)
        )
        let defaultSnap = defaultCore.refresh()
        #expect(defaultSnap.canToggle == true)
        #expect(mapAdapterState(defaultSnap) == .disabled)
        let enableRes = defaultCore.setEnabled(true)
        #expect(enableRes.succeeded == true)
        #expect(defaultService.registerCalls == 1)
        #expect(mapAdapterState(enableRes.snapshot) == .enabled)

        // 2) --run-at-load (RUN_AT_LOAD=1, SMAppService notRegistered) -> .managedByLaunchAgent (locked disabled).
        let managedEnv = [
            "XPC_SERVICE_NAME": "com.local.orca-pet-stage",
            "ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD": "1"
        ]
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: managedEnv) == true)
        let managedService = FakeLoginService(.notRegistered)
        let managedCore = LoginControllerCore(
            service: managedService,
            isAppBundle: true,
            isManagedByLaunchAgent: LoginItemEnvironment.isManagedByLaunchAgent(environment: managedEnv)
        )
        let managedSnap = managedCore.refresh()
        #expect(managedSnap.isManagedByLaunchAgent == true)
        #expect(managedSnap.canToggle == false)
        #expect(mapAdapterState(managedSnap) == .managedByLaunchAgent)
        let blockedEnable = managedCore.setEnabled(true)
        #expect(blockedEnable.succeeded == false)
        #expect(managedService.registerCalls == 0)
        #expect(mapAdapterState(blockedEnable.snapshot) == .managedByLaunchAgent)

        // 3) Dual-enabled migration (RUN_AT_LOAD=1, SMAppService enabled) -> .enabled and allows unregistering duplicate.
        let dualService = FakeLoginService(.enabled)
        let dualCore = LoginControllerCore(
            service: dualService,
            isAppBundle: true,
            isManagedByLaunchAgent: LoginItemEnvironment.isManagedByLaunchAgent(environment: managedEnv)
        )
        let dualSnap = dualCore.refresh()
        #expect(dualSnap.isManagedByLaunchAgent == true)
        #expect(dualSnap.status == .enabled)
        #expect(dualSnap.canToggle == true)
        #expect(mapAdapterState(dualSnap) == .enabled)
        let disableRes = dualCore.setEnabled(false)
        #expect(disableRes.succeeded == true)
        #expect(dualService.unregisterCalls == 1)
        #expect(disableRes.snapshot.status == .notRegistered)
        #expect(disableRes.snapshot.canToggle == false)
        #expect(mapAdapterState(disableRes.snapshot) == .managedByLaunchAgent)
    }

    @Test("Orca bridge handshake exposes connection_id in GET /state, ignores /sync, verifies on matching v2 agent.status, and never downgrades verified state")
    func testOrcaBridgePendingToConnectedHandshake() throws {
        let nowMs: Int64 = 1_766_180_000_000
        let clock = ManualSessionClock(wallMs: nowMs, continuousMs: 20_000)
        let store = SessionStore(clock: clock)
        let connId = "orca-00000000-0000-0000-0000-000000000001"

        // Register Orca bridge generation before opening HTTP (never touches HookInstaller or sevenTools).
        #expect(!HarnessID.sevenTools.contains(.orca))
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: connId, hookWrittenAtMs: nowMs))

        var verifiedCallbacks: [HarnessID] = []
        let dispatcher = makeDispatcher(
            sessionStore: store,
            onVerifiedHandshake: { harness, _, _ in
                verifiedCallbacks.append(harness)
            },
            now: Double(nowMs) / 1000.0
        )

        // 1) GET /state exposes orca_connection.connection_id while state is pending_handshake.
        let st1Resp = dispatcher.handle(ParsedHTTPRequest(method: "GET", path: "/state", headers: authHeaders(contentType: nil, token: testToken), body: Data()))
        #expect(st1Resp.statusCode == 200)
        let st1 = try #require(try JSONSerialization.jsonObject(with: st1Resp.body) as? [String: Any])
        let orcaConn1 = try #require(st1["orca_connection"] as? [String: Any])
        #expect(orcaConn1["state"] as? String == "pending_handshake")
        #expect(orcaConn1["handshake_verified"] as? Bool == false)
        #expect(orcaConn1["connection_id"] as? String == connId)
        #expect(st1["connected_harness_count"] as? Int == 0)
        #expect(st1["first_run_onboarding_needed"] as? Bool == true)

        // 2) POST /sync (non-real status event) must NOT promote .orca to connected.
        let syncBody = """
        {"source":"orca","bots":[{"bot":"helper-a","state":"working","occurred_at_ms":\(nowMs)}]}
        """
        #expect(dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/sync", headers: authHeaders(token: testToken), body: Data(syncBody.utf8))).statusCode == 200)
        #expect(store.connectionSnapshot(for: .orca).isHandshakeVerified == false)
        #expect(store.connectionSnapshot(for: .orca).state == .pendingHandshake)

        // 3) Real authenticated v2 agent.status event with matching connection_id verifies .orca handshake.
        let validEvent = """
        {"v":2,"type":"agent.status","source":"orca","harness":"orca","event_id":"orca-evt-1","occurred_at_ms":\(nowMs + 10),"state":"working","bot":"helper-a","session_id":"orca-sess-1","host_bundle":"com.stablyai.orca","connection_id":"\(connId)"}
        """
        let evResp = dispatcher.handle(ParsedHTTPRequest(method: "POST", path: "/event", headers: authHeaders(token: testToken), body: Data(validEvent.utf8)))
        #expect(evResp.statusCode == 200)
        #expect(verifiedCallbacks.isEmpty) // HookInstaller callback remains strictly sevenTools.

        let st2Resp = dispatcher.handle(ParsedHTTPRequest(method: "GET", path: "/state", headers: authHeaders(contentType: nil, token: testToken), body: Data()))
        #expect(st2Resp.statusCode == 200)
        let st2 = try #require(try JSONSerialization.jsonObject(with: st2Resp.body) as? [String: Any])
        let orcaConn2 = try #require(st2["orca_connection"] as? [String: Any])
        #expect(orcaConn2["state"] as? String == "connected")
        #expect(orcaConn2["handshake_verified"] as? Bool == true)
        #expect(orcaConn2["connection_id"] as? String == connId)
        #expect(st2["connected_harness_count"] as? Int == 1)
        #expect(st2["first_run_onboarding_needed"] as? Bool == false)

        // 4) Guard condition: already-connected verified .orca must NOT be downgraded by re-registration.
        let existing = store.connectionSnapshot(for: .orca)
        let shouldSkip = (existing.state == .connected && existing.isHandshakeVerified && !(existing.connectionId ?? "").isEmpty)
        #expect(shouldSkip == true)
        // Re-registering the exact same connection_id directly is also rejected as a no-op.
        #expect(store.beginPendingHandshake(harness: .orca, connectionId: connId, hookWrittenAtMs: nowMs) == false)
        #expect(store.connectionSnapshot(for: .orca).state == .connected)
        #expect(store.connectionSnapshot(for: .orca).isHandshakeVerified == true)
    }
}
