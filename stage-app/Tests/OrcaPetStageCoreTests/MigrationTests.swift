import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Schema v2 Config & State Migration, Security, Concurrency, and Watcher Tests")
struct MigrationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-stage-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func writeRaw(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        try data.write(to: url)
        #expect(chmod(url.path, mode) == 0)
    }

    private func fileMode(_ url: URL) throws -> UInt16 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt16(st.st_mode & 0o777)
    }

    private func fileInode(_ url: URL) throws -> UInt64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt64(st.st_ino)
    }

    private func createOrcaBot(in botsDir: URL, slug: String, name: String) throws {
        let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "name": name])
        try data.write(to: dir.appendingPathComponent("bot.json"))
    }

    @Test("v1 -> v2 migrates hostMode/enabled/showDiscoveredBots/command while preserving skins, custom hosts, pins, and unknown keys")
    func testV1ToV2MigrationMappingAndPreservation() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let botsDir = tmp.appendingPathComponent("orca-bots", isDirectory: true)
        try createOrcaBot(in: botsDir, slug: "alpha", name: "Alpha")
        try createOrcaBot(in: botsDir, slug: "beta-two", name: "Beta Two")

        let cfgURL = tmp.appendingPathComponent("config.json")
        let spoofedHash = StageConfig.commandFingerprint("/usr/bin/say {text}")
        let rawV1 = """
        {
          "enabled": false,
          "hostMode": "orca",
          "showDiscoveredBots": true,
          "pinnedBots": ["custom-pin"],
          "botPets": {
            "alpha": "pack-alpha",
            "codex": "pack-codex",
            "claude-code": "pack-claude"
          },
          "botColors": {
            "alpha": "#112233"
          },
          "dutyBot": "alpha",
          "customHostApps": ["com.example.editor", "COM.EXAMPLE.EDITOR"],
          "ttsSpeakCommand": "/usr/bin/say {text}",
          "ttsCommandConfirmedHash": "\(spoofedHash)",
          "experimentalFlag": true,
          "retryLimit": 7,
          "ratio": 0.75,
          "emptyNote": null,
          "nestedFuture": {
            "items": [1, "two", false, null]
          }
        }
        """
        let rawV1Data = Data(rawV1.utf8)
        try writeRaw(rawV1Data, to: cfgURL, mode: 0o600)

        let store = ConfigStore(fileURL: cfgURL, orcaBotsDirectory: botsDir)

        // Pure load() must migrate in memory without mutating disk.
        let preview = store.loadResult()
        #expect(preview.error == nil)
        #expect(Data(try Data(contentsOf: cfgURL)) == rawV1Data)
        #expect(store.listBackups().isEmpty)
        #expect(preview.config.displayMode == .follow)
        #expect(preview.config.hostMode == .hosts)
        #expect(preview.config.paused == true)
        #expect(preview.config.pauseUntil == nil)
        #expect(preview.config.enabled == false)
        #expect(preview.config.showDiscoveredBots == false)
        // Legacy showDiscoveredBots adds ONLY known Orca bots (alpha, beta-two), preserving explicit pin.
        #expect(preview.config.pinnedBots == ["alpha", "beta-two", "custom-pin"])
        #expect(preview.config.botPets["codex"] == "pack-codex")
        #expect(preview.config.botPets["claude-code"] == "pack-claude")
        #expect(preview.config.botColors["alpha"] == "#112233")
        #expect(preview.config.dutyBot == "alpha")
        #expect(preview.config.customHostApps == ["com.example.editor"])
        #expect(preview.config.ttsSpeakCommand == "/usr/bin/say {text}")
        #expect(preview.config.ttsCommandPendingConfirmation == true)
        #expect(preview.config.ttsCommandConfirmedHash == nil)
        #expect(preview.config.isTTSCommandConfirmed == false)
        #expect(preview.config.effectiveTTSSpeakCommand(environment: [:]) == nil)
        // Env var override remains available for explicit launch-time configuration.
        #expect(preview.config.effectiveTTSSpeakCommand(environment: ["ORCA_PET_STAGE_TTS_SPEAK_COMMAND": "/usr/bin/say {text}"]) == "/usr/bin/say {text}")

        // Explicit startup migration writes raw backup + v2 file atomically at 0600.
        let mig = store.loadAndMigrateIfNeeded()
        #expect(mig.didMigrate)
        guard case .migrated(let fromV, let toV, let backupURL, let actions) = mig.outcome else {
            Issue.record("Expected migrated outcome, got \(mig.outcome)")
            return
        }
        #expect(fromV == 1)
        #expect(toV == 2)
        #expect(actions.contains("hostMode:orca->displayMode:follow"))
        #expect(actions.contains("enabled:false->paused:true"))
        #expect(actions.contains("showDiscoveredBots:true->pinnedBots:2"))
        #expect(actions.contains("ttsSpeakCommand->pendingConfirmation"))
        #expect(try Data(contentsOf: backupURL) == rawV1Data)
        #expect(try fileMode(backupURL) == 0o600)
        #expect(try fileMode(cfgURL) == 0o600)

        let diskJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL)) as? [String: Any]
        #expect(diskJSON?["schemaVersion"] as? Int == 2)
        #expect(diskJSON?["displayMode"] as? String == "follow")
        #expect(diskJSON?["hostMode"] as? String == "hosts")
        #expect(diskJSON?["paused"] as? Bool == true)
        #expect(diskJSON?["enabled"] as? Bool == false)
        #expect(diskJSON?["showDiscoveredBots"] as? Bool == false)
        #expect(diskJSON?["pinnedBots"] as? [String] == ["alpha", "beta-two", "custom-pin"])
        #expect(diskJSON?["ttsCommandPendingConfirmation"] as? Bool == true)
        #expect(diskJSON?["ttsCommandConfirmedHash"] is NSNull)
        #expect(diskJSON?["experimentalFlag"] as? Bool == true)
        #expect(diskJSON?["retryLimit"] as? Int == 7)
        #expect(diskJSON?["ratio"] as? Double == 0.75)
        #expect(diskJSON?["emptyNote"] is NSNull)

        // Confirm unknown nested types survived losslessly.
        let reloaded = store.loadResult().config
        #expect(reloaded.unknownFields["experimentalFlag"] == .bool(true))
        #expect(reloaded.unknownFields["retryLimit"] == .int(7))
        #expect(reloaded.unknownFields["ratio"] == .double(0.75))
        #expect(reloaded.unknownFields["emptyNote"] == .null)
        #expect(reloaded.unknownFields["nestedFuture"] == .object([
            "items": .array([.int(1), .string("two"), .bool(false), .null])
        ]))

        // Recoverable pause: resuming clears pause and sets enabled=true.
        let resumed = try store.update { cfg in
            cfg = cfg.resumed()
        }
        #expect(resumed.config.paused == false)
        #expect(resumed.config.enabled == true)
        #expect(!resumed.config.isPaused(at: 1000))

        // Confirm legacy TTS command explicitly -> now effectiveTTSSpeakCommand unlocks.
        let confirmed = try store.confirmTTSCommand()
        #expect(confirmed.config.isTTSCommandConfirmed == true)
        #expect(confirmed.config.ttsCommandPendingConfirmation == false)
        #expect(confirmed.config.effectiveTTSSpeakCommand(environment: [:]) == "/usr/bin/say {text}")

        // Changing ttsSpeakCommand invalidates confirmation automatically.
        let changed = try store.update { cfg in
            cfg.ttsSpeakCommand = "/usr/bin/say -v Samantha {text}"
        }
        #expect(changed.config.isTTSCommandConfirmed == false)
        #expect(changed.config.ttsCommandPendingConfirmation == true)
        #expect(changed.config.effectiveTTSSpeakCommand(environment: [:]) == nil)
    }

    @Test("v1 standalone and hosts mappings plus timed pause expiry work as expected")
    func testStandaloneAndHostsMappingAndTimedPause() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let standaloneURL = tmp.appendingPathComponent("standalone.json")
        try writeRaw(Data(#"{"host_mode":"standalone","show_discovered_bots":false}"#.utf8), to: standaloneURL)
        let sStore = ConfigStore(fileURL: standaloneURL, knownOrcaBotIdsProvider: { ["alpha"] })
        let sMig = sStore.loadAndMigrateIfNeeded()
        #expect(sMig.didMigrate)
        #expect(sMig.config.displayMode == .desktop)
        #expect(sMig.config.hostMode == .standalone)
        #expect(sMig.config.pinnedBots.isEmpty)

        let hostsURL = tmp.appendingPathComponent("hosts.json")
        try writeRaw(Data(#"{"hostMode":"hosts","showDiscoveredBots":true}"#.utf8), to: hostsURL)
        let hStore = ConfigStore(fileURL: hostsURL, knownOrcaBotIdsProvider: { [] })
        let hMig = hStore.loadAndMigrateIfNeeded()
        #expect(hMig.didMigrate)
        #expect(hMig.config.displayMode == .follow)
        #expect(hMig.config.hostMode == .hosts)
        #expect(hMig.config.showDiscoveredBots == false)
        #expect(hMig.config.pinnedBots.isEmpty)

        let paused = StageConfig.default.paused(until: 2000.0)
        #expect(paused.isPaused(at: 1999.9) == true)
        #expect(paused.isPaused(at: 2000.0) == false)
        #expect(paused.resumingIfPauseExpired(at: 1999.9) == nil)
        let autoResumed = try #require(paused.resumingIfPauseExpired(at: 2000.0))
        #expect(autoResumed.paused == false)
        #expect(autoResumed.enabled == true)
        #expect(autoResumed.pauseUntil == nil)
    }

    @Test("Migration is idempotent and raw-bytes rollback restores exact v1 bytes")
    func testIdempotencyAndRollback() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfgURL = tmp.appendingPathComponent("config.json")
        let rawV1 = Data("{\n  \"hostMode\" : \"orca\",\n  \"enabled\" : false,\n  \"note\" : \"keep-exact-bytes\"\n}\n".utf8)
        try writeRaw(rawV1, to: cfgURL)

        let store = ConfigStore(fileURL: cfgURL, knownOrcaBotIdsProvider: { ["alpha"] })
        let first = store.loadAndMigrateIfNeeded()
        #expect(first.didMigrate)
        let migratedInode = try fileInode(cfgURL)
        let migratedBytes = try Data(contentsOf: cfgURL)
        let backupsAfterFirst = store.listBackups()
        #expect(backupsAfterFirst.count == 1)

        // Running migration a second time must be a no-op (no rewrite, no extra backup).
        let second = store.loadAndMigrateIfNeeded()
        #expect(second.outcome == .upToDate)
        #expect(try fileInode(cfgURL) == migratedInode)
        #expect(try Data(contentsOf: cfgURL) == migratedBytes)
        #expect(store.listBackups() == backupsAfterFirst)

        // Stale expectation on restoreBackup must fail without overwriting disk.
        let staleRev = try #require(first.revision)
        let afterEdit = try store.update { $0.spriteScale = 1.6 }
        #expect(afterEdit.revision != staleRev)
        do {
            _ = try store.restoreBackup(expectation: .matches(staleRev))
            Issue.record("Expected versionConflict")
        } catch ConfigStoreError.versionConflict {
            // Expected
        }

        // Valid rollback restores byte-for-byte original v1 file at mode 0600.
        let restored = try store.restoreBackup(expectation: .matches(afterEdit.revision))
        #expect(try Data(contentsOf: cfgURL) == rawV1)
        #expect(try fileMode(cfgURL) == 0o600)
        #expect(restored.config.paused == true)
        #expect(restored.config.unknownFields["note"] == .string("keep-exact-bytes"))

        // If a second distinct v1 migration occurs, the original canonical backup is preserved intact.
        let modifiedV1 = Data("{\"hostMode\":\"standalone\",\"note\":\"second-v1\"}\n".utf8)
        try writeRaw(modifiedV1, to: cfgURL)
        let migAgain = store.loadAndMigrateIfNeeded()
        #expect(migAgain.didMigrate)
        let backupsAfterSecond = store.listBackups()
        #expect(backupsAfterSecond.count == 2)
        let canonical = tmp.appendingPathComponent("config.json.v1.bak")
        #expect(try Data(contentsOf: canonical) == rawV1)
    }

    @Test("Concurrent external edits trigger versionConflict and concurrent updates never corrupt config")
    func testCASConflictAndConcurrentUpdates() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfgURL = tmp.appendingPathComponent("config.json")
        let storeA = ConfigStore(fileURL: cfgURL)

        // Expect missing succeeds when absent, fails once created externally.
        let created = try storeA.write(.default, expectation: .missing)
        let rev1 = created.revision
        do {
            _ = try storeA.write(.default, expectation: .missing)
            Issue.record("Expected versionConflict for .missing on existing file")
        } catch ConfigStoreError.versionConflict {
            // Expected
        }

        // External writer updates config between A's read and A's CAS write.
        let storeB = ConfigStore(fileURL: cfgURL)
        _ = try storeB.update(expectation: .matches(rev1)) { cfg in
            cfg.bubbleDurationSec = 11.0
        }

        var staleCfg = created.config
        staleCfg.bubbleDurationSec = 4.0
        do {
            _ = try storeA.write(staleCfg, expectation: .matches(rev1))
            Issue.record("Expected versionConflict on stale revision")
        } catch ConfigStoreError.versionConflict {
            // Expected: external edit must survive untouched.
        }
        var staleTransformRan = false
        do {
            _ = try storeA.update(expectation: .matches(rev1)) { cfg in
                staleTransformRan = true
                cfg.bubbleDurationSec = 5.0
            }
            Issue.record("Expected versionConflict on stale update revision")
        } catch ConfigStoreError.versionConflict {
            // Expected
        }
        #expect(!staleTransformRan)
        #expect(storeA.loadResult().config.bubbleDurationSec == 11.0)

        // Parallel stress updates across four independent ConfigStore instances sharing the same file.
        // With flock held across read -> transform -> atomic rename, every single update(.any) must succeed
        // on the first attempt with zero retries and zero lost updates.
        final class FailureRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []

            func append(_ message: String) {
                lock.lock()
                items.append(message)
                lock.unlock()
            }

            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let stores = [storeA, storeB, ConfigStore(fileURL: cfgURL), ConfigStore(fileURL: cfgURL)]
        let configGroup = DispatchGroup()
        let queue = DispatchQueue(label: "test.concurrent.writers", attributes: .concurrent)
        let configFailures = FailureRecorder()
        let configWriterCount = 48
        for idx in 0..<configWriterCount {
            configGroup.enter()
            queue.async {
                defer { configGroup.leave() }
                let targetStore = stores[idx % stores.count]
                do {
                    _ = try targetStore.update { cfg in
                        cfg.pinnedBots = StageConfig.cleanBotIdList(cfg.pinnedBots + ["bot-\(idx)"])
                    }
                } catch {
                    configFailures.append("config idx=\(idx): \(error)")
                }
            }
        }
        configGroup.wait()
        #expect(configFailures.snapshot().isEmpty)
        let finalLoaded = storeA.loadResult()
        #expect(finalLoaded.error == nil)
        #expect(try fileMode(cfgURL) == 0o600)
        let expectedBots = Set((0..<configWriterCount).map { "bot-\($0)" })
        #expect(Set(finalLoaded.config.pinnedBots) == expectedBots)

        // Same lock-scope guarantee on PetStateStore across two independent instances (zero retries).
        let stateURL = tmp.appendingPathComponent("state.json")
        let stateA = PetStateStore(fileURL: stateURL)
        let stateB = PetStateStore(fileURL: stateURL)
        let stateCreated = try stateA.write(.empty, expectation: .missing)
        _ = try stateB.update(expectation: .matches(stateCreated.revision)) { st in
            st.hiddenBots = ["seed"]
        }
        var staleStateTransformRan = false
        do {
            _ = try stateA.update(expectation: .matches(stateCreated.revision)) { st in
                staleStateTransformRan = true
                st.hiddenBots = ["clobber"]
            }
            Issue.record("Expected versionConflict on stale state update revision")
        } catch ConfigStoreError.versionConflict {
            // Expected
        }
        #expect(!staleStateTransformRan)

        let stateGroup = DispatchGroup()
        let stateFailures = FailureRecorder()
        let stateWriterCount = 24
        for idx in 0..<stateWriterCount {
            stateGroup.enter()
            queue.async {
                defer { stateGroup.leave() }
                let targetStore = (idx % 2 == 0) ? stateA : stateB
                do {
                    _ = try targetStore.update { st in
                        st.hiddenBots = Set(st.hiddenBots + ["pet-\(idx)"]).sorted()
                    }
                } catch {
                    stateFailures.append("state idx=\(idx): \(error)")
                }
            }
        }
        stateGroup.wait()
        #expect(stateFailures.snapshot().isEmpty)
        let finalState = stateA.loadResult()
        #expect(finalState.error == nil)
        #expect(try fileMode(stateURL) == 0o600)
        let expectedHidden = Set(["seed"] + (0..<stateWriterCount).map { "pet-\($0)" })
        #expect(Set(finalState.state.hiddenBots) == expectedHidden)
    }

    @Test("Corrupt JSON and future schemaVersion are never overwritten and fall back to last valid config")
    func testCorruptAndFutureVersionProtection() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfgURL = tmp.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: cfgURL)

        var good = StageConfig.default
        good.spriteScale = 1.4
        good.customHostApps = ["com.example.good"]
        _ = try store.write(good)

        let corruptPayloads: [Data] = [
            Data("{truncated".utf8),
            Data("[]".utf8),
            Data([0xFF, 0xFE, 0x00]),
            Data(#"{"schemaVersion":"2"}"#.utf8),
            Data(#"{"schemaVersion":true}"#.utf8),
            Data(#"{"schemaVersion":2.5}"#.utf8),
            Data(#"{"schemaVersion":0}"#.utf8),
            Data(#"{"schemaVersion":2,"schema_version":1}"#.utf8)
        ]

        for payload in corruptPayloads {
            try writeRaw(payload, to: cfgURL)
            let loaded = store.loadResult()
            if case .corrupt = loaded.status {
                // Expected
            } else {
                Issue.record("Expected corrupt status, got \(loaded.status)")
            }
            #expect(loaded.usedLastValidFallback == true)
            #expect(loaded.config.spriteScale == 1.4)
            #expect(loaded.config.customHostApps == ["com.example.good"])
            #expect(try Data(contentsOf: cfgURL) == payload)

            let mig = store.loadAndMigrateIfNeeded()
            if case .refusedCorrupt = mig.outcome {
                // Expected
            } else {
                Issue.record("Expected refusedCorrupt, got \(mig.outcome)")
            }
            store.save(.default)
            #expect(try Data(contentsOf: cfgURL) == payload)
        }

        // Future schema version must never be overwritten even with forceOverwriteCorrupt=true.
        let futurePayload = Data(#"{"schemaVersion":99,"futureSetting":"preserve-me"}"#.utf8)
        try writeRaw(futurePayload, to: cfgURL)
        let futureLoad = store.loadResult()
        if case .futureVersion(let found, let supported, _) = futureLoad.status {
            #expect(found == 99)
            #expect(supported == 2)
        } else {
            Issue.record("Expected futureVersion status, got \(futureLoad.status)")
        }
        #expect(futureLoad.usedLastValidFallback == true)
        #expect(futureLoad.config.spriteScale == 1.4)

        let futureMig = store.loadAndMigrateIfNeeded()
        #expect(futureMig.outcome == .refusedFutureVersion(foundVersion: 99, supportedVersion: 2))
        do {
            _ = try store.write(.default, forceOverwriteCorrupt: true)
            Issue.record("Expected refusedOverwriteFutureVersion")
        } catch ConfigStoreError.refusedOverwriteFutureVersion(let found, let supported) {
            #expect(found == 99)
            #expect(supported == 2)
        }
        store.save(.default)
        #expect(try Data(contentsOf: cfgURL) == futurePayload)
    }

    @Test("Ownership, permissions, symlink, hardlink, and non-regular file checks fail closed")
    func testSecurityChecks() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. File symlink rejected on load and write.
        let realTarget = tmp.appendingPathComponent("real.json")
        let symlinkCfg = tmp.appendingPathComponent("config-link.json")
        try writeRaw(Data(#"{"schemaVersion":2,"spriteScale":1.1}"#.utf8), to: realTarget)
        try FileManager.default.createSymbolicLink(at: symlinkCfg, withDestinationURL: realTarget)
        let symStore = ConfigStore(fileURL: symlinkCfg)
        if case .insecure(let err) = symStore.loadResult().status {
            #expect(err == .symlinkRejected(path: symlinkCfg.path))
        } else {
            Issue.record("Expected symlinkRejected on file symlink load")
        }
        do {
            _ = try symStore.write(.default)
            Issue.record("Expected symlinkRejected on file symlink write")
        } catch ConfigStoreError.symlinkRejected {
            // Expected
        }

        // 2. Parent directory symlink rejected.
        let realDir = tmp.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        let linkDir = tmp.appendingPathComponent("link-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let dirSymStore = ConfigStore(fileURL: linkDir.appendingPathComponent("config.json"))
        if case .insecure(.symlinkRejected) = dirSymStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected symlinkRejected on parent dir symlink")
        }

        // 3. Hardlink (nlink > 1) rejected on load and write.
        let hlA = tmp.appendingPathComponent("hl-a.json")
        let hlB = tmp.appendingPathComponent("hl-b.json")
        try writeRaw(Data(#"{"schemaVersion":2}"#.utf8), to: hlA)
        #expect(link(hlA.path, hlB.path) == 0)
        let hlStore = ConfigStore(fileURL: hlA)
        if case .insecure(.hardlinkRejected) = hlStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected hardlinkRejected on hardlink load")
        }
        do {
            _ = try hlStore.write(.default)
            Issue.record("Expected hardlinkRejected on hardlink write")
        } catch ConfigStoreError.hardlinkRejected {
            // Expected
        }

        // 4. FIFO rejected without blocking.
        let fifoURL = tmp.appendingPathComponent("config.fifo")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        let fifoStore = ConfigStore(fileURL: fifoURL)
        if case .insecure(.notRegularFile) = fifoStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected notRegularFile on FIFO")
        }

        // 5. Group/world-writable file rejected without chmod or overwrite.
        let wwFile = tmp.appendingPathComponent("ww.json")
        let wwBytes = Data(#"{"schemaVersion":2,"spriteScale":1.9}"#.utf8)
        try writeRaw(wwBytes, to: wwFile, mode: 0o666)
        let wwStore = ConfigStore(fileURL: wwFile)
        if case .insecure(.insecurePermissions) = wwStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected insecurePermissions on 0666 file")
        }
        #expect(try fileMode(wwFile) == 0o666)
        #expect(try Data(contentsOf: wwFile) == wwBytes)

        // 6. Group/world-writable parent directory rejected without chmod.
        let wwDir = tmp.appendingPathComponent("ww-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: wwDir, withIntermediateDirectories: true)
        #expect(chmod(wwDir.path, 0o777) == 0)
        let wwDirStore = ConfigStore(fileURL: wwDir.appendingPathComponent("config.json"))
        if case .insecure(.insecurePermissions) = wwDirStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected insecurePermissions on 0777 dir")
        }
        #expect(try fileMode(wwDir) == 0o777)

        // 7. Wrong owner UID rejected deterministically.
        let ownedDir = tmp.appendingPathComponent("owned-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: ownedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        let ownedCfg = ownedDir.appendingPathComponent("config.json")
        try writeRaw(Data(#"{"schemaVersion":2}"#.utf8), to: ownedCfg, mode: 0o600)
        let mismatchStore = ConfigStore(fileURL: ownedCfg, expectedUID: getuid() + 1)
        if case .insecure(.ownershipMismatch) = mismatchStore.loadResult().status {
            // Expected
        } else {
            Issue.record("Expected ownershipMismatch")
        }

        // 8. Owner-only 0644 file in 0755 dir is hardened to 0600 / 0700 on load & migrate.
        let softDir = tmp.appendingPathComponent("soft-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: softDir, withIntermediateDirectories: true)
        #expect(chmod(softDir.path, 0o755) == 0)
        let softCfg = softDir.appendingPathComponent("config.json")
        try writeRaw(Data(#"{"hostMode":"hosts","spriteScale":1.2}"#.utf8), to: softCfg, mode: 0o644)
        let softStore = ConfigStore(fileURL: softCfg)
        let mig = softStore.loadAndMigrateIfNeeded()
        #expect(mig.didMigrate)
        #expect(mig.permissionsHardened == true)
        #expect(try fileMode(softDir) == 0o700)
        #expect(try fileMode(softCfg) == 0o600)
        #expect(try fileMode(try #require(softStore.listBackups().first)) == 0o600)
    }

    @Test("HTTP POST /config continues rejecting all legacy and new privileged fields")
    func testHTTPPrivilegedKeysRemainBlocked() {
        let res = StageConfigPatch.fromHTTPJSONObject([
            "schemaVersion": 1,
            "schema_version": 1,
            "ttsCommandConfirmedHash": "deadbeef",
            "tts_command_confirmed_hash": "deadbeef",
            "ttsCommandPendingConfirmation": false,
            "tts_command_pending_confirmation": false,
            "ttsSpeakCommand": "/bin/sh -c true",
            "customHostApps": ["com.example.evil"],
            "crosspetBridgeEnabled": true,
            "crosspetStateDir": "/tmp/evil",
            "petsDirs": ["/tmp/evil-pets"],
            "unknownInjectedKey": "drop-me",
            "hostMode": "orca"
        ], allowedPackIds: [])

        #expect(res.hasRejections)
        for key in [
            "schemaVersion", "schema_version",
            "ttsCommandConfirmedHash", "tts_command_confirmed_hash",
            "ttsCommandPendingConfirmation", "tts_command_pending_confirmation",
            "ttsSpeakCommand", "customHostApps",
            "crosspetBridgeEnabled", "crosspetStateDir", "petsDirs"
        ] {
            #expect(res.rejectedFields.contains(key))
        }
        let applied = res.patch.apply(to: .default)
        #expect(applied.hostMode == .orca)
        #expect(applied.displayMode == .follow)
        #expect(applied.ttsSpeakCommand == nil)
        #expect(applied.customHostApps.isEmpty)
        #expect(applied.unknownFields.isEmpty)
    }

    @Test("Parent directory watcher debounces bursts, excludes self-writes, and reports external modify/delete/error/permission")
    func testDirectoryWatcherDebounceAndSelfWriteExclusion() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfgURL = tmp.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: cfgURL)
        _ = try store.write(.default)

        final class EventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ConfigChangeEvent] = []

            func append(_ event: ConfigChangeEvent) {
                lock.lock()
                items.append(event)
                lock.unlock()
            }

            func snapshot() -> [ConfigChangeEvent] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let recorder = EventRecorder()
        let callbackQueue = DispatchQueue(label: "test.watcher.callbacks")

        let watchStart = store.startWatching(debounceInterval: 0.08, queue: callbackQueue) { event in
            recorder.append(event)
        }
        if case .failure(let err) = watchStart {
            Issue.record("Failed to start watcher: \(err)")
            return
        }
        defer { store.stopWatching() }

        func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return predicate()
        }

        // 1. Self-write and unrelated sibling file must NOT trigger callbacks.
        _ = try store.update { $0.spriteScale = 1.25 }
        try writeRaw(Data("sibling".utf8), to: tmp.appendingPathComponent("other.txt"))
        Thread.sleep(forTimeInterval: 0.25)
        #expect(recorder.snapshot().isEmpty)

        // 2. Rapid burst of external atomic writes debounces into the final value.
        for scale in [1.1, 1.2, 1.3, 1.5, 1.75] {
            let tmpWrite = tmp.appendingPathComponent("ext-\(UUID().uuidString).tmp")
            let data = Data("{\"schemaVersion\":2,\"spriteScale\":\(scale)}".utf8)
            try writeRaw(data, to: tmpWrite, mode: 0o600)
            _ = rename(tmpWrite.path, cfgURL.path)
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(waitUntil {
            recorder.snapshot().contains { $0.reason == .externalModify && $0.loadResult.config.spriteScale == 1.75 }
        })
        #expect(recorder.snapshot().count <= 2)

        // 3. External corrupt edit emits .externalError and preserves lastValidConfig (1.75).
        let corruptTmp = tmp.appendingPathComponent("corrupt.tmp")
        try writeRaw(Data("{oops".utf8), to: corruptTmp, mode: 0o600)
        _ = rename(corruptTmp.path, cfgURL.path)
        #expect(waitUntil {
            recorder.snapshot().contains { $0.reason == .externalError && $0.loadResult.config.spriteScale == 1.75 }
        })

        // 4. External insecure chmod emits .externalPermissionChange.
        #expect(chmod(cfgURL.path, 0o666) == 0)
        #expect(waitUntil {
            recorder.snapshot().contains { $0.reason == .externalPermissionChange }
        })

        // 5. External delete emits .externalDelete while preserving lastValidConfig.
        try FileManager.default.removeItem(at: cfgURL)
        #expect(waitUntil {
            recorder.snapshot().contains { $0.reason == .externalDelete && $0.loadResult.config.spriteScale == 1.75 }
        })

        // 6. Writing back original valid value externally still emits (no stale self-write blindfold).
        let restoreExtTmp = tmp.appendingPathComponent("ext-back.tmp")
        try writeRaw(Data("{\"schemaVersion\":2,\"spriteScale\":1.25}".utf8), to: restoreExtTmp, mode: 0o600)
        _ = rename(restoreExtTmp.path, cfgURL.path)
        #expect(waitUntil {
            recorder.snapshot().contains { $0.reason == .externalModify && $0.loadResult.config.spriteScale == 1.25 }
        })

        store.stopWatching()
        #expect(!store.isWatching)
    }

    @Test("PetStateStore preserves placements, hiddenBots, peekEdges, and unknown keys across v1->v2 migration, rollback, and errors")
    func testPetStateStoreMigrationAndSafety() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateURL = tmp.appendingPathComponent("state.json")
        let rawV1 = """
        {
          "hiddenBots": ["beta"],
          "peekEdges": {
            "alpha": "right"
          },
          "placements": {
            "alpha": {
              "anchorX": 1200,
              "anchorY": 240,
              "roamRadius": 80,
              "relativeEdge": "right",
              "relativeOffsetX": 160,
              "relativeOffsetY": 120,
              "isRelativeToOrca": true,
              "customPlacementMeta": "keep-me"
            }
          },
          "pinnedBots": ["legacy-state-pin"],
          "futureStateObj": { "flag": true, "count": 3 }
        }
        """
        let rawV1Data = Data(rawV1.utf8)
        try writeRaw(rawV1Data, to: stateURL, mode: 0o644)

        let store = PetStateStore(fileURL: stateURL)
        let mig = store.loadAndMigrateIfNeeded()
        #expect(mig.permissionsHardened == true)
        guard case .migrated(let fromV, let toV, let backupURL, _) = mig.outcome else {
            Issue.record("Expected state migrated outcome, got \(mig.outcome)")
            return
        }
        #expect(fromV == 1)
        #expect(toV == 2)
        #expect(try Data(contentsOf: backupURL) == rawV1Data)
        #expect(try fileMode(backupURL) == 0o600)
        #expect(try fileMode(stateURL) == 0o600)

        #expect(mig.state.hiddenBots == ["beta"])
        #expect(mig.state.peekEdges["alpha"] == .right)
        #expect(mig.state.placements["alpha"]?.isRelativeToOrca == true)
        #expect(mig.state.placements["alpha"]?.unknownFields["customPlacementMeta"] == .string("keep-me"))
        #expect(mig.state.unknownFields["pinnedBots"] == .array([.string("legacy-state-pin")]))
        #expect(mig.state.unknownFields["futureStateObj"] == .object(["flag": .bool(true), "count": .int(3)]))

        // Second migration is idempotent.
        #expect(store.loadAndMigrateIfNeeded().outcome == .upToDate)

        // Legacy save() with a fresh PersistedStageState preserves unknown top-level keys from disk.
        let fresh = PersistedStageState(
            placements: mig.state.placements,
            hiddenBots: ["beta", "gamma"],
            peekEdges: mig.state.peekEdges
        )
        store.save(fresh)
        let reloaded = store.loadResult().state
        #expect(reloaded.hiddenBots == ["beta", "gamma"])
        #expect(reloaded.unknownFields["pinnedBots"] == .array([.string("legacy-state-pin")]))
        #expect(reloaded.unknownFields["futureStateObj"] == .object(["flag": .bool(true), "count": .int(3)]))

        // Future version state.json must never be overwritten.
        let futureState = Data(#"{"schemaVersion":5,"hiddenBots":["x"]}"#.utf8)
        try writeRaw(futureState, to: stateURL)
        let fLoad = store.loadResult()
        if case .futureVersion(let found, _, _) = fLoad.status {
            #expect(found == 5)
        } else {
            Issue.record("Expected futureVersion on state.json, got \(fLoad.status)")
        }
        #expect(fLoad.state.hiddenBots == ["beta", "gamma"])
        store.save(.empty)
        #expect(try Data(contentsOf: stateURL) == futureState)

        // Rollback restores exact v1 bytes.
        _ = try store.restoreBackup(from: backupURL)
        #expect(try Data(contentsOf: stateURL) == rawV1Data)
        #expect(try fileMode(stateURL) == 0o600)
    }

    @Test("PersistedEntityKey reversibly preserves orca:<slug>, rejects invalid/path keys, and isolates orca-foo and harness IDs")
    func testOrcaNamespaceKeyReversibilityAndSecurity() {
        // Valid namespaced and flat keys stay bijective and distinct.
        let cases: [(raw: String, expected: PersistedEntityKey, storage: String)] = [
            ("orca:foo", .orcaBot(slug: "foo"), "orca:foo"),
            ("  ORCA:Pilot_1  ", .orcaBot(slug: "pilot_1"), "orca:pilot_1"),
            ("orca:codex", .orcaBot(slug: "codex"), "orca:codex"),
            ("orca:orca-foo", .orcaBot(slug: "orca-foo"), "orca:orca-foo"),
            ("orca-foo", .flat(id: "orca-foo"), "orca-foo"),
            ("codex", .flat(id: "codex"), "codex"),
            ("alpha", .flat(id: "alpha"), "alpha"),
            ("My Bot", .flat(id: "my-bot"), "my-bot")
        ]
        for item in cases {
            let parsed = PersistedEntityKey(raw: item.raw)
            #expect(parsed == item.expected)
            #expect(parsed?.storageKey == item.storage)
            #expect(PersistedEntityKey(raw: item.storage) == item.expected)
        }
        #expect(PersistedEntityKey.normalize("orca:foo") != PersistedEntityKey.normalize("orca-foo"))
        #expect(PersistedEntityKey.normalize("orca:codex") != PersistedEntityKey.normalize("codex"))

        // Invalid, nested-colon, unknown-namespace, reserved-empty, control-char, and path-like keys are rejected.
        let rejected = [
            "", "   ", "orca:", "orca:   ", "orca:none", "orca:null", "orca:undefined", "orca:__none__",
            "orca:a:b", "orca:../secret", "orca:a/b", "orca:a\\b", "orca:a.b", "orca:a b",
            "orca:-foo", "orca:foo-", "orca:foo\0bar",
            "codex:session-1", "foo:bar", "file:///etc/passwd", "C:\\temp\\x",
            "/etc/passwd", "a/b", "a\\b", "foo..bar", "foo\0bar"
        ]
        for raw in rejected {
            #expect(PersistedEntityKey(raw: raw) == nil)
        }

        // HTTP POST /config allows valid orca:<slug> and flat keys while rejecting invalid/path-like botPets keys.
        let httpRes = StageConfigPatch.fromHTTPJSONObject([
            "botPets": [
                "orca:foo": "pack-a",
                "orca-foo": "pack-b",
                "orca:../evil": "pack-a",
                "foo:bar": "pack-a",
                "/tmp/evil": "pack-a"
            ]
        ], allowedPackIds: ["pack-a", "pack-b"])
        #expect(httpRes.hasRejections)
        #expect(httpRes.rejectedFields.contains("botPets.orca:../evil"))
        #expect(httpRes.rejectedFields.contains("botPets.foo:bar"))
        #expect(httpRes.rejectedFields.contains("botPets./tmp/evil"))
        let applied = httpRes.patch.apply(to: .default)
        #expect(applied.botPets["orca:foo"] == "pack-a")
        #expect(applied.botPets["orca-foo"] == "pack-b")
        #expect(applied.botPets.count == 2)
    }

    @Test("ConfigStore and PetStateStore preserve orca:<slug> across write, restart, reload, migration, and stand-ins without collisions")
    func testOrcaNamespacePersistenceIsolationAcrossRestartAndMigration() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. ConfigStore write -> fresh instance restart -> reload preserves skins, colors, phrases, dutyBot, pins, and proxyBots.
        let cfgURL = tmp.appendingPathComponent("config.json")
        let writer = ConfigStore(fileURL: cfgURL)
        var initial = StageConfig.default
        initial.dutyBot = "orca:foo"
        initial.botPets = [
            "orca:foo": "pack-orca-foo",
            "orca-foo": "pack-flat-foo",
            "orca:codex": "pack-orca-codex",
            "codex": "pack-harness-codex",
            "orca:../bad": "pack-drop",
            "other:ns": "pack-drop"
        ]
        initial.botColors = [
            "orca:foo": "#112233",
            "orca-foo": "#445566",
            "orca:codex": "#778899",
            "codex": "#AABBCC"
        ]
        initial.botClickPhrases = [
            "orca:foo": ["ns-hi"],
            "orca-foo": ["flat-hi"],
            "orca:codex": ["ns-codex-hi"],
            "codex": ["harness-codex-hi"]
        ]
        initial = initial
            .pinning(botId: "orca:foo", pinned: true)
            .pinning(botId: "orca-foo", pinned: true)
            .pinning(botId: "orca:codex", pinned: true)
            .pinning(botId: "codex", pinned: true)
            .settingProxyBot(for: .claudeCode, to: "orca:foo")
        _ = try writer.write(initial)

        // Simulate restart with a brand-new ConfigStore instance.
        let restartedCfg = ConfigStore(fileURL: cfgURL).loadResult().config
        #expect(restartedCfg.dutyBot == "orca:foo")
        #expect(restartedCfg.botPets == [
            "orca:foo": "pack-orca-foo",
            "orca-foo": "pack-flat-foo",
            "orca:codex": "pack-orca-codex",
            "codex": "pack-harness-codex"
        ])
        #expect(restartedCfg.botColors == [
            "orca:foo": "#112233",
            "orca-foo": "#445566",
            "orca:codex": "#778899",
            "codex": "#AABBCC"
        ])
        #expect(restartedCfg.botClickPhrases == [
            "orca:foo": ["ns-hi"],
            "orca-foo": ["flat-hi"],
            "orca:codex": ["ns-codex-hi"],
            "codex": ["harness-codex-hi"]
        ])
        #expect(restartedCfg.pinnedBots == ["codex", "orca-foo", "orca:codex", "orca:foo"])
        #expect(restartedCfg.proxyBot(for: .claudeCode) == "foo")
        #expect(restartedCfg.selectedHarnessPet(for: .codex) == "pack-harness-codex")
        let botReg = BotRegistry(botsDirectory: tmp.appendingPathComponent("empty-bots"), scanImmediately: false)
        #expect(botReg.profile(for: "orca:foo", config: restartedCfg).petPackId == "pack-orca-foo")
        #expect(botReg.profile(for: "orca-foo", config: restartedCfg).petPackId == "pack-flat-foo")
        #expect(botReg.profile(for: "orca:codex", config: restartedCfg).petPackId == "pack-orca-codex")
        #expect(botReg.profile(for: "codex", config: restartedCfg).petPackId == "pack-harness-codex")

        // Verify PetResolver does not collapse orca:foo into orca-foo when resolving a stand-in.
        let discovery = PetAssetLoader.discoverAll(
            in: [],
            preinstalledDirectory: tmp.appendingPathComponent("empty-pre"),
            allowedPreinstalledOwnerUIDs: [getuid()]
        )
        let resolver = PetResolver(discovery: discovery)
        let proxyRes = resolver.resolveHarness(for: .claudeCode, config: restartedCfg, orcaBotRegistry: botReg)
        #expect(proxyRes.proxyBotId == "foo")
        #expect(proxyRes.isProcedural == true)
        #expect(proxyRes.accentColorHex == "#112233")

        // 2. Patch update and legacy unambiguous flat config do NOT guess ownership.
        let legacyFlatURL = tmp.appendingPathComponent("legacy-flat.json")
        let legacyFlatRaw = Data(#"{"botPets":{"orca-foo":"flat-only"},"pinnedBots":["orca-foo"]}"#.utf8)
        try writeRaw(legacyFlatRaw, to: legacyFlatURL)
        let legacyFlatMig = ConfigStore(fileURL: legacyFlatURL).loadAndMigrateIfNeeded()
        #expect(legacyFlatMig.didMigrate)
        #expect(legacyFlatMig.config.botPets == ["orca-foo": "flat-only"])
        #expect(legacyFlatMig.config.pinnedBots == ["orca-foo"])

        // 3. v1 showDiscoveredBots=true namespaces harness-colliding Orca bots and skips colon-named dirs.
        let botsDir = tmp.appendingPathComponent("orca-bots", isDirectory: true)
        try createOrcaBot(in: botsDir, slug: "alpha", name: "Alpha")
        try createOrcaBot(in: botsDir, slug: "codex", name: "Codex Bot")
        try createOrcaBot(in: botsDir, slug: "bad:dir", name: "Bad Dir")
        let migURL = tmp.appendingPathComponent("mig-config.json")
        let migRaw = Data(#"{"showDiscoveredBots":true,"botPets":{"orca:codex":"ns-codex-skin","codex":"harness-skin","orca:foo":"ns-foo","orca-foo":"flat-foo"}}"#.utf8)
        try writeRaw(migRaw, to: migURL)
        let migStore = ConfigStore(fileURL: migURL, orcaBotsDirectory: botsDir)
        let migRes = migStore.loadAndMigrateIfNeeded()
        #expect(migRes.didMigrate)
        #expect(migRes.config.pinnedBots == ["alpha", "orca:codex"])
        #expect(!migRes.config.pinnedBots.contains("codex"))
        #expect(migRes.config.botPets["orca:codex"] == "ns-codex-skin")
        #expect(migRes.config.botPets["codex"] == "harness-skin")
        #expect(migRes.config.botPets["orca:foo"] == "ns-foo")
        #expect(migRes.config.botPets["orca-foo"] == "flat-foo")

        // 4. PetStateStore write -> restart -> reload -> v1->v2 migration keeps placements, hiddenBots, and peekEdges isolated.
        let stateURL = tmp.appendingPathComponent("state.json")
        let rawStateV1 = """
        {
          "placements": {
            "orca:foo": { "anchorX": 900, "anchorY": 200, "roamRadius": 60 },
            "orca-foo": { "anchorX": 150, "anchorY": 120, "roamRadius": 90 },
            "orca:codex": { "anchorX": 1100, "anchorY": 300, "roamRadius": 70 },
            "codex": { "anchorX": 300, "anchorY": 180, "roamRadius": 80 },
            "orca:../bad": { "anchorX": 1, "anchorY": 1, "roamRadius": 50 },
            "other:ns": { "anchorX": 2, "anchorY": 2, "roamRadius": 50 }
          },
          "hiddenBots": ["orca:foo", "orca-foo", "orca:codex", "codex", "orca:a:b", "foo:bar"],
          "peekEdges": {
            "orca:foo": "right",
            "orca-foo": "left",
            "orca:codex": "right",
            "codex": "left",
            "orca:a/b": "right"
          }
        }
        """
        try writeRaw(Data(rawStateV1.utf8), to: stateURL)

        let stateMig = PetStateStore(fileURL: stateURL).loadAndMigrateIfNeeded()
        guard case .migrated = stateMig.outcome else {
            Issue.record("Expected state v1->v2 migration, got \(stateMig.outcome)")
            return
        }
        #expect(stateMig.state.hiddenBots == ["codex", "orca-foo", "orca:codex", "orca:foo"])

        // Fresh instance simulates full process restart.
        let stateRestart = PetStateStore(fileURL: stateURL).loadResult().state
        #expect(stateRestart.placements["orca:foo"]?.anchorX == 900)
        #expect(stateRestart.placements["orca-foo"]?.anchorX == 150)
        #expect(stateRestart.placements["orca:codex"]?.anchorX == 1100)
        #expect(stateRestart.placements["codex"]?.anchorX == 300)
        #expect(stateRestart.placements.count == 4)
        #expect(stateRestart.hiddenBots == ["codex", "orca-foo", "orca:codex", "orca:foo"])
        #expect(stateRestart.peekEdges == [
            "orca:foo": .right,
            "orca-foo": .left,
            "orca:codex": .right,
            "codex": .left
        ])

        // JSONDecoder round-trip also preserves exact orca:<slug> keys.
        let encodedState = try JSONEncoder().encode(stateRestart)
        let decodedState = try JSONDecoder().decode(PersistedStageState.self, from: encodedState)
        #expect(decodedState == stateRestart)
    }
}
