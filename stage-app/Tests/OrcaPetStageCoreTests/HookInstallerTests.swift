import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64

    init(_ startMs: Int64 = 1_766_200_000_000) {
        self.current = startMs
    }

    func now() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(ms: Int64) {
        lock.lock()
        defer { lock.unlock() }
        current += ms
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HookConnectionChangeEvent] = []

    func append(_ ev: HookConnectionChangeEvent) {
        lock.lock()
        items.append(ev)
        lock.unlock()
    }

    var all: [HookConnectionChangeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }

    var value: T {
        withLock { $0 }
    }
}

private final class SequentialIDGen: @unchecked Sendable {
    private let lock = NSLock()
    private var seq = 0

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        seq += 1
        return "conn_gen_\(seq)"
    }
}

private struct TempHomeFixture {
    let rootURL: URL
    let homeURL: URL
    let clock: TestClock
    let idGen: SequentialIDGen

    init(homeFolderName: String = "home") throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-installer-tests-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent(homeFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: base.path)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: home.path)
        self.rootURL = base
        self.homeURL = home
        self.clock = TestClock()
        self.idGen = SequentialIDGen()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func stageStableBin(
        notifyBody: String = "#!/usr/bin/env bash\nprintf 'ARGV:%s\\n' \"$*\"\n",
        helperBody: String = "#!/usr/bin/env bash\nexit 0\n"
    ) throws {
        let binDir = homeURL.appendingPathComponent(".local/share/orca-pet-stage/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let notifyURL = binDir.appendingPathComponent("notify-stage.sh")
        let helperURL = binDir.appendingPathComponent("StageHelper")
        try Data(notifyBody.utf8).write(to: notifyURL)
        try Data(helperBody.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: notifyURL.path)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: helperURL.path)
    }

    func writeFile(_ relativePath: String, content: String, mode: Int16 = 0o600) throws -> URL {
        let url = homeURL.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
        return url
    }

    func readString(_ relativePath: String) throws -> String {
        let url = homeURL.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func mode(of relativePath: String) throws -> UInt16 {
        let url = homeURL.appendingPathComponent(relativePath)
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt16(st.st_mode & 0o777)
    }

    func makeInstaller(
        expectedUID: uid_t = getuid(),
        planTTLMs: Int64 = 15 * 60 * 1000,
        requireInstalledHelper: Bool = true,
        persistConnectionState: Bool = true,
        executableInPath: @escaping @Sendable (String) -> Bool = { _ in false },
        faultHooks: HookInstallerFaultHooks? = nil
    ) -> HookInstaller {
        let cfg = HookInstallerConfig(
            homeURL: homeURL,
            expectedUID: expectedUID,
            planTTLMs: planTTLMs,
            requireInstalledHelper: requireInstalledHelper,
            persistConnectionState: persistConnectionState,
            nowMs: { [clock] in clock.now() },
            connectionIdGenerator: { [idGen] in idGen.next() },
            executableInPath: executableInPath
        )
        if let faultHooks {
            return HookInstaller(config: cfg, faultHooks: faultHooks)
        }
        return HookInstaller(config: cfg)
    }
}

private func runShell(_ command: String) throws -> (exitCode: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
    proc.arguments = ["-c", command]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    return (
        proc.terminationStatus,
        String(data: outData, encoding: .utf8) ?? "",
        String(data: errData, encoding: .utf8) ?? ""
    )
}

@Suite("v0.5.0 HookInstaller Tests")
struct HookInstallerTests {

    @Test("All 7 tools install, preserve user keys/hooks, keep tool rules, and uninstall cleanly")
    func testAllSevenToolsLifecycle() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        // Seed existing configs with custom user entries, unknown keys, and distinct modes.
        let origClaude = """
        {
          "env": {"KEEP": "1"},
          "hooks": {
            "PreToolUse": [
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo orca-pet-stage user-claude"}]}
            ]
          }
        }
        """
        let origCodex = """
        {
          "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo user-codex"}]}]
          }
        }
        """
        let origCodexToml = "model = \"test-model\"\n"
        let origAG = """
        {
          "user-custom-key": {
            "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "echo user-ag"}]}]
          }
        }
        """
        let origCursor = """
        {
          "version": 2,
          "customFlag": true,
          "hooks": {
            "stop": [{"command": "echo user-cursor", "timeout": 1}]
          }
        }
        """
        let origGemini = """
        {
          "theme": "Default",
          "hooks": {
            "BeforeTool": [{"matcher": ".*", "hooks": [{"name": "user-gemini", "type": "command", "command": "echo user-g"}]}]
          }
        }
        """
        let origDSH = """
        {
          "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo user-dsh"}]}]
          }
        }
        """

        _ = try fx.writeFile(".claude/settings.json", content: origClaude, mode: 0o600)
        _ = try fx.writeFile(".codex/hooks.json", content: origCodex, mode: 0o640)
        _ = try fx.writeFile(".codex/config.toml", content: origCodexToml, mode: 0o600)
        _ = try fx.writeFile(".gemini/config/hooks.json", content: origAG, mode: 0o600)
        _ = try fx.writeFile(".cursor/hooks.json", content: origCursor, mode: 0o644)
        _ = try fx.writeFile(".gemini/settings.json", content: origGemini, mode: 0o600)
        _ = try fx.writeFile(".dsh/hooks.json", content: origDSH, mode: 0o600)
        try FileManager.default.createDirectory(at: fx.homeURL.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)

        let installer = fx.makeInstaller()

        // Detection keeps Antigravity and Gemini CLI strictly separate.
        let agBefore = installer.detectStatus(for: .antigravity)
        let gmBefore = installer.detectStatus(for: .geminiCLI)
        #expect(agBefore.detected == true)
        #expect(gmBefore.detected == true)

        // DSH notes missing bridge plugin and never installs one.
        let dshBefore = installer.detectStatus(for: .deepseekHarness)
        #expect(dshBefore.bridgeDetected == false)
        #expect(dshBefore.bridgeNote?.contains("dsh-hooks-codex") == true)

