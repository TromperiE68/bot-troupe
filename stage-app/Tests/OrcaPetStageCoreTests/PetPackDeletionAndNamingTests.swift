import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import OrcaPetStageCore

@Suite("WP2: Pet Pack Deletion, Settings Reducer Flow, Window Deduper & Stage Naming")
struct PetPackDeletionAndNamingTests {

    private func makeIsolatedTempDir(prefix: String = "wp2-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func makeTinyImage() -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixel: [UInt8] = [255, 128, 0, 255]
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }

    private func makeLoadedPack(
        id: String,
        directoryName: String? = nil,
        bundlePath: String,
        isProcedural: Bool = false,
        source: PetAssetSource = .userDirectory,
        displayName: String = "Test Pack"
    ) -> LoadedPetPack {
        let img = makeTinyImage()
        let manifest = PetManifest(
            id: id,
            displayName: displayName,
            spritesheetPath: "spritesheet.png",
            frame: PetFrameSize(width: 1, height: 1),
            animations: ["idle": PetAnimationSpec(row: 0, frames: 1)]
        )
        return LoadedPetPack(
            id: id,
            directoryName: directoryName ?? id,
            bundlePath: bundlePath,
            isProcedural: isProcedural,
            source: source,
            manifest: manifest,
            sheet: img,
            framesByAnimation: [.idle: [img]],
            durationsByAnimation: [.idle: [0.2]]
        )
    }

