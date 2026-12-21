import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Stage Behavior Settings, Per-Bot Overrides, Guards & Unified Orange Compat Tests")
struct StageBehaviorSettingsTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-behavior-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func makeHTTPRequest(
        method: String = "POST",
        path: String,
        port: UInt16,
        token: String,
        bodyObject: [String: Any]
    ) throws -> ParsedHTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])
        return ParsedHTTPRequest(
            method: method,
            path: path,
            headers: [
                "host": "127.0.0.1:\(port)",
                "authorization": "Bearer \(token)",
                "content-type": "application/json"
            ],
            body: body
        )
    }

    // MARK: - 1. Defaults, Ranges & Legacy Compatibility

    @Test("Defaults reuse maxConcurrentPets=3, doneTTLSec=6.0, on-demand keepVisibleWhileWorking=false, and valid ranges")
    func testDefaultsAndRanges() throws {
        let d = StageConfig.default
        #expect(StageConfig.maxConcurrentPetsRange == 1...20)
        #expect(StageConfig.lingerSecondsRange == 0.0...300.0)
        #expect(StageConfig.defaultMaxConcurrentPets == 3)
        #expect(StageConfig.defaultLingerSeconds == SessionAggregationPolicy.doneTTLSec)
        #expect(StageConfig.defaultLingerSeconds == 6.0)

        #expect(d.maxConcurrentPets == 3)
        #expect(d.maxVisiblePets == 3)
        #expect(d.keepVisibleWhileWorking == false)
        #expect(d.lingerSeconds == 6.0)
        #expect(d.botKeepVisibleWhileWorking.isEmpty)
        #expect(d.botLingerSeconds.isEmpty)
        #expect(d.bubbleStyle == .orange)

        // Legacy JSON missing all new fields decodes with exact defaults and preserves unknown keys.
        let legacyData = Data(#"{"schemaVersion":2,"futureField":"keep"}"#.utf8)
        let decoded = try JSONDecoder().decode(StageConfig.self, from: legacyData)
        #expect(decoded.maxConcurrentPets == 3)
        #expect(decoded.keepVisibleWhileWorking == false)
        #expect(decoded.lingerSeconds == 6.0)
        #expect(decoded.botKeepVisibleWhileWorking.isEmpty)
        #expect(decoded.botLingerSeconds.isEmpty)
        #expect(decoded.bubbleStyle == .orange)
        #expect(decoded.unknownFields["futureField"] == .string("keep"))

        // Legacy snake_case and maxVisiblePets aliases decode without leaking into unknownFields.
        let aliasJSON = Data("""
        {
          "schemaVersion": 2,
          "max_visible_pets": 7,
          "keep_visible_while_working": true,
          "linger_seconds": 12.5,
          "bot_keep_visible_while_working": { "alpha": false, "orca:beta": true },
          "bot_linger_seconds": { "alpha": 0, "orca:beta": 45.25 },
          "bubble_style": "default",
          "customKeep": 42
        }
        """.utf8)
        let aliasDecoded = try JSONDecoder().decode(StageConfig.self, from: aliasJSON)
        #expect(aliasDecoded.maxConcurrentPets == 7)
        #expect(aliasDecoded.maxVisiblePets == 7)
        #expect(aliasDecoded.keepVisibleWhileWorking == true)
        #expect(aliasDecoded.lingerSeconds == 12.5)
        #expect(aliasDecoded.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == false)
        #expect(aliasDecoded.botKeepVisibleWhileWorkingOverride(for: "orca:beta") == true)
        #expect(aliasDecoded.botLingerSecondsOverride(for: "orca:alpha") == 0.0)
        #expect(aliasDecoded.botLingerSecondsOverride(for: "orca:beta") == 45.25)
        #expect(aliasDecoded.bubbleStyle == .orange)
        #expect(aliasDecoded.unknownFields == ["customKeep": .int(42)])

        // Canonical maxConcurrentPets takes precedence over maxVisiblePets when both appear.
        let bothMaxJSON = Data(#"{"schemaVersion":2,"maxConcurrentPets":5,"maxVisiblePets":9}"#.utf8)
        let bothMax = try JSONDecoder().decode(StageConfig.self, from: bothMaxJSON)
        #expect(bothMax.maxConcurrentPets == 5)
    }

    // MARK: - 2. Illegal Values, Clamping & Precision Safety

    @Test("Illegal JSON types, out-of-range numbers, NaN/Inf, and invalid bot keys fall back safely")
    func testIllegalValuesAndClamping() throws {
        // Wrong types for all global & per-bot fields never fail decode and safely fall back to defaults.
        let badTypesJSON = Data("""
        {
          "schemaVersion": 2,
          "maxConcurrentPets": "five",
          "keepVisibleWhileWorking": "yes",
          "lingerSeconds": true,
          "botKeepVisibleWhileWorking": "not-an-object",
          "botLingerSeconds": [1, 2, 3],
          "bubbleStyle": 999
        }
        """.utf8)
        let badDecoded = try JSONDecoder().decode(StageConfig.self, from: badTypesJSON)
        #expect(badDecoded.maxConcurrentPets == 3)
        #expect(badDecoded.keepVisibleWhileWorking == false)
        #expect(badDecoded.lingerSeconds == 6.0)
        #expect(badDecoded.botKeepVisibleWhileWorking.isEmpty)
        #expect(badDecoded.botLingerSeconds.isEmpty)
        #expect(badDecoded.bubbleStyle == .orange)

        // Bool in numeric field & numeric in bool field rejected via StageConfigPatch.
        let patchBad = StageConfigPatch.fromJSONObject([
            "maxConcurrentPets": true,
            "keepVisibleWhileWorking": 1,
            "lingerSeconds": false,
            "botKeepVisibleWhileWorking": [
                "orca:alpha": "true",
                "orca:beta": 1,
                "orca:gamma": true,
                "group-room": true,
                "stage-guide": true,
                "../evil": true
            ],
            "botLingerSeconds": [
                "orca:alpha": "10",
                "orca:beta": true,
                "orca:gamma": 15.5,
                "orca:zero": 0,
                "group-room": 5,
                "orca:a:b": 5
            ]
        ])
        let appliedBad = patchBad.apply(to: .default)
        #expect(appliedBad.maxConcurrentPets == 3)
        #expect(appliedBad.keepVisibleWhileWorking == false)
        #expect(appliedBad.lingerSeconds == 6.0)
        #expect(appliedBad.botKeepVisibleWhileWorking == ["orca:gamma": true])
        #expect(appliedBad.botLingerSeconds == ["orca:gamma": 15.5, "orca:zero": 0.0])

        // Out-of-range clamping & non-finite safety.
        #expect(StageConfig.clampMaxConcurrentPets(-5) == 1)
        #expect(StageConfig.clampMaxConcurrentPets(0) == 1)
        #expect(StageConfig.clampMaxConcurrentPets(1) == 1)
        #expect(StageConfig.clampMaxConcurrentPets(20) == 20)
        #expect(StageConfig.clampMaxConcurrentPets(999) == 20)

        #expect(StageConfig.clampLingerSeconds(-10.0) == 0.0)
        #expect(StageConfig.clampLingerSeconds(-0.0) == 0.0)
        #expect(StageConfig.clampLingerSeconds(-0.0).sign == .plus)
        #expect(StageConfig.clampLingerSeconds(0.0) == 0.0)
        #expect(StageConfig.clampLingerSeconds(6.25) == 6.25)
        #expect(StageConfig.clampLingerSeconds(300.0) == 300.0)
        #expect(StageConfig.clampLingerSeconds(999.0) == 300.0)
        #expect(StageConfig.clampLingerSeconds(.nan) == 6.0)
        #expect(StageConfig.clampLingerSeconds(.infinity) == 6.0)
        #expect(StageConfig.clampLingerSeconds(-.infinity) == 6.0)

        // Setting non-finite per-bot linger is a safe no-op.
        let baseCfg = StageConfig.default.settingBotLingerSeconds(12.0, for: "orca:alpha")
        #expect(baseCfg.settingBotLingerSeconds(.nan, for: "orca:alpha").botLingerSecondsOverride(for: "orca:alpha") == 12.0)
        #expect(baseCfg.settingBotLingerSeconds(.infinity, for: "orca:alpha").botLingerSecondsOverride(for: "orca:alpha") == 12.0)
    }

    // MARK: - 3. Per-Bot Isolation, Inheritance & Restore to Inherit

    @Test("Per-bot overrides isolate distinct bots and harnesses, support nil restore-to-inherit, and keep canonical precedence")
    func testPerBotIsolationAndInheritance() throws {
        var cfg = StageConfig.default
        cfg.keepVisibleWhileWorking = false
        cfg.lingerSeconds = 6.0

        // Inherit global when no override exists.
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == nil)
        #expect(cfg.effectiveKeepVisibleWhileWorking(for: "orca:alpha") == false)
        #expect(cfg.botLingerSecondsOverride(for: "orca:alpha") == nil)
        #expect(cfg.effectiveLingerSeconds(for: "orca:alpha") == 6.0)

        // Override alpha (keep=true, linger=0 immediate exit) and beta (keep=false, linger=25.5).
        cfg = cfg
            .settingBotKeepVisibleWhileWorking(true, for: "orca:alpha")
            .settingBotLingerSeconds(0.0, for: "orca:alpha")
            .settingBotKeepVisibleWhileWorking(false, for: "orca:beta")
            .settingBotLingerSeconds(25.5, for: "orca:beta")

        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == true)
        #expect(cfg.botLingerSecondsOverride(for: "orca:alpha") == 0.0)
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:beta") == false)
        #expect(cfg.botLingerSecondsOverride(for: "orca:beta") == 25.5)
        // Unrelated gamma still inherits global.
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:gamma") == nil)
        #expect(cfg.botLingerSecondsOverride(for: "orca:gamma") == nil)

        // Changing global updates gamma immediately without affecting alpha or beta overrides.
        cfg.keepVisibleWhileWorking = true
        cfg.lingerSeconds = 30.0
        #expect(cfg.effectiveKeepVisibleWhileWorking(for: "orca:gamma") == true)
        #expect(cfg.effectiveLingerSeconds(for: "orca:gamma") == 30.0)
        #expect(cfg.effectiveKeepVisibleWhileWorking(for: "orca:beta") == false)
        #expect(cfg.effectiveLingerSeconds(for: "orca:alpha") == 0.0)

        // Strict namespace isolation: `orca:codex` MUST NOT collide with harness `codex`, nor `orca:claude` with `claude-code`.
        cfg = cfg
            .settingBotKeepVisibleWhileWorking(true, for: "codex")
            .settingBotLingerSeconds(10.0, for: "codex")
            .settingBotKeepVisibleWhileWorking(false, for: "orca:codex")
            .settingBotLingerSeconds(40.0, for: "orca:codex")
            .settingBotLingerSeconds(18.0, for: "claude")

        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "codex") == true)
        #expect(cfg.botLingerSecondsOverride(for: "codex") == 10.0)
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:codex") == false)
        #expect(cfg.botLingerSecondsOverride(for: "orca:codex") == 40.0)
        #expect(cfg.botLingerSecondsOverride(for: "claude-code") == 18.0)
        #expect(cfg.botLingerSecondsOverride(for: "orca:claude") == nil)

        // Restore alpha to inherit with nil -> removes override so alpha tracks global again.
        cfg = cfg
            .settingBotKeepVisibleWhileWorking(nil, for: "orca:alpha")
            .settingBotLingerSeconds(nil, for: "orca:alpha")
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == nil)
        #expect(cfg.botLingerSecondsOverride(for: "orca:alpha") == nil)
        #expect(cfg.effectiveKeepVisibleWhileWorking(for: "orca:alpha") == true)
        #expect(cfg.effectiveLingerSeconds(for: "orca:alpha") == 30.0)
        // Beta remains untouched.
        #expect(cfg.botKeepVisibleWhileWorkingOverride(for: "orca:beta") == false)
        #expect(cfg.botLingerSecondsOverride(for: "orca:beta") == 25.5)

        // Canonical key wins deterministically over legacy bare slug / alias if both exist in JSON.
        let precedenceJSON = Data("""
        {
          "schemaVersion": 2,
          "botKeepVisibleWhileWorking": { "alpha": false, "orca:alpha": true, "claude": false, "claude-code": true },
          "botLingerSeconds": { "alpha": 5.0, "orca:alpha": 19.5, "dsh": 3.0, "deepseek-harness": 22.0 }
        }
        """.utf8)
        let prec = try JSONDecoder().decode(StageConfig.self, from: precedenceJSON)
        #expect(prec.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == true)
        #expect(prec.botKeepVisibleWhileWorkingOverride(for: "claude-code") == true)
        #expect(prec.botLingerSecondsOverride(for: "orca:alpha") == 19.5)
        #expect(prec.botLingerSecondsOverride(for: "deepseek-harness") == 22.0)

        // Invalid / group / guide IDs are rejected without mutating config.
        let snapshotBefore = cfg
        for invalid in ["", "   ", "stage-guide", "orca:stage-guide", "group-team", "orca:group-team", "orca:a:b", "foo:bar", "../alpha"] {
            #expect(StageConfig.canonicalBehaviorBotKey(for: invalid) == nil)
            cfg = cfg.settingBotKeepVisibleWhileWorking(true, for: invalid)
            cfg = cfg.settingBotLingerSeconds(10.0, for: invalid)
        }
        #expect(cfg == snapshotBefore)
    }

    // MARK: - 4. Persistence Across Restart, Corrupt Guard & Reducer Sync

    @Test("Stage behavior settings persist across ConfigStore restart, sync to SettingsReducer, and refuse corrupt/future overwrites")
    func testPersistenceAcrossRestartAndReducerSync() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cfgURL = tmp.appendingPathComponent("config.json")

        // Seed existing v2 file with legacy bubbleStyle=default and custom unknown key; read MUST NOT rewrite disk.
        let initialRaw = Data(#"{"schemaVersion":2,"bubbleStyle":"default","maxConcurrentPets":4,"futureNote":"keep-me"}"#.utf8)
        try initialRaw.write(to: cfgURL)
        #expect(chmod(cfgURL.path, 0o600) == 0)

        let store1 = ConfigStore(fileURL: cfgURL)
        let firstLoad = store1.loadResult()
        #expect(firstLoad.error == nil)
        #expect(firstLoad.config.maxConcurrentPets == 4)
        #expect(firstLoad.config.keepVisibleWhileWorking == false)
        #expect(firstLoad.config.lingerSeconds == 6.0)
        #expect(firstLoad.config.bubbleStyle == .orange)
        #expect(try Data(contentsOf: cfgURL) == initialRaw)

        // Persist global + per-bot overrides.
        _ = try store1.update { cfg in
            cfg.maxVisiblePets = 8
            cfg.keepVisibleWhileWorking = true
            cfg.lingerSeconds = 15.5
            cfg = cfg.settingBotKeepVisibleWhileWorking(false, for: "orca:alpha")
            cfg = cfg.settingBotLingerSeconds(0.0, for: "orca:alpha")
            cfg = cfg.settingBotKeepVisibleWhileWorking(true, for: "orca:beta")
            cfg = cfg.settingBotLingerSeconds(45.0, for: "orca:beta")
        }

        // Simulate full app restart with brand-new ConfigStore.
        let store2 = ConfigStore(fileURL: cfgURL)
        let restarted = store2.loadResult()
        #expect(restarted.error == nil)
        #expect(restarted.config.maxConcurrentPets == 8)
        #expect(restarted.config.maxVisiblePets == 8)
        #expect(restarted.config.keepVisibleWhileWorking == true)
        #expect(restarted.config.lingerSeconds == 15.5)
        #expect(restarted.config.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == false)
        #expect(restarted.config.botLingerSecondsOverride(for: "orca:alpha") == 0.0)
        #expect(restarted.config.botKeepVisibleWhileWorkingOverride(for: "orca:beta") == true)
        #expect(restarted.config.botLingerSecondsOverride(for: "orca:beta") == 45.0)
        #expect(restarted.config.bubbleStyle == .orange)
        #expect(restarted.config.unknownFields["futureNote"] == .string("keep-me"))

        // Verify SettingsReducer syncs all stage behavior fields and per-bot lookups cleanly.
        var viewState = SettingsViewState()
        #expect(viewState.maxVisiblePets == 3)
        #expect(viewState.keepVisibleWhileWorking == false)
        #expect(viewState.lingerSeconds == 6.0)
        #expect(viewState.bubbleStyle == .orange)

        SettingsReducer.reduce(
            state: &viewState,
            action: .syncData(
                snapshot: nil,
                config: restarted.config,
                configRevision: restarted.revision,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000,
                orcaAppInstalled: false
            )
        )
        #expect(viewState.maxVisiblePets == 8)
        #expect(viewState.keepVisibleWhileWorking == true)
        #expect(viewState.lingerSeconds == 15.5)
        #expect(viewState.botKeepVisibleWhileWorking("orca:alpha") == false)
        #expect(viewState.botLingerSeconds("orca:alpha") == 0.0)
        #expect(viewState.botKeepVisibleWhileWorking("orca:beta") == true)
        #expect(viewState.botLingerSeconds("orca:beta") == 45.0)
        #expect(viewState.botKeepVisibleWhileWorking("orca:gamma") == nil)
        #expect(viewState.botLingerSeconds("orca:gamma") == nil)
        #expect(viewState.bubbleStyle == .orange)

        // Restore alpha to inherit and verify across second restart.
        _ = try store2.update { cfg in
            cfg = cfg.settingBotKeepVisibleWhileWorking(nil, for: "orca:alpha")
            cfg = cfg.settingBotLingerSeconds(nil, for: "orca:alpha")
        }
        let store3 = ConfigStore(fileURL: cfgURL)
        let afterClear = store3.loadResult().config
        #expect(afterClear.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == nil)
        #expect(afterClear.botLingerSecondsOverride(for: "orca:alpha") == nil)
        #expect(afterClear.botKeepVisibleWhileWorkingOverride(for: "orca:beta") == true)
        #expect(afterClear.botLingerSecondsOverride(for: "orca:beta") == 45.0)

        // Future schema version on disk MUST refuse overwrite and preserve bytes verbatim.
        let futureRaw = Data(#"{"schemaVersion":99,"maxConcurrentPets":12}"#.utf8)
        try futureRaw.write(to: cfgURL)
        #expect(chmod(cfgURL.path, 0o600) == 0)
        let futureLoad = store3.loadResult()
        #expect(futureLoad.usedLastValidFallback)
        let writeBlocked = (try? store3.update { $0.maxConcurrentPets = 5 }) == nil
        #expect(writeBlocked)
        #expect(try Data(contentsOf: cfgURL) == futureRaw)
    }

    // MARK: - 5. HTTP & EventDecoder Write Guards + Config Field Docs

    @Test("HTTP routes, EventDecoder, and StageConfigPatch.fromHTTPJSONObject guard all stage behavior config keys")
    func testHTTPGuardsAndFieldDocs() throws {
        let port: UInt16 = 47_655
        let token = AuthTokenManager.generateHexToken(byteCount: 32)
        let clock = ManualSessionClock(wallMs: 1_766_180_000_000, continuousMs: 100_000)
        let sessionStore = SessionStore(clock: clock)
        let dispatcher = StageRouteDispatcher(
            port: port,
            authToken: token,
            sessionStore: sessionStore,
            snapshotContextProvider: { .default },
            onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true },
            onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in },
            nowProvider: { Double(clock.now().wallMs) / 1000.0 }
        )

        let guardedKeys = [
            "maxConcurrentPets", "max_concurrent_pets",
            "maxVisiblePets", "max_visible_pets",
            "keepVisibleWhileWorking", "keep_visible_while_working",
            "lingerSeconds", "linger_seconds",
            "botKeepVisibleWhileWorking", "bot_keep_visible_while_working",
            "botLingerSeconds", "bot_linger_seconds",
            "bubbleStyle", "bubble_style"
        ]

        for key in guardedKeys {
            let value: Any = key.lowercased().contains("bot") ? ["orca:alpha": true] : (key.lowercased().contains("bubble") ? "orange" : 5)

            // /config always 403
            let cfgReq = try makeHTTPRequest(path: "/config", port: port, token: token, bodyObject: [key: value])
            #expect(dispatcher.handle(cfgReq).statusCode == 403)

            // /event rejected with 403
            let evReq = try makeHTTPRequest(path: "/event", port: port, token: token, bodyObject: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "codex",
                "event_id": "evt-\(key)",
                "occurred_at_ms": clock.now().wallMs,
                "state": "working",
                "session_id": "sess-1",
                key: value
            ])
            #expect(dispatcher.handle(evReq).statusCode == 403)

            // EventDecoder directly rejects forged key
            let evData = try JSONSerialization.data(withJSONObject: [
                "v": 2,
                "type": "agent.status",
                "source": "hook",
                "harness": "codex",
                "event_id": "evt-dec-\(key)",
                "occurred_at_ms": clock.now().wallMs,
                "state": "working",
                "session_id": "sess-1",
                key: value
            ])
            if case .success = EventDecoder.decode(evData, provenance: .authenticatedHookHTTP, nowMs: clock.now().wallMs) {
                Issue.record("EventDecoder should reject forged config key \(key)")
            }

            // /orca/presentation rejected with 403
            let presReq = try makeHTTPRequest(path: "/orca/presentation", port: port, token: token, bodyObject: [
                "orca_split_named_bots": true,
                key: value
            ])
            #expect(dispatcher.handle(presReq).statusCode == 403)

            // /bubble rejected with 403
            let bubbleReq = try makeHTTPRequest(path: "/bubble", port: port, token: token, bodyObject: [
                "bot": "alpha",
                "text": "hello",
                key: value
            ])
            #expect(dispatcher.handle(bubbleReq).statusCode == 403)

            // /interaction rejected with 403
            let ixReq = try makeHTTPRequest(path: "/interaction", port: port, token: token, bodyObject: [
                "from_bot": "alpha",
                "to_bot": "beta",
                "kind": "handoff",
                key: value
            ])
            #expect(dispatcher.handle(ixReq).statusCode == 403)
        }

        // StageConfigPatch.fromHTTPJSONObject rejects invalid bot IDs & wrong types while keeping valid entries.
        let httpRes = StageConfigPatch.fromHTTPJSONObject([
            "botKeepVisibleWhileWorking": [
                "orca:alpha": true,
                "group-room": true,
                "orca:beta": "not-a-bool"
            ],
            "botLingerSeconds": [
                "orca:alpha": 12.5,
                "stage-guide": 5,
                "orca:beta": true
            ]
        ], allowedPackIds: [])
        #expect(httpRes.rejectedFields.contains("botKeepVisibleWhileWorking.group-room"))
        #expect(httpRes.rejectedFields.contains("botKeepVisibleWhileWorking.orca:beta"))
        #expect(httpRes.rejectedFields.contains("botLingerSeconds.stage-guide"))
        #expect(httpRes.rejectedFields.contains("botLingerSeconds.orca:beta"))
        let appliedHttp = httpRes.patch.apply(to: .default)
        #expect(appliedHttp.botKeepVisibleWhileWorkingOverride(for: "orca:alpha") == true)
        #expect(appliedHttp.botLingerSecondsOverride(for: "orca:alpha") == 12.5)

        // Non-object maps rejected cleanly.
        let httpNonObj = StageConfigPatch.fromHTTPJSONObject([
            "botKeepVisibleWhileWorking": "evil",
            "botLingerSeconds": 42
        ], allowedPackIds: [])
        #expect(httpNonObj.rejectedFields.contains("botKeepVisibleWhileWorking"))
        #expect(httpNonObj.rejectedFields.contains("botLingerSeconds"))

        // Bilingual field docs expose all stage behavior keys and unified orange bubbleStyle.
        for lang in [StageLanguage.en, StageLanguage.zh] {
            let keys = Set(SettingsConfigFieldDoc.allFields(language: lang).map(\.key))
            #expect(keys.contains("maxConcurrentPets"))
            #expect(keys.contains("keepVisibleWhileWorking"))
            #expect(keys.contains("lingerSeconds"))
            #expect(keys.contains("botKeepVisibleWhileWorking"))
            #expect(keys.contains("botLingerSeconds"))
            #expect(SettingsConfigFieldDoc.allFields(language: lang).contains(where: { $0.key == "bubbleStyle" && $0.defaultText == "orange" }))
        }
    }
}