        for harness in HarnessID.sevenTools {
            let plan = try installer.previewInstall(for: harness)
            #expect(plan.hasFileChanges == true)
            #expect(plan.stableHelperPath == "~/.local/share/orca-pet-stage/bin/notify-stage.sh")
            #expect(plan.files.count == 1)
            #expect(!plan.files[0].unifiedDiff.contains(fx.homeURL.path))
            #expect(!plan.expectedConnectionId.isEmpty)
            if harness == .codex {
                #expect(plan.requiresUserTrustStep == true)
                #expect(plan.trustInstruction?.contains("/hooks") == true)
            }
            let result = try installer.apply(planId: plan.planId)
            #expect(result.applied == true)
            // File write alone MUST NEVER turn connected green.
            #expect(result.connectionState == .pendingHandshake)
        }

        // Codex config.toml untouched.
        #expect(try fx.readString(".codex/config.toml") == origCodexToml)

        // Permissions preserved.
        #expect(try fx.mode(of: ".claude/settings.json") == 0o600)
        #expect(try fx.mode(of: ".codex/hooks.json") == 0o640)
        #expect(try fx.mode(of: ".cursor/hooks.json") == 0o644)
        #expect(try fx.mode(of: ".config/opencode/plugins/orca-pet-stage.js") == 0o644)