    private func createPackDir(at url: URL, id: String, withManifest: Bool = true) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        if withManifest {
            let json = #"{"id":"\#(id)","displayName":"\#(id)","spritesheetPath":"sheet.png","frame":{"width":1,"height":1},"animations":{"idle":{"row":0,"frames":1}}}"#
            try Data(json.utf8).write(to: url.appendingPathComponent("pet.json"))
        }
        try Data([1, 2, 3, 4]).write(to: url.appendingPathComponent("sheet.png"))
    }

    private final class FakeTrash {
        let directory: URL
        private(set) var movedURLs: [URL] = []
        private var counter = 0

        init(root: URL) throws {
            directory = root.appendingPathComponent("fake-trash", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }

        func move(_ url: URL) throws -> URL? {
            counter += 1
            let destination = directory.appendingPathComponent("\(counter)-\(url.lastPathComponent)", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: destination)
            movedURLs.append(destination)
            return destination
        }
    }

    private func makeDisplayDecision(
        visible: Bool = true,
        host: String? = "orca",
        hostPID: Int32? = 100,
        frame: CGRect? = CGRect(x: 100, y: 200, width: 1200, height: 800),
        stageFrame: CGRect? = CGRect(x: 100, y: 203, width: 1200, height: 240),
        reason: String = "ok",
        visibleEntityIds: [String] = ["codex"]
    ) -> StageDisplayDecision {
        StageDisplayDecision(
            visible: visible,
            visibleEntityIds: visibleEntityIds,
            entities: [],
            windowDecision: WindowTrackDecision(
                visible: visible,
                orcaFrontmost: host == "orca",
                orcaAppKitFrame: frame,
                stageAppKitFrame: stageFrame,
                reason: reason,
                activeHost: host,
                activeHostName: host?.capitalized,
                activeHostPID: hostPID
            ),
            unrecognizedHostHints: [:],
            reason: reason
        )
    }

    // MARK: - 1) Managed Pack Origin & Safe Deletion

    @Test("Deletes valid managed user pack and rejects outside, external, preinstalled, procedural, nested, missing-manifest, and symlink packs")
    func testManagedPackOriginAndSafeDeletion() throws {
        let root = try makeIsolatedTempDir(prefix: "wp2-pets")
        defer { try? FileManager.default.removeItem(at: root) }

        let managedDir = root.appendingPathComponent("managed-pets", isDirectory: true)
        let externalDir = root.appendingPathComponent("external-pets", isDirectory: true)
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let fakeTrash = try FakeTrash(root: root)

        // 1a. Valid direct child managed pack -> .managedUserImported & deleted cleanly
        let validURL = managedDir.appendingPathComponent("fox.codex-pet", isDirectory: true)
        try createPackDir(at: validURL, id: "fox-pack")
        let validPack = makeLoadedPack(
            id: "fox-pack",
            directoryName: "fox.codex-pet",
            bundlePath: validURL.path,
            source: .userDirectory,
            displayName: "Fox"
        )
        #expect(validPack.originKind(managedPetsDir: managedDir) == .managedUserImported)
        #expect(validPack.isDeletable(managedPetsDir: managedDir) == true)

        let deleted = try PetAssetLoader.deleteManagedUserPack(pack: validPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        #expect(deleted.packId == "fox-pack")
        #expect(deleted.selectionId == "fox-pack")
        #expect(deleted.directoryName == "fox.codex-pet")
        #expect(deleted.matchingPackIds.contains("fox-pack"))
        #expect(deleted.matchingPackIds.contains("fox.codex-pet"))
        #expect(!FileManager.default.fileExists(atPath: validURL.path))
        #expect(deleted.trashedPath != nil)
        #expect(deleted.trashedPath.map { FileManager.default.fileExists(atPath: $0) } == true)
        #expect(fakeTrash.movedURLs.count == 1)

        // 1b. Pack outside managedDir -> .externalReadOnly & rejected untouched
        let outsideURL = externalDir.appendingPathComponent("outside-pack", isDirectory: true)
        try createPackDir(at: outsideURL, id: "outside-pack")
        let outsidePack = makeLoadedPack(
            id: "outside-pack",
            bundlePath: outsideURL.path,
            source: .userDirectory
        )
        #expect(outsidePack.originKind(managedPetsDir: managedDir) == .externalReadOnly)
        #expect(outsidePack.isDeletable(managedPetsDir: managedDir) == false)
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: outsidePack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: outsideURL.path))

        // 1c. Explicit path inside managedDir -> still .externalReadOnly & rejected untouched
        let explicitURL = managedDir.appendingPathComponent("explicit-pack", isDirectory: true)
        try createPackDir(at: explicitURL, id: "explicit-pack")
        let explicitPack = makeLoadedPack(
            id: "explicit-pack",
            bundlePath: explicitURL.path,
            source: .explicitPath
        )
        #expect(explicitPack.originKind(managedPetsDir: managedDir) == .externalReadOnly)
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: explicitPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: explicitURL.path))

        // 1d. Preinstalled / preinstalledModel / procedural -> protected & rejected untouched
        let preURL = managedDir.appendingPathComponent("pre-pack", isDirectory: true)
        try createPackDir(at: preURL, id: "codex")
        let prePack = makeLoadedPack(id: "codex", bundlePath: preURL.path, source: .preinstalled(.codex))
        let modelPack = makeLoadedPack(id: "m1", bundlePath: preURL.path, source: .preinstalledModel(assetId: "m1"))
        let procPack = makeLoadedPack(id: "proc", bundlePath: preURL.path, isProcedural: true, source: .procedural(.codex))
        #expect(prePack.originKind(managedPetsDir: managedDir) == .preinstalled)
        #expect(modelPack.originKind(managedPetsDir: managedDir) == .preinstalledModel)
        #expect(procPack.originKind(managedPetsDir: managedDir) == .procedural)
        #expect(!prePack.isDeletable(managedPetsDir: managedDir))
        #expect(!modelPack.isDeletable(managedPetsDir: managedDir))
        #expect(!procPack.isDeletable(managedPetsDir: managedDir))
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: prePack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: modelPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: procPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: preURL.path))

        // 1e. Symlink inside managedDir pointing to external directory -> rejected & both link and target intact
        let symlinkTarget = externalDir.appendingPathComponent("victim-pack", isDirectory: true)
        try createPackDir(at: symlinkTarget, id: "victim-pack")
        let symlinkURL = managedDir.appendingPathComponent("escaped-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: symlinkTarget)
        let symlinkPack = makeLoadedPack(
            id: "victim-pack",
            directoryName: "escaped-link",
            bundlePath: symlinkURL.path,
            source: .userDirectory
        )
        #expect(symlinkPack.originKind(managedPetsDir: managedDir) == .externalReadOnly)
        #expect(throws: PetPackDeleteError.symlinkRejected(symlinkURL.path)) {
            try PetAssetLoader.deleteManagedUserPack(pack: symlinkPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: symlinkTarget.path))
        #expect(FileManager.default.fileExists(atPath: symlinkTarget.appendingPathComponent("pet.json").path))
        var linkSt = stat()
        #expect(lstat(symlinkURL.path, &linkSt) == 0 && (linkSt.st_mode & S_IFMT) == S_IFLNK)

        // 1f. Nested subdirectory (not direct child) -> rejected untouched
        let nestedURL = managedDir.appendingPathComponent("group/nested-pack", isDirectory: true)
        try createPackDir(at: nestedURL, id: "nested-pack")
        let nestedPack = makeLoadedPack(id: "nested-pack", bundlePath: nestedURL.path, source: .userDirectory)
        #expect(nestedPack.originKind(managedPetsDir: managedDir) == .externalReadOnly)
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.deleteManagedUserPack(pack: nestedPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: nestedURL.path))

        // 1g. Missing pet.json -> rejected untouched
        let noManifestURL = managedDir.appendingPathComponent("no-manifest", isDirectory: true)
        try createPackDir(at: noManifestURL, id: "no-manifest", withManifest: false)
        let noManifestPack = makeLoadedPack(id: "no-manifest", bundlePath: noManifestURL.path, source: .userDirectory)
        #expect(noManifestPack.originKind(managedPetsDir: managedDir) == .externalReadOnly)
        #expect(throws: PetPackDeleteError.missingManifest(noManifestURL.path)) {
            try PetAssetLoader.deleteManagedUserPack(pack: noManifestPack, managedRootURL: managedDir, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: noManifestURL.path))
    }

    // MARK: - 2) ConfigStore Binding Fallback Cleanup

    @Test("clearingPetPackBindings clears only exact confirmed raw keys and preserves lookalike names")
    func testClearingPetPackBindings() {
        let cfg = StageConfig(
            botPets: [
                "codex": "fox-pack",
                "claude-code": "preinstalled:claude-code",
                "orca:alpha": "Fox.codex-pet",
                "orca:beta": "model:m1",
                "orca:gamma": "other-pack",
                "orca:delta": "fox-pack"
            ]
        )

        let result = cfg.clearingPetPackBindings([
            ManagedPetPackBinding(
                rawKey: "codex",
                canonicalEntityId: "codex",
                displayName: "Codex",
                rawValue: "fox-pack"
            ),
            ManagedPetPackBinding(
                rawKey: "orca:alpha",
                canonicalEntityId: "orca:alpha",
                displayName: "Alpha",
                rawValue: "Fox.codex-pet"
            )
        ])
        #expect(result.clearedEntityIds == ["codex", "orca:alpha"])
        #expect(result.config.botPets["codex"] == nil)
        #expect(result.config.botPets["orca:alpha"] == nil)
        #expect(result.config.botPets["claude-code"] == "preinstalled:claude-code")
        #expect(result.config.botPets["orca:beta"] == "model:m1")
        #expect(result.config.botPets["orca:gamma"] == "other-pack")
        // Same raw value under another entity is not globally purged by fuzzy name.
        #expect(result.config.botPets["orca:delta"] == "fox-pack")

        let noop = cfg.clearingPetPackBindings([
            ManagedPetPackBinding(
                rawKey: "codex",
                canonicalEntityId: "codex",
                displayName: "Codex",
                rawValue: "different-pack"
            )
        ])
        #expect(noop.clearedEntityIds.isEmpty)
        #expect(noop.config.botPets == cfg.botPets)
    }

    // MARK: - 3) SettingsReducer Managed Pack Delete Flow

    @Test("SettingsReducer enforces deletable check and transitions cleanly through request, cancel, confirm, and finished")
    func testSettingsReducerDeleteFlow() {
        let deletableRow = ManagedPetPackRow(
            id: "fox-pack",
            selectionId: "fox-pack",
            displayName: "Fox",
            directoryName: "fox.codex-pet",
            bundlePathDisplay: "~/.config/orca-pet-stage/pets/fox.codex-pet",
            originKind: .managedUserImported,
            boundBotNames: ["Alpha"]
        )
        let readOnlyRow = ManagedPetPackRow(
            id: "ext-pack",
            displayName: "External Cat",
            directoryName: "ext-pack",
            bundlePathDisplay: "~/Downloads/ext-pack",
            originKind: .externalReadOnly,
            isDeletable: true // must still be clamped to false by originKind
        )
        let ambiguousRow = ManagedPetPackRow(
            id: "fox-pack",
            displayName: "Ambiguous Fox",
            directoryName: "ambiguous-fox",
            bundlePathDisplay: "~/.config/orca-pet-stage/pets/ambiguous-fox",
            originKind: .managedUserImported,
            hasAmbiguousBindings: true
        )
        #expect(deletableRow.isDeletable == true)
        #expect(readOnlyRow.isDeletable == false)

        var state = SettingsViewState()
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: nil,
                config: StageConfig(languageOverride: .zh),
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_000,
                managedPetPacks: [deletableRow, readOnlyRow, ambiguousRow]
            )
        )
        #expect(state.managedPetPacks.count == 3)
        #expect(state.pendingDeletePack == nil)

        // Read-only pack refused
        SettingsReducer.reduce(state: &state, action: .requestDeletePetPack(stableID: readOnlyRow.stableID))
        #expect(state.pendingDeletePack == nil)
        #expect(state.actionErrorMessage == SettingsStrings.deletePetPackReadOnlyHint(.zh))

        // Ambiguous binding is refused before confirmation.
        SettingsReducer.reduce(state: &state, action: .requestDeletePetPack(stableID: ambiguousRow.stableID))
        #expect(state.pendingDeletePack == nil)
        #expect(state.actionErrorMessage == SettingsStrings.deletePetPackAmbiguousHint(.zh))

        // Deletable pack -> request -> cancel
        SettingsReducer.reduce(state: &state, action: .requestDeletePetPack(stableID: deletableRow.stableID))
        #expect(state.pendingDeletePack == deletableRow)
        #expect(state.actionErrorMessage == nil)

        SettingsReducer.reduce(state: &state, action: .cancelDeletePetPack)
        #expect(state.pendingDeletePack == nil)
        #expect(state.isDeletingPetPack == false)
        #expect(state.managedPetPacks.count == 3)

        // Request -> confirm -> finished (error keeps pack in list)
        SettingsReducer.reduce(state: &state, action: .requestDeletePetPack(stableID: deletableRow.stableID))
        SettingsReducer.reduce(state: &state, action: .confirmDeletePetPack)
        #expect(state.isDeletingPetPack == true)
        #expect(state.pendingDeletePack == deletableRow)

        SettingsReducer.reduce(
            state: &state,
            action: .petPackDeleteFinished(stableID: deletableRow.stableID, clearedEntityIds: [], errorMessage: "Disk busy")
        )
        #expect(state.isDeletingPetPack == false)
        #expect(state.pendingDeletePack == nil)
        #expect(state.actionErrorMessage == "Disk busy")
        #expect(state.managedPetPacks.count == 3)

        // Request -> confirm -> finished (success removes pack row)
        SettingsReducer.reduce(state: &state, action: .requestDeletePetPack(stableID: deletableRow.stableID))
        SettingsReducer.reduce(state: &state, action: .confirmDeletePetPack)
        SettingsReducer.reduce(
            state: &state,
            action: .petPackDeleteFinished(stableID: deletableRow.stableID, clearedEntityIds: ["orca:alpha"], errorMessage: nil)
        )
        #expect(state.isDeletingPetPack == false)
        #expect(state.pendingDeletePack == nil)
        #expect(state.actionErrorMessage == nil)
        #expect(state.managedPetPacks == [readOnlyRow, ambiguousRow])
    }

    // MARK: - 4) DisplayDecisionDeduper & InfoPlistBundleCache

    @Test("DisplayDecisionDeduper suppresses identical/sub-pixel jitter and emits on geometry, host, visibility, or reset")
    func testDisplayDecisionDeduper() {
        var deduper = DisplayDecisionDeduper()
        let baseScreens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let base = makeDisplayDecision()

        #expect(deduper.shouldEmit(decision: base, screenFrames: baseScreens) == true)
        #expect(deduper.shouldEmit(decision: base, screenFrames: baseScreens) == false)

        // Sub-pixel jitter (< 0.5pt) is suppressed
        let jittered = makeDisplayDecision(frame: CGRect(x: 100.2, y: 199.8, width: 1200.1, height: 799.9))
        let jitteredScreens = [CGRect(x: 0.1, y: -0.1, width: 1440.2, height: 899.8)]
        #expect(deduper.shouldEmit(decision: jittered, screenFrames: jitteredScreens) == false)

        // Geometry change emitted
        let moved = makeDisplayDecision(frame: CGRect(x: 112, y: 200, width: 1200, height: 800))
        #expect(deduper.shouldEmit(decision: moved, screenFrames: baseScreens) == true)

        // Host change emitted
        let hostChanged = makeDisplayDecision(host: "codex", hostPID: 200, frame: CGRect(x: 112, y: 200, width: 1200, height: 800))
        #expect(deduper.shouldEmit(decision: hostChanged, screenFrames: baseScreens) == true)

        // Visibility change emitted
        let hidden = makeDisplayDecision(visible: false, host: nil, hostPID: nil, frame: nil, stageFrame: nil, reason: "host_not_frontmost", visibleEntityIds: [])
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens) == true)

        // Reset allows re-emitting the same decision
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens) == false)
        deduper.reset()
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens) == true)

        // Force bypasses deduplication
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, force: true) == true)

        // fullscreenDisplayIDs changes emit even when decision & screenFrames stay identical
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, fullscreenDisplayIDs: [1]) == true)
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, fullscreenDisplayIDs: [1]) == false)
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, fullscreenDisplayIDs: [1, 2]) == true)
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, fullscreenDisplayIDs: [2, 1]) == false)
        #expect(deduper.shouldEmit(decision: hidden, screenFrames: baseScreens, fullscreenDisplayIDs: []) == true)
    }

    @Test("InfoPlistBundleCache hits for matching process identity, caches nil, and invalidates on PID reuse, exec path change, or prune")
    func testInfoPlistBundleCache() {
        var cache = InfoPlistBundleCache()
        var loaderCalls = 0
        let key1 = InfoPlistBundleCacheKey(pid: 123, startedAtMs: 5000, executablePath: "/Applications/Orca.app/Contents/MacOS/Orca")

        let first = cache.bundleId(for: key1) {
            loaderCalls += 1
            return "com.stablyai.orca"
        }
        #expect(first == "com.stablyai.orca")
        #expect(loaderCalls == 1)
        #expect(cache.misses == 1 && cache.hits == 0)

        let second = cache.bundleId(for: key1) {
            loaderCalls += 1
            return "should-not-run"
        }
        #expect(second == "com.stablyai.orca")
        #expect(loaderCalls == 1)
        #expect(cache.hits == 1)

        // PID reuse (startedAtMs changed) invalidates entry
        let reusedKey = InfoPlistBundleCacheKey(pid: 123, startedAtMs: 9999, executablePath: "/Applications/Orca.app/Contents/MacOS/Orca")
        let afterReuse = cache.bundleId(for: reusedKey) {
            loaderCalls += 1
            return "com.example.other"
        }
        #expect(afterReuse == "com.example.other")
        #expect(loaderCalls == 2)

        // Executable path change invalidates entry
        let execKey = InfoPlistBundleCacheKey(pid: 123, startedAtMs: 9999, executablePath: "/Applications/Codex.app/Contents/MacOS/Codex")
        let afterExec = cache.bundleId(for: execKey) {
            loaderCalls += 1
            return "com.openai.codex"
        }
        #expect(afterExec == "com.openai.codex")
        #expect(loaderCalls == 3)

        // Negative cache (nil result) hits without re-running loader
        let badKey = InfoPlistBundleCacheKey(pid: 456, startedAtMs: 1111, executablePath: "/tmp/no-plist")
        #expect(cache.bundleId(for: badKey) { loaderCalls += 1; return nil } == nil)
        #expect(cache.bundleId(for: badKey) { loaderCalls += 1; return "late" } == nil)
        #expect(loaderCalls == 4)

        // Prune removes exited PIDs
        cache.prune(alivePIDs: [456])
        #expect(cache.count == 1)
        #expect(cache.lookup(for: execKey) == .none)
    }

    // MARK: - 5) Unified Stage Naming

    @Test("SettingsStrings.windowTitle and UnifiedMenuModel use Stage / Stage 设置 naming")
    func testUnifiedStageNaming() {
        #expect(SettingsStrings.windowTitle(.zh) == "Stage 设置")
        #expect(SettingsStrings.windowTitle(.en) == "Stage Settings")

        let diag = DiagnosticsSummary(
            port: 19882,
            tokenHealth: .ok,
            uptimeSec: 1.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
        let zhSnap = Snapshot(
            generatedAtMs: 1000,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .zh,
            harnesses: [],
            diagnostics: diag
        )
        let enSnap = Snapshot(
            generatedAtMs: 1000,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .en,
            harnesses: [],
            diagnostics: diag
        )

        let zhSummary = UnifiedMenuModel.buildStatusItemSummary(snapshot: zhSnap)
        let enSummary = UnifiedMenuModel.buildStatusItemSummary(snapshot: enSnap)
        #expect(zhSummary.accessibilityLabel.hasPrefix("Stage："))
        #expect(zhSummary.toolTip.hasPrefix("Stage — "))
        #expect(!zhSummary.accessibilityLabel.contains("AI Pet Stage"))
        #expect(enSummary.accessibilityLabel.hasPrefix("Stage:"))
        #expect(enSummary.toolTip.hasPrefix("Stage — "))
        #expect(!enSummary.accessibilityLabel.contains("AI Pet Stage"))
    }

    // MARK: - 6) v0.6 Dual-Sheet Compatible Loading

    private func writeRowColoredPNG(
        to url: URL,
        frameWidth: Int = 2,
        frameHeight: Int = 2,
        cols: Int = 2,
        rows: Int,
        redBase: UInt8,
        greenBase: UInt8
    ) throws {
        let w = frameWidth * cols
        let h = frameHeight * rows
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for row in 0..<rows {
            let rVal = redBase &+ UInt8(truncatingIfNeeded: row * 7)
            let gVal = greenBase &+ UInt8(truncatingIfNeeded: row * 5)
            for py in (row * frameHeight)..<((row + 1) * frameHeight) {
                for px in 0..<w {
                    let idx = (py * w + px) * 4
                    bytes[idx] = rVal
                    bytes[idx + 1] = gVal
                    bytes[idx + 2] = UInt8(truncatingIfNeeded: (px / frameWidth) * 100)
                    bytes[idx + 3] = 255
                }
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let img = bytes.withUnsafeMutableBytes { raw -> CGImage in
            let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            Issue.record("Failed to create PNG destination")
            return
        }
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func firstPixelRGB(of image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        pixel.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (pixel[0], pixel[1], pixel[2])
    }

    @Test("v0.6 dual-sheet pack loads 19 primary rows plus 12 extra-sheet rows with loop metadata")
    func testDualSheetValidLoadAndLoopFlags() throws {
        let root = try makeIsolatedTempDir(prefix: "wp-dual-ok")
        defer { try? FileManager.default.removeItem(at: root) }

        let packDir = root.appendingPathComponent("dual-pack", isDirectory: true)
        try FileManager.default.createDirectory(
            at: packDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try writeRowColoredPNG(
            to: packDir.appendingPathComponent("spritesheet.png"),
            rows: 19,
            redBase: 10,
            greenBase: 20
        )
        try writeRowColoredPNG(
            to: packDir.appendingPathComponent("spritesheet_extra.png"),
            rows: 12,
            redBase: 140,
            greenBase: 150
        )

        var anims: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout {
            anims[spec.key] = ["row": spec.row, "frames": 2]
        }
        let extraRows: [(key: String, row: Int, loop: Bool?)] = [
            ("walking-right", 0, true),
            ("walking-left", 1, true),
            ("running_cmd", 2, true),
            ("dozing", 3, true),
            ("sleeping", 4, true),
            ("transition_work_in", 5, false),
            ("transition_work_out", 6, false),
            ("transition_sleep_in", 7, false),
            ("transition_wake_up", 8, false),
            ("question", 9, true),
            ("reply", 10, false),
            ("collab", 11, nil)
        ]
        for entry in extraRows {
            var spec: [String: Any] = [
                "row": entry.row,
                "frames": 2,
                "spritesheetPath": "spritesheet_extra.png"
            ]
            if let loop = entry.loop {
                spec["loop"] = loop
            }
            anims[entry.key] = spec
        }

        let manifestObj: [String: Any] = [
            "id": "dual-pack",
            "displayName": "Dual Pack",
            "spritesheetPath": "spritesheet.png",
            "frame": ["width": 2, "height": 2],
            "animations": anims
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [])
        try manifestData.write(to: packDir.appendingPathComponent("pet.json"))

        let pack = try PetAssetLoader.loadPack(bundleURL: packDir)
        #expect(pack.loadWarnings.isEmpty)
        #expect(pack.framesByAnimation.count == 9)
        #expect(pack.extendedFramesByAnimation.count == 22)

        // Verify primary sheet pixel signature for row 0 (idle)
        let idlePx = firstPixelRGB(of: try #require(pack.frame(for: .idle, index: 0)))
        #expect(idlePx.r == 10 && idlePx.g == 20)

        // Verify extra sheet pixel signature & loop flags
        let walkPx = firstPixelRGB(of: try #require(pack.extendedFramesByAnimation["walking_right"]?.first))
        #expect(walkPx.r == 140 && walkPx.g == 150)
        #expect(pack.shouldLoopExtendedAnimation("walking-right") == true)

        let transPx = firstPixelRGB(of: try #require(pack.extendedFramesByAnimation["transition_work_in"]?.first))
        #expect(transPx.r == 140 + 5 * 7 && transPx.g == 150 + 5 * 5)
        #expect(pack.shouldLoopExtendedAnimation("transition_work_in") == false)
        #expect(pack.shouldLoopExtendedAnimation("transition_work_out") == false)
        #expect(pack.shouldLoopExtendedAnimation("transition_sleep_in") == false)
        #expect(pack.shouldLoopExtendedAnimation("transition_wake_up") == false)
        #expect(pack.shouldLoopExtendedAnimation("reply") == false)
        // Omitted loop defaults to true
        #expect(pack.shouldLoopExtendedAnimation("collab") == true)
    }

    @Test("v0.6 dual-sheet rejects traversal, absolute path, and symlink extra sheets without breaking primary pack")
    func testDualSheetRejectsUnsafeExtraSheetsGracefully() throws {
        let root = try makeIsolatedTempDir(prefix: "wp-dual-bad")
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideSheet = root.appendingPathComponent("secret.png")
        try writeRowColoredPNG(to: outsideSheet, rows: 2, redBase: 200, greenBase: 10)

        let packDir = root.appendingPathComponent("bad-extra-pack", isDirectory: true)
        try FileManager.default.createDirectory(
            at: packDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try writeRowColoredPNG(
            to: packDir.appendingPathComponent("spritesheet.png"),
            rows: 19,
            redBase: 15,
            greenBase: 25
        )
        let symlinkExtra = packDir.appendingPathComponent("link_extra.png")
        try FileManager.default.createSymbolicLink(at: symlinkExtra, withDestinationURL: outsideSheet)

        var anims: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout {
            anims[spec.key] = ["row": spec.row, "frames": 2]
        }
        anims["dozing"] = ["row": 0, "frames": 2, "spritesheetPath": "../secret.png"]
        anims["sleeping"] = ["row": 0, "frames": 2, "spritesheetPath": outsideSheet.path]
        anims["walking-right"] = ["row": 0, "frames": 2, "spritesheetPath": "link_extra.png"]
        anims["walking-left"] = ["row": 0, "frames": 2, "spritesheetPath": "missing_extra.png"]

        let manifestObj: [String: Any] = [
            "id": "bad-extra-pack",
            "displayName": "Bad Extra Pack",
            "spritesheetPath": "spritesheet.png",
            "frame": ["width": 2, "height": 2],
            "animations": anims
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [])
        try manifestData.write(to: packDir.appendingPathComponent("pet.json"))

        let pack = try PetAssetLoader.loadPack(bundleURL: packDir)
        // Primary 19 rows remain intact
        #expect(pack.framesByAnimation.count == 9)
        #expect(pack.hasExtendedAnimation("thinking") == true)
        #expect(pack.hasExtendedAnimation("worker_done") == true)
        let idlePx = firstPixelRGB(of: try #require(pack.frame(for: .idle, index: 0)))
        #expect(idlePx.r == 15 && idlePx.g == 25)

        // All unsafe/missing extra rows are skipped and recorded in loadWarnings
        #expect(pack.extendedFramesByAnimation["dozing"] == nil)
        #expect(pack.extendedFramesByAnimation["sleeping"] == nil)
        #expect(pack.extendedFramesByAnimation["walking_right"] == nil)
        #expect(pack.extendedFramesByAnimation["walking_left"] == nil)
        #expect(pack.loadWarnings.count >= 4)
    }

    @Test("P1-A: Dual-sheet locomotion rows resolve for matching runningRight/runningLeft, reject coding, and inherit collab->handoff loop")
    func testLocomotionExtendedRowsAndCollabLoopFallback() throws {
        let root = try makeIsolatedTempDir(prefix: "wp-loco-ext")
        defer { try? FileManager.default.removeItem(at: root) }

        let packDir = root.appendingPathComponent("loco-v06-pack", isDirectory: true)
        try FileManager.default.createDirectory(
            at: packDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        // Base 19-row sheet with 2 frames per row
        try writeRowColoredPNG(
            to: packDir.appendingPathComponent("spritesheet.png"),
            rows: 19,
            redBase: 10,
            greenBase: 20
        )
        // Extra 2-row sheet with 6 frames per row (6 * 2px = 12px wide, 2 * 2px = 4px high)
        let extraW = 6 * 2
        let extraH = 2 * 2
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: extraW,
            height: extraH,
            bitsPerComponent: 8,
            bytesPerRow: extraW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for r in 0..<2 {
            let red = CGFloat(150 + r * 30) / 255.0
            let green = CGFloat(80 + r * 20) / 255.0
            ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: 0.4, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: extraH - (r + 1) * 2, width: extraW, height: 2))
        }
        let extraImg = try #require(ctx.makeImage())
        let extraURL = packDir.appendingPathComponent("spritesheet_extra.png")
        let dest = try #require(CGImageDestinationCreateWithURL(extraURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, extraImg, nil)
        #expect(CGImageDestinationFinalize(dest))

        var anims: [String: Any] = [:]
        for spec in PetAssetLoader.native19RowLayout {
            var entry: [String: Any] = ["row": spec.row, "frames": 2]
            if spec.key == "handoff" {
                entry["loop"] = false
            }
            anims[spec.key] = entry
        }
        anims["walking-right"] = [
            "row": 0,
            "frames": 6,
            "frameDurationsMs": [140, 145, 150, 140, 145, 150],
            "spritesheetPath": "spritesheet_extra.png",
            "loop": true
        ]
        anims["walking-left"] = [
            "row": 1,
            "frames": 6,
            "frameDurationsMs": [140, 145, 150, 140, 145, 150],
            "spritesheetPath": "spritesheet_extra.png",
            "loop": true
        ]
        let manifestObj: [String: Any] = [
            "id": "loco-v06-pack",
            "displayName": "Loco v0.6 Pack",
            "spritesheetPath": "spritesheet.png",
            "frame": ["width": 2, "height": 2],
            "animations": anims
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [])
        try manifestData.write(to: packDir.appendingPathComponent("pet.json"))

        let pack = try PetAssetLoader.loadPack(bundleURL: packDir)

        // Matching walking-right / walking-left resolve to 6-frame extended rows.
        let wr = pack.frame(for: .runningRight, preferredExtendedKey: "walking-right", index: 0)
        #expect(wr.usedExtended == true)
        #expect(firstPixelRGB(of: try #require(wr.image)).r == 150)
        #expect(pack.durations(for: .runningRight, preferredExtendedKey: "walking-right").count == 6)
        #expect(pack.shouldLoop(for: .runningRight, preferredExtendedKey: "walking-right") == true)

        let wl = pack.frame(for: .runningLeft, preferredExtendedKey: "walking-left", index: 0)
        #expect(wl.usedExtended == true)
        #expect(firstPixelRGB(of: try #require(wl.image)).r == 180)
        #expect(pack.durations(for: .runningLeft, preferredExtendedKey: "walking-left").count == 6)
        #expect(pack.shouldLoop(for: .runningLeft, preferredExtendedKey: "walking-left") == true)

        // Non-locomotion or wrong-direction keys are rejected during locomotion.
        let codingWhileRunning = pack.frame(for: .runningRight, preferredExtendedKey: "coding", index: 0)
        #expect(codingWhileRunning.usedExtended == false)
        #expect(pack.durations(for: .runningRight, preferredExtendedKey: "coding").count == 2)

        let wrongDir = pack.frame(for: .runningRight, preferredExtendedKey: "walking-left", index: 0)
        #expect(wrongDir.usedExtended == false)

        // 19-row collab -> handoff fallback inherits handoff loop == false.
        #expect(pack.shouldLoop(for: .idle, preferredExtendedKey: "collab") == false)
        #expect(pack.shouldLoop(for: .idle, preferredExtendedKey: "handoff") == false)
    }
}