        // Verify tool-specific contracts.
        let cursorObj = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".cursor/hooks.json").utf8)) as? [String: Any])
        #expect(cursorObj["version"] as? Int == 2)
        #expect(cursorObj["customFlag"] as? Bool == true)
        let cursorHooks = try #require(cursorObj["hooks"] as? [String: [[String: Any]]])
        for ev in HookInstaller.cursorEvents {
            let ours = (cursorHooks[ev] ?? []).filter { ($0["command"] as? String)?.contains("--cursor-hook") == true }
            #expect(ours.count == 1)
            #expect(ours[0]["timeout"] as? Int == 2)
            #expect(ours[0]["failClosed"] as? Bool == false)
        }

        let geminiObj = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".gemini/settings.json").utf8)) as? [String: Any])
        #expect(geminiObj["theme"] as? String == "Default")
        let geminiHooks = try #require(geminiObj["hooks"] as? [String: [[String: Any]]])
        let btHooks = (geminiHooks["BeforeTool"] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        let oursGemini = btHooks.filter { $0["name"] as? String == "orca-pet-stage" }
        #expect(oursGemini.count == 1)
        #expect(oursGemini[0]["timeout"] as? Int == 5000)

        let agObj = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".gemini/config/hooks.json").utf8)) as? [String: Any])
        #expect(agObj["user-custom-key"] != nil)
        let agBlock = try #require(agObj["orca-pet-stage"] as? [String: Any])
        #expect(Set(agBlock.keys) == Set(["PreInvocation", "PostToolUse", "Stop"]))

        let ocText = try fx.readString(".config/opencode/plugins/orca-pet-stage.js")
        #expect(ocText.hasPrefix("// orca-pet-stage "))
        #expect(ocText.contains("detached: true"))
        #expect(ocText.contains("child.unref()"))
        #expect(ocText.contains("CONNECTION_ID"))

        // Unrelated user hook mentioning "orca-pet-stage" is preserved.
        let claudeText = try fx.readString(".claude/settings.json")
        #expect(claudeText.contains("echo orca-pet-stage user-claude"))

        // DSH bridge directory still absent (never auto-installed).
        #expect(!FileManager.default.fileExists(atPath: fx.homeURL.appendingPathComponent(".dsh/node_modules").path))

        // Uninstall all cleanly and confirm user configs survive identically.
        let batch = installer.uninstallAll()
        #expect(batch.succeeded == true)
        #expect(!FileManager.default.fileExists(atPath: fx.homeURL.appendingPathComponent(".config/opencode/plugins/orca-pet-stage.js").path))

        let claudeAfter = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".claude/settings.json").utf8)) as? [String: Any])
        let claudeOrigObj = try #require(try JSONSerialization.jsonObject(with: Data(origClaude.utf8)) as? [String: Any])
        #expect(NSDictionary(dictionary: claudeAfter).isEqual(to: claudeOrigObj))
        let agAfter = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".gemini/config/hooks.json").utf8)) as? [String: Any])
        let agOrigObj = try #require(try JSONSerialization.jsonObject(with: Data(origAG.utf8)) as? [String: Any])
        #expect(NSDictionary(dictionary: agAfter).isEqual(to: agOrigObj))
    }

    @Test("Antigravity directory alone never reports Gemini CLI as detected")
    func testAntigravityGeminiDetectionSeparation() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()
        try FileManager.default.createDirectory(at: fx.homeURL.appendingPathComponent(".gemini/config"), withIntermediateDirectories: true)

        let installer = fx.makeInstaller()
        #expect(installer.detectStatus(for: .antigravity).detected == true)
        #expect(installer.detectStatus(for: .geminiCLI).detected == false)
    }

    @Test("DSH detects bridge plugin read-only when present")
    func testDSHBridgeDetection() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()
        let pkgDir = fx.homeURL.appendingPathComponent(".dsh/node_modules/@deepseek-ai/dsh-hooks-codex", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)

        let installer = fx.makeInstaller()
        let status = installer.detectStatus(for: .deepseekHarness)
        #expect(status.bridgeDetected == true)
    }

    @Test("Legacy clone path migrates, clone move/delete does not break installed hook, spaces and quotes work")
    func testLegacyMigrationCloneMoveAndSpacesInHome() throws {
        let fx = try TempHomeFixture(homeFolderName: "user 'home' $TEST")
        defer { fx.cleanup() }
        try fx.stageStableBin()

        // Create fake git clone containing old notify-stage.sh and write legacy hook referencing it.
        let fakeClone = fx.rootURL.appendingPathComponent("old-clone/orca-pet-stage/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeClone, withIntermediateDirectories: true)
        let oldScript = fakeClone.appendingPathComponent("notify-stage.sh")
        try Data("#!/usr/bin/env bash\nexit 1\n".utf8).write(to: oldScript)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: oldScript.path)

        let legacyClaude = """
        {
          "hooks": {
            "PreToolUse": [
              {"matcher": "*", "hooks": [{"type": "command", "command": "\(oldScript.path) --claude-hook", "timeout": 5}]}
            ]
          }
        }
        """
        _ = try fx.writeFile(".claude/settings.json", content: legacyClaude, mode: 0o600)

        let installer = fx.makeInstaller()
        let before = installer.detectStatus(for: .claudeCode)
        #expect(before.needsMigration == true)
        #expect(before.connection.state == .error)
        #expect(before.connection.errorCode == "legacy_path_migration_required")

        let plan = try installer.previewInstall(for: .claudeCode)
        #expect(plan.warnings.contains { $0.contains("Migrating") })
        let res = try installer.apply(planId: plan.planId)
        #expect(res.applied == true)

        // Delete the fake git clone completely.
        try FileManager.default.removeItem(at: fx.rootURL.appendingPathComponent("old-clone"))

        // Execute the exact command written into ~/.claude/settings.json via /bin/sh -c.
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(fx.readString(".claude/settings.json").utf8)) as? [String: Any])
        let hooks = try #require(obj["hooks"] as? [String: [[String: Any]]])
        let cmd = try #require(((hooks["PreToolUse"]?.first?["hooks"] as? [[String: Any]])?.first?["command"]) as? String)
        #expect(!cmd.contains("old-clone"))
        #expect(cmd.contains("--connection-id \(plan.expectedConnectionId)"))

        let execResult = try runShell(cmd)
        #expect(execResult.exitCode == 0)
        #expect(execResult.stdout.contains("--claude-hook --connection-id \(plan.expectedConnectionId)"))
    }

    @Test("Idempotency, handshake gating, disconnect generation rotation, and observer notifications")
    func testIdempotencyHandshakeAndGenerationRotation() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        let recorder = EventRecorder()
        let installer = fx.makeInstaller()
        let obsToken = installer.addConnectionObserver { recorder.append($0) }
        defer { installer.removeConnectionObserver(obsToken) }

        // First install -> pending_handshake (never green from files alone).
        let plan1 = try installer.previewInstall(for: .codex)
        let res1 = try installer.apply(planId: plan1.planId)
        let cid1 = try #require(res1.expectedConnectionId)
        #expect(res1.connectionState == .pendingHandshake)
        #expect(installer.isCurrentConnectionId(cid1, for: .codex) == true)

        // Wrong connection_id or timestamp earlier than hookWrittenAtMs must NOT verify handshake.
        let writtenAt = try #require(installer.currentConnection(for: .codex).hookWrittenAtMs)
        #expect(installer.recordVerifiedHandshake(harness: .codex, connectionId: "wrong_id", eventOccurredAtMs: writtenAt + 10) == false)
        #expect(installer.recordVerifiedHandshake(harness: .codex, connectionId: cid1, eventOccurredAtMs: writtenAt - 1) == false)
        #expect(installer.detectStatus(for: .codex).connection.state == .pendingHandshake)

        // Genuine matching event -> connected!
        #expect(installer.recordVerifiedHandshake(harness: .codex, connectionId: cid1, eventOccurredAtMs: writtenAt + 50) == true)
        #expect(installer.currentConnectionSnapshot(for: .codex).isHandshakeVerified == true)
        #expect(installer.detectStatus(for: .codex).connection.state == .connected)

        // Re-preview & re-apply on identical valid config -> idempotent no-op, preserves verified state & cid1!
        let backupsBefore = installer.listBackups(for: .codex).count
        let planIdem = try installer.previewInstall(for: .codex)
        #expect(planIdem.hasFileChanges == false)
        #expect(planIdem.expectedConnectionId == cid1)
        let resIdem = try installer.apply(planId: planIdem.planId)
        #expect(resIdem.applied == false)
        #expect(resIdem.connectionState == .connected)
        #expect(installer.listBackups(for: .codex).count == backupsBefore)

        // Reloading a fresh HookInstaller instance honors persisted verified state only while config intact.
        let reloaded = fx.makeInstaller()
        #expect(reloaded.detectStatus(for: .codex).connection.state == .connected)
        // Removing config on disk forces not_connected even if persisted state existed.
        try FileManager.default.removeItem(at: fx.homeURL.appendingPathComponent(".codex/hooks.json"))
        #expect(reloaded.detectStatus(for: .codex).connection.state == .notConnected)

        // Disconnect even when file is absent still rotates generation and retires cid1.
        let discRes = try installer.disconnect(harness: .codex)
        #expect(discRes.connectionState == .notConnected)
        #expect(installer.isCurrentConnectionId(cid1, for: .codex) == false)
        #expect(installer.recordVerifiedHandshake(harness: .codex, connectionId: cid1, eventOccurredAtMs: writtenAt + 500) == false)

        // Reconnect mints a strictly new connection_id != cid1.
        let plan2 = try installer.previewInstall(for: .codex)
        #expect(plan2.expectedConnectionId != cid1)
        let res2 = try installer.apply(planId: plan2.planId)
        #expect(res2.connectionState == .pendingHandshake)
        #expect(res2.expectedConnectionId == plan2.expectedConnectionId)

        let reasons = recorder.all.map(\.reason)
        #expect(reasons.contains(.installedPendingHandshake))
        #expect(reasons.contains(.handshakeVerified))
        #expect(reasons.contains(.idempotentUnchanged))
        #expect(reasons.contains(.disconnected))
    }

    @Test("Conflicts, duplicate JSON keys, shell chaining, and foreign OpenCode plugins are refused")
    func testConflictRefusals() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()
        let installer = fx.makeInstaller()

        // Duplicate JSON keys rejected.
        _ = try fx.writeFile(".claude/settings.json", content: #"{"hooks": {}, "hooks": {}}"#)
        do {
            _ = try installer.previewInstall(for: .claudeCode)
            Issue.record("Expected duplicateJSONKey error")
        } catch HookInstallerError.duplicateJSONKey {
            // Expected
        }

        // Shell chaining referencing notify-stage.sh rejected.
        _ = try fx.writeFile(".claude/settings.json", content: """
        {"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo hi && /tmp/notify-stage.sh --claude-hook"}]}]}}
        """)
        do {
            _ = try installer.previewInstall(for: .claudeCode)
            Issue.record("Expected configConflict error")
        } catch HookInstallerError.configConflict {
            // Expected
        }

        // Foreign Antigravity block entry rejected.
        _ = try fx.writeFile(".gemini/config/hooks.json", content: """
        {"orca-pet-stage":{"Stop":[{"type":"command","command":"echo not-ours"}]}}
        """)
        do {
            _ = try installer.previewInstall(for: .antigravity)
            Issue.record("Expected configConflict for foreign Antigravity entry")
        } catch HookInstallerError.configConflict {
            // Expected
        }

        // Foreign OpenCode file mentioning marker informally must not be overwritten or deleted.
        let foreignJS = "// my note about orca-pet-stage\nexport const Foo = 1;\n"
        _ = try fx.writeFile(".config/opencode/plugins/orca-pet-stage.js", content: foreignJS, mode: 0o644)
        do {
            _ = try installer.previewInstall(for: .openCode)
            Issue.record("Expected conflict for foreign OpenCode plugin")
        } catch HookInstallerError.configConflict {
            // Expected
        }
        do {
            _ = try installer.previewUninstall(for: .openCode)
            Issue.record("Expected conflict on uninstall for foreign OpenCode plugin")
        } catch HookInstallerError.configConflict {
            // Expected
        }
        #expect(try fx.readString(".config/opencode/plugins/orca-pet-stage.js") == foreignJS)

        // Unsupported harnesses rejected.
        do {
            _ = try installer.previewInstall(for: .orca)
            Issue.record("Expected unsupportedHarness for orca")
        } catch HookInstallerError.unsupportedHarness(.orca) {
            // Expected
        }
        do {
            _ = try installer.previewInstall(for: .external)
            Issue.record("Expected unsupportedHarness for external")
        } catch HookInstallerError.unsupportedHarness(.external) {
            // Expected
        }
    }

    @Test("Symlinks, dangling symlinks, parent symlinks, hardlinks, writable modes, and insecure helpers are rejected")
    func testFilesystemSecurityRejections() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()
        let installer = fx.makeInstaller()

        // Dangling symlink at target.
        let claudeDir = fx.homeURL.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: claudeDir.appendingPathComponent("settings.json"),
            withDestinationURL: fx.rootURL.appendingPathComponent("missing.json")
        )
        do {
            _ = try installer.previewInstall(for: .claudeCode)
            Issue.record("Expected symlinkRejected for dangling symlink")
        } catch HookInstallerError.symlinkRejected {
            // Expected
        }

        // Symlink parent directory.
        let realDir = fx.rootURL.appendingPathComponent("real-codex", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fx.homeURL.appendingPathComponent(".codex"),
            withDestinationURL: realDir
        )
        do {
            _ = try installer.previewInstall(for: .codex)
            Issue.record("Expected symlinkRejected for parent directory symlink")
        } catch HookInstallerError.symlinkRejected {
            // Expected
        }

        // Hardlink at target.
        let dshFile = try fx.writeFile(".dsh/hooks.json", content: "{}\n")
        let otherLink = fx.rootURL.appendingPathComponent("dsh-hardlink.json")
        #expect(link(dshFile.path, otherLink.path) == 0)
        do {
            _ = try installer.previewInstall(for: .deepseekHarness)
            Issue.record("Expected hardlinkRejected")
        } catch HookInstallerError.hardlinkRejected {
            // Expected
        }

        // Group-writable target file.
        _ = try fx.writeFile(".cursor/hooks.json", content: "{}\n", mode: 0o664)
        do {
            _ = try installer.previewInstall(for: .cursor)
            Issue.record("Expected insecurePermissions")
        } catch HookInstallerError.insecurePermissions {
            // Expected
        }

        // Ownership mismatch check.
        let wrongUIDInstaller = fx.makeInstaller(expectedUID: getuid() + 1)
        do {
            _ = try wrongUIDInstaller.previewInstall(for: .geminiCLI)
            Issue.record("Expected ownershipMismatch")
        } catch HookInstallerError.ownershipMismatch {
            // Expected
        }

        // Group-writable helper binary rejected.
        let notifyURL = fx.homeURL.appendingPathComponent(".local/share/orca-pet-stage/bin/notify-stage.sh")
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o775))], ofItemAtPath: notifyURL.path)
        do {
            _ = try installer.previewInstall(for: .geminiCLI)
            Issue.record("Expected helperInsecure")
        } catch HookInstallerError.helperInsecure {
            // Expected
        }
    }

    @Test("TOCTOU swap after preview, plan replay, and expiry are blocked")
    func testTOCTOUReplayAndExpiry() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()
        let installer = fx.makeInstaller(planTTLMs: 5_000)

        _ = try fx.writeFile(".claude/settings.json", content: #"{"env":{"A":"1"}}"# + "\n")
        let plan = try installer.previewInstall(for: .claudeCode)

        // Mutate file after preview.
        _ = try fx.writeFile(".claude/settings.json", content: #"{"env":{"A":"2"}}"# + "\n")
        do {
            _ = try installer.apply(planId: plan.planId)
            Issue.record("Expected concurrentModification")
        } catch HookInstallerError.concurrentModification {
            // Expected
        }
        #expect(try fx.readString(".claude/settings.json").contains("\"A\":\"2\""))

        // Replay consumed planId -> planAlreadyApplied.
        do {
            _ = try installer.apply(planId: plan.planId)
            Issue.record("Expected planAlreadyApplied")
        } catch HookInstallerError.planAlreadyApplied {
            // Expected
        }

        // Expiry check.
        let plan2 = try installer.previewInstall(for: .claudeCode)
        fx.clock.advance(ms: 6_000)
        do {
            _ = try installer.apply(planId: plan2.planId)
            Issue.record("Expected planExpired")
        } catch HookInstallerError.planExpired {
            // Expected
        }
    }

    @Test("Unified diff redacts home paths, Bearer tokens, secret prefixes, and sensitive context keys")
    func testUnifiedDiffRedaction() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        let fakeSk = "sk" + "-redaction-fixture-value-12345"
        let fakeBearer = "Bearer " + "eyJfake" + ".redaction" + ".fixture"
        let fakeGh = "ghp" + "_" + "redactionfixture12345"
        let seeded = """
        {
          "env": {
            "API_KEY": "\(fakeSk)",
            "AUTH_HEADER": "\(fakeBearer)",
            "GH_TOKEN": "\(fakeGh)"
          }
        }
        """
        _ = try fx.writeFile(".claude/settings.json", content: seeded)
        let installer = fx.makeInstaller()
        let plan = try installer.previewInstall(for: .claudeCode)
        let diff = plan.files[0].unifiedDiff
        #expect(!diff.isEmpty)
        #expect(!diff.contains(fx.homeURL.path))
        #expect(!diff.contains(fakeSk))
        #expect(!diff.contains("eyJfake.redaction.fixture"))
        #expect(!diff.contains(fakeGh))
        #expect(diff.contains("[REDACTED]"))
    }

    @Test("Private backup integrity, safe restore, and rollback preserving concurrent edits")
    func testBackupRestoreAndSafeRollback() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        let originalClaude = "{\n  \"env\": { \"KEEP\": \"yes\" }\n}\n"
        _ = try fx.writeFile(".claude/settings.json", content: originalClaude, mode: 0o640)

        let installer = fx.makeInstaller()
        let plan = try installer.previewInstall(for: .claudeCode)
        _ = try installer.apply(planId: plan.planId)

        let backups = installer.listBackups(for: .claudeCode)
        #expect(backups.count == 1)
        let bak = backups[0]
        #expect(bak.originalMode == 0o640)

        // Backup file must be private 0600 and hold exact raw original bytes.
        let bakRel = ".local/share/orca-pet-stage/backups/hooks/claude-code/\(bak.backupId).bak"
        #expect(try fx.mode(of: bakRel) == 0o600)
        #expect(try fx.readString(bakRel) == originalClaude)

        // Restore cleanly when post-apply content matches.
        let restored = try installer.restoreBackup(backupId: bak.backupId)
        #expect(restored.applied == true)
        #expect(try fx.readString(".claude/settings.json") == originalClaude)
        #expect(try fx.mode(of: ".claude/settings.json") == 0o640)

        // Post-commit fault rollback MUST restore untouched file.
        let faultRollback = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
            afterAtomicReplaceBeforeFinalize: { h in
                if h == .codex { throw HookInstallerError.ioFailure(operation: "injected", errnoCode: EIO) }
            }
        ))
        let origCodex = "{\n  \"hooks\": {}\n}\n"
        _ = try fx.writeFile(".codex/hooks.json", content: origCodex, mode: 0o600)
        let codexPlan = try faultRollback.previewInstall(for: .codex)
        do {
            _ = try faultRollback.apply(planId: codexPlan.planId)
            Issue.record("Expected injected fault")
        } catch HookInstallerError.ioFailure {
            // Expected
        }
        #expect(try fx.readString(".codex/hooks.json") == origCodex)

        // Post-commit fault where someone ELSE edited the file before rollback MUST NOT overwrite their edit!
        let concurrentEdit = "{\"user_edited\": true}\n"
        let codexURL = fx.homeURL.appendingPathComponent(".codex/hooks.json")
        let faultSkip = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
            afterAtomicReplaceBeforeFinalize: { h in
                if h == .codex { throw HookInstallerError.ioFailure(operation: "injected", errnoCode: EIO) }
            },
            beforeRollbackVerify: { h in
                if h == .codex {
                    try Data(concurrentEdit.utf8).write(to: codexURL, options: .atomic)
                }
            }
        ))
        let codexPlan2 = try faultSkip.previewInstall(for: .codex)
        do {
            _ = try faultSkip.apply(planId: codexPlan2.planId)
            Issue.record("Expected rollbackFailed skipping concurrent change")
        } catch HookInstallerError.rollbackFailed(let detail) {
            #expect(detail.contains(".codex/hooks.json"))
        }
        #expect(try fx.readString(".codex/hooks.json") == concurrentEdit)

        // Multi-harness uninstallAll partial failure rolls back claude while leaving concurrently edited codex intact.
        let pClaude = try installer.previewInstall(for: .claudeCode)
        _ = try installer.apply(planId: pClaude.planId)
        let claudeInstalled = try fx.readString(".claude/settings.json")
        _ = try fx.writeFile(".dsh/hooks.json", content: "{broken json")

        let batch = installer.uninstallAll()
        #expect(!batch.succeeded)
        #expect(batch.rolledBackHarnesses.contains(.claudeCode))
        #expect(try fx.readString(".claude/settings.json") == claudeInstalled)
    }

    @Test("Restoring a backup refuses to clobber later user edits or tampered backups")
    func testRestoreSafetyGuards() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        _ = try fx.writeFile(".claude/settings.json", content: "{\"v\":1}\n")
        let installer = fx.makeInstaller()
        let plan = try installer.previewInstall(for: .claudeCode)
        _ = try installer.apply(planId: plan.planId)
        let bak = try #require(installer.listBackups(for: .claudeCode).first)

        // Tamper target -> restore refused.
        _ = try fx.writeFile(".claude/settings.json", content: "{\"user_edit\":true}\n")
        do {
            _ = try installer.restoreBackup(backupId: bak.backupId)
            Issue.record("Expected concurrentModification")
        } catch HookInstallerError.concurrentModification {
            // Expected
        }

        // Tamper backup bytes -> backupIntegrityFailure.
        let bakURL = fx.homeURL.appendingPathComponent(".local/share/orca-pet-stage/backups/hooks/claude-code/\(bak.backupId).bak")
        try Data("tampered\n".utf8).write(to: bakURL)
        do {
            _ = try installer.restoreBackup(backupId: bak.backupId)
            Issue.record("Expected backupIntegrityFailure")
        } catch HookInstallerError.backupIntegrityFailure {
            // Expected
        }
    }

    @Test("Repro: uninstallAll rolls back current failing Codex item as well as prior Claude item")
    func testUninstallAllRollsBackCurrentItemCodex() throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        let setup = fx.makeInstaller()
        let recorder = EventRecorder()
        let pClaude = try setup.previewInstall(for: .claudeCode)
        _ = try setup.apply(planId: pClaude.planId)
        let pCodex = try setup.previewInstall(for: .codex)
        _ = try setup.apply(planId: pCodex.planId)

        let claudeBefore = try fx.readString(".claude/settings.json")
        let codexBefore = try fx.readString(".codex/hooks.json")

        let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
            afterAtomicReplaceBeforeFinalize: { h in
                if h == .codex {
                    throw HookInstallerError.ioFailure(operation: "injected_eio", errnoCode: EIO)
                }
            }
        ))
        let obs = faulty.addConnectionObserver { recorder.append($0) }
        defer { faulty.removeConnectionObserver(obs) }

        let batch = faulty.uninstallAll()
        #expect(!batch.succeeded)
        #expect(batch.rolledBackHarnesses.contains(.claudeCode))
        #expect(batch.rolledBackHarnesses.contains(.codex))
        #expect(batch.rollbackFailedPaths.isEmpty)
        #expect(batch.rollbackSkippedConcurrentChanges.isEmpty)
        #expect(try fx.readString(".claude/settings.json") == claudeBefore)
        #expect(try fx.readString(".codex/hooks.json") == codexBefore)
        #expect(recorder.all.isEmpty)
    }

    @Test("uninstallAll rolls back first, middle, and last (OpenCode unlink) failures in reverse order; single apply removes newly created file on post-write fault")
    func testUninstallAllFirstMiddleLastAndNewFileRollback() throws {
        // Check first, middle, and last harness failures in isolated fixtures.
        for (failingHarness, expectedOrder) in [
            (HarnessID.claudeCode, [HarnessID.claudeCode]),
            (HarnessID.antigravity, [HarnessID.antigravity, .deepseekHarness, .codex, .claudeCode]),
            (HarnessID.openCode, [HarnessID.openCode, .geminiCLI, .cursor, .antigravity, .deepseekHarness, .codex, .claudeCode])
        ] {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()

            let setup = fx.makeInstaller()
            var beforeContents: [HarnessID: String] = [:]
            var beforeModes: [HarnessID: UInt16] = [:]
            var beforeRecords: [HarnessID: HookConnectionRecord] = [:]

            for h in HarnessID.sevenTools {
                let p = try setup.previewInstall(for: h)
                _ = try setup.apply(planId: p.planId)
                let rel = try #require(HookInstaller.relativeConfigPath(for: h))
                beforeContents[h] = try fx.readString(rel)
                beforeModes[h] = try fx.mode(of: rel)
                beforeRecords[h] = setup.currentConnection(for: h)
            }

            let recordedOrder = LockedBox<[HarnessID]>([])
            let recorder = EventRecorder()

            let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                afterAtomicReplaceBeforeFinalize: { h in
                    if h == failingHarness {
                        throw HookInstallerError.ioFailure(operation: "injected_eio", errnoCode: EIO)
                    }
                },
                onRollbackOrder: { h in
                    recordedOrder.withLock { $0.append(h) }
                }
            ))
            let obs = faulty.addConnectionObserver { recorder.append($0) }
            defer { faulty.removeConnectionObserver(obs) }

            let batch = faulty.uninstallAll()
            #expect(!batch.succeeded)
            #expect(batch.results.isEmpty)
            #expect(batch.rollbackSkippedConcurrentChanges.isEmpty)
            #expect(batch.rollbackFailedPaths.isEmpty)
            #expect(recordedOrder.value == expectedOrder)
            #expect(batch.rolledBackHarnesses == expectedOrder)
            #expect(recorder.all.isEmpty)

            for h in HarnessID.sevenTools {
                let rel = try #require(HookInstaller.relativeConfigPath(for: h))
                #expect(try fx.readString(rel) == beforeContents[h])
                #expect(try fx.mode(of: rel) == beforeModes[h])
                #expect(faulty.currentConnection(for: h) == beforeRecords[h])
            }
        }

        // Single-item apply creating a brand new file that fails after replace must unlink it.
        let fxNew = try TempHomeFixture()
        defer { fxNew.cleanup() }
        try fxNew.stageStableBin()
        let recorderNew = EventRecorder()
        let faultyNew = fxNew.makeInstaller(faultHooks: HookInstallerFaultHooks(
            afterAtomicReplaceBeforeFinalize: { h in
                if h == .claudeCode {
                    throw HookInstallerError.ioFailure(operation: "injected_eio", errnoCode: EIO)
                }
            }
        ))
        let obsNew = faultyNew.addConnectionObserver { recorderNew.append($0) }
        defer { faultyNew.removeConnectionObserver(obsNew) }

        let beforeNewRecord = faultyNew.currentConnection(for: .claudeCode)
        let planNew = try faultyNew.previewInstall(for: .claudeCode)
        do {
            _ = try faultyNew.apply(planId: planNew.planId)
            Issue.record("Expected injected EIO")
        } catch HookInstallerError.ioFailure(_, EIO) {
            // Expected
        }
        #expect(!FileManager.default.fileExists(atPath: fxNew.homeURL.appendingPathComponent(".claude/settings.json").path))
        #expect(faultyNew.currentConnection(for: .claudeCode) == beforeNewRecord)
        #expect(recorderNew.all.isEmpty)
    }

    @Test("Rollback skips concurrent edits on current/prior items, handles rollback failures, retains backups, and handles persist failures")
    func testRollbackConcurrentEditsFailuresAndPersistFault() throws {
        // 1) Concurrent edit on current failing item (codex) must NOT be overwritten; claude still rolls back; codex backup retained.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let setup = fx.makeInstaller()
            let pClaude = try setup.previewInstall(for: .claudeCode)
            _ = try setup.apply(planId: pClaude.planId)
            let pCodex = try setup.previewInstall(for: .codex)
            _ = try setup.apply(planId: pCodex.planId)
            let claudeBefore = try fx.readString(".claude/settings.json")
            let codexBefore = try fx.readString(".codex/hooks.json")
            let externalCodex = "{\"external_codex\":true}\n"
            let codexURL = fx.homeURL.appendingPathComponent(".codex/hooks.json")

            let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                afterAtomicReplaceBeforeFinalize: { h in
                    if h == .codex { throw HookInstallerError.ioFailure(operation: "eio", errnoCode: EIO) }
                },
                beforeRollbackVerify: { h in
                    if h == .codex { try Data(externalCodex.utf8).write(to: codexURL, options: .atomic) }
                }
            ))
            let batch = faulty.uninstallAll()
            #expect(!batch.succeeded)
            #expect(batch.rolledBackHarnesses == [.claudeCode])
            #expect(batch.rollbackSkippedConcurrentChanges == ["~/.codex/hooks.json"])
            #expect(batch.rollbackFailedPaths.isEmpty)
            #expect(batch.retainedBackupPaths.count == 1)
            #expect(batch.retainedBackupPaths[0].contains("/codex/"))
            #expect(try fx.readString(".claude/settings.json") == claudeBefore)
            #expect(try fx.readString(".codex/hooks.json") == externalCodex)
            // Retained backup still holds original codex bytes at mode 0600.
            let codexBackups = faulty.listBackups(for: .codex)
            let latestBak = try #require(codexBackups.first)
            let bakRel = ".local/share/orca-pet-stage/backups/hooks/codex/\(latestBak.backupId).bak"
            #expect(try fx.mode(of: bakRel) == 0o600)
            #expect(try fx.readString(bakRel) == codexBefore)
        }

        // 2) Concurrent edit on prior item (claude) while current item (codex) fails -> codex rolls back, claude preserved + backup retained.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let setup = fx.makeInstaller()
            let pClaude = try setup.previewInstall(for: .claudeCode)
            _ = try setup.apply(planId: pClaude.planId)
            let pCodex = try setup.previewInstall(for: .codex)
            _ = try setup.apply(planId: pCodex.planId)
            let codexBefore = try fx.readString(".codex/hooks.json")
            let externalClaude = "{\"external_claude\":true}\n"
            let claudeURL = fx.homeURL.appendingPathComponent(".claude/settings.json")

            let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                afterAtomicReplaceBeforeFinalize: { h in
                    if h == .codex { throw HookInstallerError.ioFailure(operation: "eio", errnoCode: EIO) }
                },
                beforeRollbackVerify: { h in
                    if h == .claudeCode { try Data(externalClaude.utf8).write(to: claudeURL, options: .atomic) }
                }
            ))
            let batch = faulty.uninstallAll()
            #expect(!batch.succeeded)
            #expect(batch.rolledBackHarnesses == [.codex])
            #expect(batch.rollbackSkippedConcurrentChanges == ["~/.claude/settings.json"])
            #expect(batch.retainedBackupPaths.count == 1)
            #expect(batch.retainedBackupPaths[0].contains("/claude-code/"))
            #expect(try fx.readString(".codex/hooks.json") == codexBefore)
            #expect(try fx.readString(".claude/settings.json") == externalClaude)
        }

        // 3) Rollback's own failure (fault during codex rollback) reported in rollbackFailedPaths with backup retained; claude still rolls back.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let setup = fx.makeInstaller()
            let pClaude = try setup.previewInstall(for: .claudeCode)
            _ = try setup.apply(planId: pClaude.planId)
            let pCodex = try setup.previewInstall(for: .codex)
            _ = try setup.apply(planId: pCodex.planId)
            let claudeBefore = try fx.readString(".claude/settings.json")

            let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                afterAtomicReplaceBeforeFinalize: { h in
                    if h == .codex { throw HookInstallerError.ioFailure(operation: "eio", errnoCode: EIO) }
                },
                beforeRollbackVerify: { h in
                    if h == .codex { throw HookInstallerError.ioFailure(operation: "rollback_perm", errnoCode: EACCES) }
                }
            ))
            let batch = faulty.uninstallAll()
            #expect(!batch.succeeded)
            #expect(batch.rolledBackHarnesses == [.claudeCode])
            #expect(batch.rollbackFailedPaths == ["~/.codex/hooks.json"])
            #expect(batch.retainedBackupPaths.count == 1)
            #expect(batch.errorMessage?.contains("rollback failed") == true)
            #expect(batch.errorMessage?.contains("retained recoverable backup") == true)
            #expect(try fx.readString(".claude/settings.json") == claudeBefore)
        }

        // 4) State persistence failure triggers config rollback and leaves in-memory record unchanged.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let origClaude = "{\n  \"env\": {\"A\": \"1\"}\n}\n"
            _ = try fx.writeFile(".claude/settings.json", content: origClaude, mode: 0o640)
            let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                beforePersistConnectionState: { h in
                    if h == .claudeCode { throw HookInstallerError.ioFailure(operation: "persist_eio", errnoCode: EIO) }
                }
            ))
            let recBefore = faulty.currentConnection(for: .claudeCode)
            let plan = try faulty.previewInstall(for: .claudeCode)
            do {
                _ = try faulty.apply(planId: plan.planId)
                Issue.record("Expected persist_eio")
            } catch HookInstallerError.ioFailure("persist_eio", EIO) {
                // Expected
            }
            #expect(try fx.readString(".claude/settings.json") == origClaude)
            #expect(try fx.mode(of: ".claude/settings.json") == 0o640)
            #expect(faulty.currentConnection(for: .claudeCode) == recBefore)
        }
    }

    @Test("flock retries EINTR, refuses non-EINTR errors without unlocking or writing, and handles rollback lock failures")
    func testFlockEINTRRetryAndFailureRefusal() throws {
        // 1) Two EINTRs followed by success must retry and succeed with matching LOCK_UN.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            _ = try fx.writeFile(".claude/settings.json", content: "{}\n")

            let counts = LockedBox((ex: 0, un: 0))
            let installer = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                flockOverride: { fd, op in
                    if op == LOCK_EX {
                        let attempt = counts.withLock { c -> Int in
                            c.ex += 1
                            return c.ex
                        }
                        if attempt <= 2 {
                            return (-1, EINTR)
                        }
                    } else if op == LOCK_UN {
                        counts.withLock { $0.un += 1 }
                    }
                    let rc = flock(fd, op)
                    return (rc, rc == 0 ? 0 : errno)
                }
            ))
            let plan = try installer.previewInstall(for: .claudeCode)
            let res = try installer.apply(planId: plan.planId)
            #expect(res.applied == true)
            #expect(counts.value.ex >= 3)
            #expect(counts.value.un >= 1)
        }

        // 2) Non-EINTR errors (EWOULDBLOCK, EIO, EBADF) refuse write without modifying file or calling LOCK_UN.
        for simErr in [EWOULDBLOCK, EIO, EBADF] {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let orig = "{\"untouched\":true}\n"
            _ = try fx.writeFile(".claude/settings.json", content: orig)

            let unCalls = LockedBox(0)
            let installer = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                flockOverride: { _, op in
                    if op == LOCK_EX {
                        return (-1, simErr)
                    }
                    unCalls.withLock { $0 += 1 }
                    return (0, 0)
                }
            ))
            let plan = try installer.previewInstall(for: .claudeCode)
            do {
                _ = try installer.apply(planId: plan.planId)
                Issue.record("Expected flock_ex failure for errno \(simErr)")
            } catch HookInstallerError.ioFailure("flock_ex", let code) {
                #expect(code == simErr)
            }
            #expect(unCalls.value == 0)
            #expect(try fx.readString(".claude/settings.json") == orig)
        }

        // 3) Lock failure during rollback preserves backup and throws rollbackFailed without unlocked mutation.
        do {
            let fx = try TempHomeFixture()
            defer { fx.cleanup() }
            try fx.stageStableBin()
            let orig = "{\"keep\":1}\n"
            _ = try fx.writeFile(".claude/settings.json", content: orig)

            let failFlock = LockedBox(false)
            let installer = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
                afterAtomicReplaceBeforeFinalize: { _ in
                    failFlock.withLock { $0 = true }
                    throw HookInstallerError.ioFailure(operation: "post_write", errnoCode: EIO)
                },
                flockOverride: { fd, op in
                    if failFlock.value && op == LOCK_EX {
                        return (-1, EIO)
                    }
                    let rc = flock(fd, op)
                    return (rc, rc == 0 ? 0 : errno)
                }
            ))
            let plan = try installer.previewInstall(for: .claudeCode)
            do {
                _ = try installer.apply(planId: plan.planId)
                Issue.record("Expected rollbackFailed on rollback lock failure")
            } catch HookInstallerError.rollbackFailed(let detail) {
                #expect(detail.contains("retained recoverable backup"))
            }
            let baks = installer.listBackups(for: .claudeCode)
            #expect(!baks.isEmpty)
        }
    }

    @Test("Stress regression: repeated rollback rounds and concurrent status reads never deadlock or corrupt configs")
    func testStressRollbackAndConcurrentReads() async throws {
        let fx = try TempHomeFixture()
        defer { fx.cleanup() }
        try fx.stageStableBin()

        let setup = fx.makeInstaller()
        var originals: [HarnessID: String] = [:]
        var modes: [HarnessID: UInt16] = [:]
        for h in HarnessID.sevenTools {
            let p = try setup.previewInstall(for: h)
            _ = try setup.apply(planId: p.planId)
            let rel = try #require(HookInstaller.relativeConfigPath(for: h))
            originals[h] = try fx.readString(rel)
            modes[h] = try fx.mode(of: rel)
        }

        let faulty = fx.makeInstaller(faultHooks: HookInstallerFaultHooks(
            afterAtomicReplaceBeforeFinalize: { h in
                if h == .codex || h == .openCode {
                    throw HookInstallerError.ioFailure(operation: "stress_eio", errnoCode: EIO)
                }
            }
        ))

        let readerTask = Task.detached {
            for _ in 0..<25 {
                let statuses = faulty.detectAllStatuses()
                #expect(statuses.count == HarnessID.sevenTools.count)
                _ = faulty.allConnectionSnapshots()
            }
        }

        for _ in 0..<20 {
            let batch = faulty.uninstallAll()
            #expect(!batch.succeeded)
            #expect(batch.rollbackFailedPaths.isEmpty)
            #expect(batch.rollbackSkippedConcurrentChanges.isEmpty)
            #expect(batch.rolledBackHarnesses == [.codex, .claudeCode])
        }

        await readerTask.value
        for h in HarnessID.sevenTools {
            let rel = try #require(HookInstaller.relativeConfigPath(for: h))
            #expect(try fx.readString(rel) == originals[h])
            #expect(try fx.mode(of: rel) == modes[h])
        }
    }
}
