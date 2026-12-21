import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("Stage v0.6: Safe Managed Pack Trash, Exact Bindings & Rollback")
struct ManagedPetPackDeletionTests {
    private enum TestFailure: Error, LocalizedError {
        case configWrite
        var errorDescription: String? { "injected config write failure" }
    }

    private final class FakeTrash: @unchecked Sendable {
        let directory: URL
        private let lock = NSLock()
        private var counter = 0
        private var moved: [URL] = []

        init(root: URL) throws {
            directory = root.appendingPathComponent("fake-trash", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }

        var movedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return moved.count
        }

        var movedURLs: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return moved
        }

        func move(_ url: URL) throws -> URL? {
            lock.lock()
            counter += 1
            let index = counter
            lock.unlock()
            let destination = directory.appendingPathComponent("\(index)-\(url.lastPathComponent)", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: destination)
            lock.lock()
            moved.append(destination)
            lock.unlock()
            return destination
        }
    }

    private final class BlockingTrash: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let target: FakeTrash

        init(target: FakeTrash) {
            self.target = target
        }

        func move(_ url: URL) throws -> URL? {
            entered.signal()
            _ = proceed.wait(timeout: .now() + 5)
            return try target.move(url)
        }
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func set(_ next: Value) {
            lock.lock()
            value = next
            lock.unlock()
        }
        func get() -> Value {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func makeTempRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return root
    }

    private func makeImage() -> CGImage {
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

    @discardableResult
    private func createPackDir(at url: URL, id: String, displayName: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let json = #"{"id":"\#(id)","displayName":"\#(displayName ?? id)","spritesheetPath":"spritesheet.png","frame":{"width":1,"height":1},"animations":{"idle":{"row":0,"frames":1}}}"#
        try Data(json.utf8).write(to: url.appendingPathComponent("pet.json"))
        try Data([1, 2, 3, 4]).write(to: url.appendingPathComponent("spritesheet.png"))
        let nested = url.appendingPathComponent("extras", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("original-orbit-note".utf8).write(to: nested.appendingPathComponent("keep.txt"))
        return url
    }

    private func loadedPack(
        id: String,
        directoryName: String,
        url: URL,
        displayName: String? = nil,
        source: PetAssetSource = .userDirectory
    ) -> LoadedPetPack {
        let image = makeImage()
        let manifest = PetManifest(
            id: id,
            displayName: displayName ?? id,
            spritesheetPath: "spritesheet.png",
            frame: PetFrameSize(width: 1, height: 1),
            animations: ["idle": PetAnimationSpec(row: 0, frames: 1)]
        )
        return LoadedPetPack(
            id: id,
            directoryName: directoryName,
            bundlePath: url.path,
            source: source,
            manifest: manifest,
            sheet: image,
            framesByAnimation: [.idle: [image]],
            durationsByAnimation: [.idle: [0.2]]
        )
    }

    private func createBot(named slug: String, displayName: String, in botsDir: URL) throws {
        let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let json = "{\"id\":\"\(slug)\",\"name\":\"\(displayName)\",\"avatarColor\":\"#6C9BD2\"}\n"
        try Data(json.utf8).write(to: dir.appendingPathComponent("bot.json"))
        _ = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("bot.json").path)
    }

    private func makePlan(
        identity: ManagedPetPackIdentity,
        bindings: [ManagedPetPackBinding] = []
    ) -> ManagedPetPackDeletionPlan {
        ManagedPetPackDeletionPlan(
            identity: identity,
            bindings: bindings,
            matchingPackIds: [identity.packId, identity.selectionId, identity.directoryName]
        )
    }

    private func stagingDirectories(in managedRoot: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: managedRoot.path)) ?? []
        return names
            .filter { $0.hasPrefix(".orca-pet-stage-staging-") }
            .map { managedRoot.appendingPathComponent($0, isDirectory: true) }
    }

    // MARK: - Identity, stable bindings and same-name/different-origin

    @Test("Stable identity and exact resolver distinguish same-name packs and include offline bots and tools")
    func testExactBindingsAndStableIdentity() throws {
        let root = try makeTempRoot("managed-pack-bindings")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let external = root.appendingPathComponent("external", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        try createBot(named: "offline-bot", displayName: "Offline Bot", in: bots)

        let managedURL = try createPackDir(at: managed.appendingPathComponent("managed-fox", isDirectory: true), id: "managed-fox", displayName: "Shared Name")
        let externalURL = try createPackDir(at: external.appendingPathComponent("external-fox", isDirectory: true), id: "external-fox", displayName: "Shared Name")
        let managedPack = loadedPack(id: "managed-fox", directoryName: "managed-fox", url: managedURL, displayName: "Shared Name")
        let externalPack = loadedPack(id: "external-fox", directoryName: "external-fox", url: externalURL, displayName: "Shared Name")
        let discovery = PetDiscoveryResult(packs: [managedPack, externalPack], scannedDirectories: [managed.path, external.path], errors: [:])
        let resolver = PetResolver(discovery: discovery)
        let registry = BotRegistry(botsDirectory: bots)
        let config = StageConfig(botPets: [
            "codex": "managed-fox",
            "orca:offline-bot": "managed-fox",
            "orca:ext": "external-fox"
        ])
        let resolutions = PetPackBindingResolver.resolve(resolver: resolver, config: config, botRegistry: registry)
        let managedIdentity = try PetAssetLoader.makeManagedPetPackIdentity(pack: managedPack, managedRootURL: managed)
        let externalCanonical = PetPackBindingResolver.userCanonicalPath(for: externalPack)
        #expect(externalCanonical != nil)
        #expect(managedIdentity.canonicalPath != externalCanonical)

        let codex = try #require(resolutions.first(where: { $0.rawKey == "codex" }))
        #expect(codex.isAmbiguous == false)
        #expect(codex.resolvedCanonicalPath == managedIdentity.canonicalPath)
        let offline = try #require(resolutions.first(where: { $0.rawKey == "orca:offline-bot" }))
        #expect(offline.displayName == "Offline Bot")
        #expect(offline.resolvedCanonicalPath == managedIdentity.canonicalPath)
        let ext = try #require(resolutions.first(where: { $0.rawKey == "orca:ext" }))
        #expect(ext.resolvedCanonicalPath == externalCanonical)

        let managedBindings = resolutions
            .filter { !$0.isAmbiguous && $0.resolvedCanonicalPath == managedIdentity.canonicalPath }
            .map { $0.binding() }
        #expect(Set(managedBindings.map(\.rawKey)) == ["codex", "orca:offline-bot"])
        let cleared = config.clearingPetPackBindings(managedBindings)
        #expect(cleared.config.botPets["codex"] == nil)
        #expect(cleared.config.botPets["orca:offline-bot"] == nil)
        #expect(cleared.config.botPets["orca:ext"] == "external-fox")
        #expect(cleared.clearedEntityIds == ["codex", "orca:offline-bot"])

        let stableRows = [
            ManagedPetPackRow(id: "managed-fox", displayName: "Shared Name", directoryName: "managed-fox", bundlePathDisplay: managedURL.path, originKind: .managedUserImported),
            ManagedPetPackRow(id: "external-fox", displayName: "Shared Name", directoryName: "external-fox", bundlePathDisplay: externalURL.path, originKind: .externalReadOnly)
        ]
        #expect(stableRows[0].stableID != stableRows[1].stableID)
    }

    @Test("Ambiguous raw token is rejected instead of guessing which same-id pack is bound")
    func testAmbiguousBindingsRejected() throws {
        let root = try makeTempRoot("managed-pack-ambiguous")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let external = root.appendingPathComponent("external", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let aURL = try createPackDir(at: managed.appendingPathComponent("one", isDirectory: true), id: "same-id")
        let bURL = try createPackDir(at: external.appendingPathComponent("two", isDirectory: true), id: "same-id")
        let a = loadedPack(id: "same-id", directoryName: "one", url: aURL)
        let b = loadedPack(id: "same-id", directoryName: "two", url: bURL)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [a, b], scannedDirectories: [], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let resolutions = PetPackBindingResolver.resolve(
            resolver: resolver,
            config: StageConfig(botPets: ["orca:alpha": "same-id"]),
            botRegistry: registry
        )
        let resolution = try #require(resolutions.first)
        #expect(resolution.isAmbiguous == true)
        #expect(resolution.candidateUserCanonicalPaths.count == 2)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: a, managedRootURL: managed)
        let row = ManagedPetPackRow(
            id: "same-id",
            displayName: "Same",
            directoryName: "one",
            bundlePathDisplay: aURL.path,
            originKind: .managedUserImported,
            stableID: identity.stableID,
            managedIdentity: identity,
            hasAmbiguousBindings: true,
            bundlePath: aURL.path
        )
        #expect(throws: PetPackDeleteError.self) {
            _ = try PetAssetLoader.makeManagedPackDeletionPlan(row: row, managedRootURL: managed)
        }
    }

    // MARK: - Filesystem rejection + replacement + restore

    @Test("Trash moves the whole pack with original files, rejects replacement, and restore preserves content")
    func testTrashReplacementAndRestore() throws {
        let root = try makeTempRoot("managed-pack-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit-pack", isDirectory: true), id: "orbit-pack")
        let noteURL = packURL.appendingPathComponent("extras/keep.txt")
        #expect(FileManager.default.fileExists(atPath: noteURL.path))
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit-pack", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        let moved = try PetAssetLoader.trashManagedUserPack(
            plan: plan,
            managedRootURL: managed,
            trashItem: fakeTrash.move
        )
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        #expect(moved.trashedPath != nil)
        let trashedURL = URL(fileURLWithPath: try #require(moved.trashedPath), isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: trashedURL.appendingPathComponent("extras/keep.txt").path))

        let restoredURL = try PetAssetLoader.restoreTrashedManagedPack(
            moved,
            plan: plan,
            managedRootURL: managed
        )
        #expect(PetAssetLoader.canonicalFilesystemPath(restoredURL.path) == PetAssetLoader.canonicalFilesystemPath(packURL.path))
        #expect(try Data(contentsOf: noteURL) == Data("original-orbit-note".utf8))
        #expect(!FileManager.default.fileExists(atPath: trashedURL.path))

        // Replacement after plan capture must be rejected before touching the replacement.
        let replacementURL = try createPackDir(at: packURL, id: "orbit-pack-replacement")
        let before = try Data(contentsOf: replacementURL.appendingPathComponent("pet.json"))
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.trashManagedUserPack(plan: plan, managedRootURL: managed, trashItem: fakeTrash.move)
        }
        #expect(FileManager.default.fileExists(atPath: replacementURL.path))
        #expect(try Data(contentsOf: replacementURL.appendingPathComponent("pet.json")) == before)
        #expect(fakeTrash.movedCount == 1)
    }

    @Test("Rejects symlinks, links inside packs, hardlinks, unsafe permissions and traversal without touching targets")
    func testFilesystemRejections() throws {
        let root = try makeTempRoot("managed-pack-reject")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let fakeTrash = try FakeTrash(root: root)

        // Symlink pack dir pointing outside.
        let victim = try createPackDir(at: outside.appendingPathComponent("victim", isDirectory: true), id: "victim")
        let linkURL = managed.appendingPathComponent("link-pack", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: victim)
        let linkPack = loadedPack(id: "victim", directoryName: "link-pack", url: linkURL)
        #expect(throws: PetPackDeleteError.self) {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: linkPack, managedRootURL: managed)
        }
        #expect(FileManager.default.fileExists(atPath: victim.path))

        // Extra symlink inside an otherwise valid managed pack.
        let innerURL = try createPackDir(at: managed.appendingPathComponent("inner-link", isDirectory: true), id: "inner-link")
        try FileManager.default.createSymbolicLink(
            at: innerURL.appendingPathComponent("escape"),
            withDestinationURL: victim
        )
        let innerPack = loadedPack(id: "inner-link", directoryName: "inner-link", url: innerURL)
        #expect(throws: PetPackDeleteError.self) {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: innerPack, managedRootURL: managed)
        }
        #expect(FileManager.default.fileExists(atPath: innerURL.path))

        // Hardlinked file inside pack (shared unknown inode).
        let hardURL = try createPackDir(at: managed.appendingPathComponent("hard-pack", isDirectory: true), id: "hard-pack")
        let sharedOutside = outside.appendingPathComponent("shared.bin")
        try Data([9, 8, 7]).write(to: sharedOutside)
        try FileManager.default.linkItem(at: sharedOutside, to: hardURL.appendingPathComponent("shared.bin"))
        let hardPack = loadedPack(id: "hard-pack", directoryName: "hard-pack", url: hardURL)
        #expect(throws: PetPackDeleteError.sharedOrHardlinkedEntry(hardURL.appendingPathComponent("shared.bin").path)) {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: hardPack, managedRootURL: managed)
        }
        #expect(FileManager.default.fileExists(atPath: sharedOutside.path))

        // Group/world-writable pack directory is rejected.
        let openURL = try createPackDir(at: managed.appendingPathComponent("open-pack", isDirectory: true), id: "open-pack")
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o777))], ofItemAtPath: openURL.path)
        let openPack = loadedPack(id: "open-pack", directoryName: "open-pack", url: openURL)
        #expect(throws: PetPackDeleteError.self) {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: openPack, managedRootURL: managed)
        }

        // Traversal directory name is rejected.
        let badPlan = ManagedPetPackDeletionPlan(
            identity: ManagedPetPackIdentity(
                canonicalRootPath: managed.standardizedFileURL.resolvingSymlinksInPath().path,
                directoryName: "../outside/victim",
                canonicalPath: victim.path,
                device: 0,
                inode: 0,
                packId: "victim",
                selectionId: "victim",
                manifestSHA256: String(repeating: "0", count: 64)
            ),
            bindings: [],
            matchingPackIds: ["victim"]
        )
        #expect(throws: PetPackDeleteError.self) {
            try PetAssetLoader.trashManagedUserPack(plan: badPlan, managedRootURL: managed, trashItem: fakeTrash.move)
        }
        #expect(fakeTrash.movedCount == 0)
    }

    // MARK: - Root ancestor symlinks, post-verify replacement, private staging + exclusive restore

    @Test("Managed root rejects untrusted ancestor symlinks while macOS standard /var and /tmp aliases remain usable")
    func testManagedRootAncestorSymlinkPolicy() throws {
        let root = try makeTempRoot("managed-pack-root-symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real", isDirectory: true)
        let managed = real.appendingPathComponent("pets", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit")
        let pack = loadedPack(id: "orbit", directoryName: "orbit", url: packURL)

        // Standard /var/folders temp path (FileManager.default.temporaryDirectory) and /tmp aliases
        // are accepted through the root-owned standard symlink allowlist.
        _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let slashTmpRoot = URL(fileURLWithPath: "/tmp/managed-pack-root-alias-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: slashTmpRoot) }
        let slashTmpManaged = slashTmpRoot.appendingPathComponent("pets", isDirectory: true)
        try FileManager.default.createDirectory(at: slashTmpManaged, withIntermediateDirectories: true)
        let slashTmpPackURL = try createPackDir(at: slashTmpManaged.appendingPathComponent("orbit", isDirectory: true), id: "orbit")
        let slashTmpPack = loadedPack(id: "orbit", directoryName: "orbit", url: slashTmpPackURL)
        _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: slashTmpPack, managedRootURL: slashTmpManaged)

        // A user-created ancestor symlink is rejected before identity or deletion touching anything.
        let untrustedLink = root.appendingPathComponent("untrusted-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: untrustedLink, withDestinationURL: real)
        let linkedManaged = untrustedLink.appendingPathComponent("pets", isDirectory: true)
        do {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: linkedManaged)
            Issue.record("untrusted ancestor symlink should be rejected")
        } catch let error as PetPackDeleteError {
            guard case .symlinkRejected(let path) = error else {
                Issue.record("expected symlinkRejected, got \(error)")
                return
            }
            #expect(path.hasSuffix("/untrusted-link"))
        }
        #expect(FileManager.default.fileExists(atPath: packURL.path))

        // Symlink inside the root chain (not just the final component) is also rejected.
        let nestedAlias = real.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: nestedAlias, withDestinationURL: real)
        do {
            _ = try PetAssetLoader.makeManagedPetPackIdentity(
                pack: pack,
                managedRootURL: nestedAlias.appendingPathComponent("pets", isDirectory: true)
            )
            Issue.record("nested ancestor symlink should be rejected")
        } catch let error as PetPackDeleteError {
            guard case .symlinkRejected(let path) = error else {
                Issue.record("expected symlinkRejected, got \(error)")
                return
            }
            #expect(path.hasSuffix("/alias"))
        }
        #expect(FileManager.default.fileExists(atPath: packURL.path))
    }

    @Test("Replacement between final verification and staging reports only the verified original location")
    func testReplacementAfterFinalVerificationIsNotTrashed() throws {
        let root = try makeTempRoot("managed-pack-toctou")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let originalBackup = root.appendingPathComponent("original-backup", isDirectory: true)
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        var hookRan = false
        do {
            _ = try PetAssetLoader.trashManagedUserPack(
                plan: plan,
                managedRootURL: managed,
                trashItem: { url in
                    Issue.record("replacement must never reach trashItem: \(url.path)")
                    return nil
                },
                afterFinalVerificationBeforeStaging: {
                    hookRan = true
                    try! FileManager.default.moveItem(at: packURL, to: originalBackup)
                    try! createPackDir(at: packURL, id: "replacement-pack")
                }
            )
            Issue.record("replacement should have failed final staged identity verification")
        } catch let error as PetPackDeleteError {
            guard case .stagedPackRecoveryRequired(let recoveryPath, _) = error else {
                Issue.record("expected stagedPackRecoveryRequired for verified original, got \(error)")
                return
            }
            var recoveredSt = stat()
            #expect(lstat(recoveryPath, &recoveredSt) == 0)
            #expect(UInt64(recoveredSt.st_dev) == identity.device)
            #expect(UInt64(recoveredSt.st_ino) == identity.inode)
            let originalManifest = try Data(contentsOf: URL(fileURLWithPath: recoveryPath + "/pet.json"))
            #expect(String(data: originalManifest, encoding: .utf8)?.contains("orbit-pack") == true)
            #expect(FileManager.default.fileExists(atPath: recoveryPath + "/extras/keep.txt"))
        }
        #expect(hookRan)
        #expect(fakeTrash.movedCount == 0)
        // The replacement is preserved in staging and is never substituted for the original.
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        let stagingPacks = stagingDirectories(in: managed).map { $0.appendingPathComponent("pack") }
        #expect(stagingPacks.count == 1)
        let replacementManifest = try Data(contentsOf: stagingPacks[0].appendingPathComponent("pet.json"))
        #expect(String(data: replacementManifest, encoding: .utf8)?.contains("replacement-pack") == true)
        #expect(FileManager.default.fileExists(atPath: originalBackup.appendingPathComponent("pet.json").path))
        #expect(FileManager.default.fileExists(atPath: originalBackup.appendingPathComponent("extras/keep.txt").path))
    }

    @Test("Descriptor-relative Trash move preserves original name, avoids collision overwrite, and leaves original replacement untouched")
    func testTrashUsesSystemDirectoryAndOriginalName() throws {
        let root = try makeTempRoot("managed-pack-staging-path")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        let occupiedName = fakeTrash.directory.appendingPathComponent("orbit", isDirectory: true)
        try FileManager.default.createDirectory(at: occupiedName, withIntermediateDirectories: true)
        try Data("existing-trash-entry".utf8).write(to: occupiedName.appendingPathComponent("sentinel.txt"))
        let result = try PetAssetLoader.trashManagedUserPack(
            plan: plan,
            managedRootURL: managed,
            trashDirectoryProvider: { originalURL in
                // Simulate an unrelated replacement arriving at the old path while staging is in progress.
                try? FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
                return fakeTrash.directory
            }
        )
        #expect(result.trashedDirectoryPath == fakeTrash.directory.path)
        #expect(result.trashedEntryName == "orbit 2")
        #expect(result.trashedPath == fakeTrash.directory.appendingPathComponent("orbit 2").path)
        #expect(result.trashedDirectoryDevice != nil && result.trashedDirectoryInode != nil)
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect((try FileManager.default.contentsOfDirectory(atPath: packURL.path)).isEmpty)
        #expect(stagingDirectories(in: managed).isEmpty)
        #expect(result.trashedPath.map { FileManager.default.fileExists(atPath: $0) } == true)
        #expect(try Data(contentsOf: occupiedName.appendingPathComponent("sentinel.txt")) == Data("existing-trash-entry".utf8))
        let trashedURL = URL(fileURLWithPath: try #require(result.trashedPath), isDirectory: true)
        #expect(try Data(contentsOf: trashedURL.appendingPathComponent("extras/keep.txt")) == Data("original-orbit-note".utf8))
    }

    @Test("Restore refuses an empty-directory conflict created after precheck and keeps the Trash copy")
    func testRestoreExclusiveRenameRefusesEmptyDirectoryRace() throws {
        let root = try makeTempRoot("managed-pack-restore-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        let moved = try PetAssetLoader.trashManagedUserPack(plan: plan, managedRootURL: managed, trashItem: fakeTrash.move)
        let trashedURL = URL(fileURLWithPath: try #require(moved.trashedPath), isDirectory: true)
        var hookRan = false
        do {
            _ = try PetAssetLoader.restoreTrashedManagedPack(
                moved,
                plan: plan,
                managedRootURL: managed,
                afterOriginalAbsentCheckBeforeRestoreRename: {
                    hookRan = true
                    // Appears after the lstat refusal but before the exclusive restore rename.
                    try! FileManager.default.createDirectory(at: packURL, withIntermediateDirectories: true)
                }
            )
            Issue.record("restore must refuse an empty directory that appeared after precheck")
        } catch let error as PetPackDeleteError {
            guard case .stagedPackRecoveryRequired(let recoveryPath, _) = error else {
                Issue.record("expected stagedPackRecoveryRequired, got \(error)")
                return
            }
            #expect(
                PetAssetLoader.canonicalFilesystemPath(recoveryPath)
                    == PetAssetLoader.canonicalFilesystemPath(trashedURL.path)
            )
        }
        #expect(hookRan)
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect((try FileManager.default.contentsOfDirectory(atPath: packURL.path)).isEmpty)
        #expect(FileManager.default.fileExists(atPath: trashedURL.path))
        #expect(FileManager.default.fileExists(atPath: trashedURL.appendingPathComponent("extras/keep.txt").path))
    }

    @Test("Last-moment staging-parent replacement cannot redirect the descriptor-relative Trash move")
    func testStagingParentReplacementDoesNotRedirectTrashMove() throws {
        let root = try makeTempRoot("managed-pack-staging-parent-replace")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        var hookRan = false
        var replacedStagingParent: URL?
        let result = try PetAssetLoader.trashManagedUserPack(
            plan: plan,
            managedRootURL: managed,
            trashDirectoryProvider: { _ in fakeTrash.directory },
            afterStagedVerificationBeforeTrashMove: {
                hookRan = true
                guard let staging = stagingDirectories(in: managed).first else {
                    Issue.record("staging directory missing at hook")
                    return
                }
                replacedStagingParent = staging
                let movedAway = root.appendingPathComponent("staging-moved-away", isDirectory: true)
                try! FileManager.default.moveItem(at: staging, to: movedAway)
                try! FileManager.default.createDirectory(
                    at: staging.appendingPathComponent("attacker-marker", isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
        )
        #expect(hookRan)
        let replaced = try #require(replacedStagingParent)
        #expect(result.trashedEntryName == "orbit")
        #expect(result.trashedDirectoryPath == fakeTrash.directory.path)
        #expect(FileManager.default.fileExists(atPath: fakeTrash.directory.appendingPathComponent("orbit/extras/keep.txt").path))
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        // The fake parent placed at the old staging path is neither moved nor removed.
        #expect(FileManager.default.fileExists(atPath: replaced.appendingPathComponent("attacker-marker").path))
    }

    @Test("Replacing the staged pack after verification never reports success and keeps a recoverable copy")
    func testStagedPackReplacementAfterVerificationIsRecoverable() throws {
        let root = try makeTempRoot("managed-pack-staged-pack-replace")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        let originalBackup = root.appendingPathComponent("original-staged-backup", isDirectory: true)
        var hookRan = false
        do {
            _ = try PetAssetLoader.trashManagedUserPack(
                plan: plan,
                managedRootURL: managed,
                trashDirectoryProvider: { _ in fakeTrash.directory },
                afterStagedVerificationBeforeTrashMove: {
                    hookRan = true
                    guard let staging = stagingDirectories(in: managed).first else {
                        Issue.record("staging directory missing at hook")
                        return
                    }
                    try! FileManager.default.moveItem(at: staging.appendingPathComponent("pack"), to: originalBackup)
                    try! createPackDir(at: staging.appendingPathComponent("pack"), id: "replacement-pack")
                }
            )
            Issue.record("replacement staged pack must not be reported as successfully trashed")
        } catch let error as PetPackDeleteError {
            guard case .stagedPackRecoveryRequired(let recoveryPath, _) = error else {
                Issue.record("expected stagedPackRecoveryRequired, got \(error)")
                return
            }
            // The recovery location must be the verified original (same device/inode and content),
            // never the replacement that was swapped into the staged entry.
            var recoveredSt = stat()
            #expect(lstat(recoveryPath, &recoveredSt) == 0)
            #expect(UInt64(recoveredSt.st_dev) == identity.device)
            #expect(UInt64(recoveredSt.st_ino) == identity.inode)
            let manifest = try Data(contentsOf: URL(fileURLWithPath: recoveryPath + "/pet.json"))
            let manifestText = String(data: manifest, encoding: .utf8) ?? ""
            #expect(manifestText.contains("orbit-pack"))
            #expect(!manifestText.contains("replacement-pack"))
            #expect(
                FileManager.default.fileExists(atPath: recoveryPath + "/extras/keep.txt")
            )
            #expect(try FileManager.default.contentsOfDirectory(atPath: fakeTrash.directory.path).isEmpty)
            #expect(FileManager.default.fileExists(atPath: originalBackup.appendingPathComponent("pet.json").path))
        }
        #expect(hookRan)
    }

    @Test("Legacy test hook returning the wrong object is rejected and restores the staged pack")
    func testLegacyHookReturningWrongObjectDoesNotSucceed() throws {
        let root = try makeTempRoot("managed-pack-wrong-return")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let wrongURL = try createPackDir(at: root.appendingPathComponent("wrong-object", isDirectory: true), id: "wrong-object")
        let wrongBefore = try Data(contentsOf: wrongURL.appendingPathComponent("pet.json"))
        var hookRan = false
        do {
            _ = try PetAssetLoader.trashManagedUserPack(
                plan: plan,
                managedRootURL: managed,
                trashItem: { _ in
                    hookRan = true
                    return wrongURL
                }
            )
            Issue.record("wrong returned object must not be reported as success")
        } catch let error as PetPackDeleteError {
            guard case .identityChanged = error else {
                Issue.record("expected identityChanged from wrong returned object, got \(error)")
                return
            }
        }
        #expect(hookRan)
        #expect(FileManager.default.fileExists(atPath: packURL.appendingPathComponent("extras/keep.txt").path))
        #expect(try Data(contentsOf: wrongURL.appendingPathComponent("pet.json")) == wrongBefore)
        #expect(stagingDirectories(in: managed).isEmpty)
    }

    @Test("Replacement with unavailable Trash reports verified original and preserves both objects")
    func testReplacementWithUnavailableTrashPreservesBoth() throws {
        let root = try makeTempRoot("managed-pack-replace-no-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let originalBackup = root.appendingPathComponent("original-backup", isDirectory: true)
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        var hookRan = false
        do {
            _ = try PetAssetLoader.trashManagedUserPack(
                plan: plan,
                managedRootURL: managed,
                trashDirectoryProvider: { _ in nil },
                afterStagedVerificationBeforeTrashMove: {
                    hookRan = true
                    guard let staging = stagingDirectories(in: managed).first else {
                        Issue.record("staging directory missing at hook")
                        return
                    }
                    try! FileManager.default.moveItem(at: staging.appendingPathComponent("pack"), to: originalBackup)
                    try! createPackDir(at: staging.appendingPathComponent("pack"), id: "replacement-pack")
                }
            )
            Issue.record("unavailable Trash must not report success")
        } catch let error as PetPackDeleteError {
            guard case .stagedPackRecoveryRequired(let recoveryPath, _) = error else {
                Issue.record("expected verified original recovery path, got \(error)")
                return
            }
            var recoveredSt = stat()
            #expect(lstat(recoveryPath, &recoveredSt) == 0)
            #expect(UInt64(recoveredSt.st_dev) == identity.device)
            #expect(UInt64(recoveredSt.st_ino) == identity.inode)
            let manifest = try Data(contentsOf: URL(fileURLWithPath: recoveryPath + "/pet.json"))
            let text = String(data: manifest, encoding: .utf8) ?? ""
            #expect(text.contains("orbit-pack"))
            #expect(!text.contains("replacement-pack"))
            #expect(FileManager.default.fileExists(atPath: recoveryPath + "/extras/keep.txt"))
        }
        #expect(hookRan)
        guard let staging = stagingDirectories(in: managed).first else {
            Issue.record("replacement staging copy was removed")
            return
        }
        let replacementManifest = try Data(contentsOf: staging.appendingPathComponent("pack/pet.json"))
        #expect(String(data: replacementManifest, encoding: .utf8)?.contains("replacement-pack") == true)
        #expect(FileManager.default.fileExists(atPath: originalBackup.appendingPathComponent("pet.json").path))
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
    }

    @Test("Config rollback locates renamed Trash original and leaves same-name replacement untouched")
    func testConfigRollbackAfterTrashRenameAndSameNameReplacement() throws {
        let root = try makeTempRoot("managed-pack-rollback-renamed-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "orbit-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "orbit-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let fakeTrash = try FakeTrash(root: root)
        let originalTrashEntry = fakeTrash.directory.appendingPathComponent("orbit", isDirectory: true)
        let renamedTrashEntry = fakeTrash.directory.appendingPathComponent("renamed-orbit", isDirectory: true)
        let updater: ManagedPetPackDeletionService.ConfigUpdater = { _, _, _ in
            try FileManager.default.moveItem(at: originalTrashEntry, to: renamedTrashEntry)
            try createPackDir(at: originalTrashEntry, id: "wrong-trash-object")
            throw TestFailure.configWrite
        }
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashDirectoryProvider: { _ in fakeTrash.directory },
            configUpdater: updater
        )
        let outcome = service.execute(
            plan: makePlan(identity: identity, bindings: [binding]),
            expectedConfig: cfg,
            expectedRevision: write.revision
        )
        guard case .rolledBack = outcome.status else {
            Issue.record("expected rolledBack from located renamed original, got \(outcome.status)")
            return
        }
        var restoredSt = stat()
        #expect(lstat(packURL.path, &restoredSt) == 0)
        #expect(UInt64(restoredSt.st_dev) == identity.device)
        #expect(UInt64(restoredSt.st_ino) == identity.inode)
        let manifest = try Data(contentsOf: packURL.appendingPathComponent("pet.json"))
        #expect(String(data: manifest, encoding: .utf8)?.contains("orbit-pack") == true)
        #expect(FileManager.default.fileExists(atPath: packURL.appendingPathComponent("extras/keep.txt").path))
        #expect(FileManager.default.fileExists(atPath: originalTrashEntry.appendingPathComponent("pet.json").path))
        let replacementManifest = try Data(contentsOf: originalTrashEntry.appendingPathComponent("pet.json"))
        #expect(String(data: replacementManifest, encoding: .utf8)?.contains("wrong-trash-object") == true)
        #expect(!FileManager.default.fileExists(atPath: renamedTrashEntry.path))
        #expect(store.loadResult().config.botPets["codex"] == "orbit-pack")
    }

    @Test("Rollback reports distinct unconfirmed original state when original cannot be located")
    func testRollbackOriginalUnlocatableReportsUnconfirmedState() throws {
        let root = try makeTempRoot("managed-pack-rollback-unlocatable")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "orbit-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "orbit-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let fakeTrash = try FakeTrash(root: root)
        let stagedBackup = root.appendingPathComponent("deleted-trash-backup", isDirectory: true)
        let updater: ManagedPetPackDeletionService.ConfigUpdater = { _, _, _ in
            try FileManager.default.moveItem(at: fakeTrash.directory.appendingPathComponent("orbit"), to: stagedBackup)
            try FileManager.default.removeItem(at: stagedBackup)
            throw TestFailure.configWrite
        }
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashDirectoryProvider: { _ in fakeTrash.directory },
            configUpdater: updater
        )
        let outcome = service.execute(
            plan: makePlan(identity: identity, bindings: [binding]),
            expectedConfig: cfg,
            expectedRevision: write.revision
        )
        guard case .recoveryLocationUnconfirmed(let reason) = outcome.status else {
            Issue.record("expected recoveryLocationUnconfirmed, got \(outcome.status)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(!outcome.succeeded)
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        #expect(!FileManager.default.fileExists(atPath: stagedBackup.path))
        #expect(store.loadResult().config.botPets["codex"] == "orbit-pack")
        #expect(outcome.configWriteResult == nil)
    }

    @Test("Trash move failure with occupied original maps to recoveryRequired, preserves binding and location")
    func testSystemTrashMoveFailureMapsToRecoveryRequired() throws {
        let root = try makeTempRoot("managed-pack-move-failure-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "orbit-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "orbit-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let readOnlyTrash = root.appendingPathComponent("readonly-trash", isDirectory: true)
        try FileManager.default.createDirectory(
            at: readOnlyTrash,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o500))]
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o700))],
                ofItemAtPath: readOnlyTrash.path
            )
        }
        let provider: @Sendable (URL) -> URL? = { originalURL in
            // Occupy the old path after the pack moved into staging, then fail the Trash move.
            try? FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
            return readOnlyTrash
        }
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashDirectoryProvider: provider
        )
        let outcome = service.execute(
            plan: makePlan(identity: identity, bindings: [binding]),
            expectedConfig: cfg,
            expectedRevision: write.revision
        )
        guard case .recoveryRequired(_, _, let recoveryPath) = outcome.status else {
            Issue.record("expected recoveryRequired, got \(outcome.status)")
            return
        }
        let path = try #require(recoveryPath)
        #expect(FileManager.default.fileExists(atPath: path + "/extras/keep.txt"))
        let canonicalRecovery = PetAssetLoader.canonicalFilesystemPath(path) ?? path
        #expect(stagingDirectories(in: managed).contains(where: {
            let stagingPath = PetAssetLoader.canonicalFilesystemPath($0.path) ?? $0.path
            return canonicalRecovery.hasPrefix(stagingPath)
        }))
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect((try FileManager.default.contentsOfDirectory(atPath: packURL.path)).isEmpty)
        #expect(store.loadResult().config.botPets["codex"] == "orbit-pack")
        #expect(outcome.configWriteResult == nil)
    }

    @Test("Restore refuses a replaced Trash entry object without overwriting or clearing anything")
    func testRestoreRefusesReplacedTrashEntry() throws {
        let root = try makeTempRoot("managed-pack-restore-replaced-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        let fakeTrash = try FakeTrash(root: root)
        let moved = try PetAssetLoader.trashManagedUserPack(
            plan: plan,
            managedRootURL: managed,
            trashDirectoryProvider: { _ in fakeTrash.directory }
        )
        let trashedURL = URL(fileURLWithPath: try #require(moved.trashedPath), isDirectory: true)
        let realTrashBackup = root.appendingPathComponent("real-trashed-backup", isDirectory: true)
        try FileManager.default.moveItem(at: trashedURL, to: realTrashBackup)
        try createPackDir(at: trashedURL, id: "wrong-trash-object")
        do {
            _ = try PetAssetLoader.restoreTrashedManagedPack(moved, plan: plan, managedRootURL: managed)
            Issue.record("replaced Trash entry must be refused")
        } catch let error as PetPackDeleteError {
            guard case .originalLocationUnconfirmed = error else {
                Issue.record("expected originalLocationUnconfirmed, got \(error)")
                return
            }
        }
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        #expect(FileManager.default.fileExists(atPath: trashedURL.appendingPathComponent("pet.json").path))
        #expect(FileManager.default.fileExists(atPath: realTrashBackup.appendingPathComponent("pet.json").path))
    }

    @Test("Staged Trash failure keeps a findable private copy when the original path is occupied")
    func testStagedTrashFailurePreservesRecoverableLocation() throws {
        let root = try makeTempRoot("managed-pack-staging-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let plan = makePlan(identity: identity)
        do {
            _ = try PetAssetLoader.trashManagedUserPack(
                plan: plan,
                managedRootURL: managed,
                trashItem: { _ in
                    try FileManager.default.createDirectory(at: packURL, withIntermediateDirectories: true)
                    throw TestFailure.configWrite
                }
            )
            Issue.record("staged pack should require recovery when original path is occupied")
        } catch let error as PetPackDeleteError {
            guard case .stagedPackRecoveryRequired(let stagedPath, _) = error else {
                Issue.record("expected stagedPackRecoveryRequired, got \(error)")
                return
            }
            #expect(FileManager.default.fileExists(atPath: stagedPath))
            #expect(FileManager.default.fileExists(atPath: stagedPath + "/extras/keep.txt"))
            #expect(stagedPath.contains(".orca-pet-stage-staging-"))
        }
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect((try FileManager.default.contentsOfDirectory(atPath: packURL.path)).isEmpty)
    }

    @Test("Built-in and user candidates both count toward binding ambiguity; built-in-only is unambiguous")
    func testBuiltInCandidatesParticipateInAmbiguity() throws {
        let root = try makeTempRoot("managed-pack-builtin-ambiguity")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let userURL = try createPackDir(at: managed.appendingPathComponent("shared-skin", isDirectory: true), id: "shared-skin")
        let userPack = loadedPack(id: "shared-skin", directoryName: "shared-skin", url: userURL)
        let builtinURL = try createPackDir(at: root.appendingPathComponent("builtin-bundle", isDirectory: true), id: "shared-skin")
        let builtinPack = loadedPack(
            id: "shared-skin",
            directoryName: "builtin-bundle",
            url: builtinURL,
            source: .preinstalled(.codex)
        )
        let discovery = PetDiscoveryResult(
            packs: [userPack],
            preinstalledByHarness: [.codex: builtinPack],
            scannedDirectories: [managed.path],
            errors: [:]
        )
        let resolver = PetResolver(discovery: discovery)
        let registry = BotRegistry(botsDirectory: bots)
        let userCanonical = try #require(PetPackBindingResolver.userCanonicalPath(for: userPack))

        let orcaResolutions = PetPackBindingResolver.resolve(
            resolver: resolver,
            config: StageConfig(botPets: ["orca:alpha": "shared-skin"]),
            botRegistry: registry
        )
        let orcaResolution = try #require(orcaResolutions.first)
        #expect(orcaResolution.resolvedCanonicalPath == userCanonical)
        #expect(orcaResolution.isAmbiguous)
        #expect(orcaResolution.candidateCount == 2)
        #expect(orcaResolution.candidateUserCanonicalPaths == [userCanonical])

        // Harness resolution actually selects the preinstalled pack, but the user pack candidate still
        // makes the raw token ambiguous for deletion safety.
        let harnessResolutions = PetPackBindingResolver.resolve(
            resolver: resolver,
            config: StageConfig(botPets: ["codex": "shared-skin"]),
            botRegistry: registry
        )
        let harnessResolution = try #require(harnessResolutions.first)
        #expect(harnessResolution.resolvedCanonicalPath == nil)
        #expect(harnessResolution.isAmbiguous)
        #expect(harnessResolution.candidateCount == 2)
        #expect(harnessResolution.candidateUserCanonicalPaths == [userCanonical])

        // With no user pack candidate, one built-in candidate is unambiguous and does not target a user row.
        let builtinOnlyResolver = PetResolver(discovery: PetDiscoveryResult(
            packs: [],
            preinstalledByHarness: [.codex: builtinPack],
            scannedDirectories: [],
            errors: [:]
        ))
        let builtinOnly = PetPackBindingResolver.resolve(
            resolver: builtinOnlyResolver,
            config: StageConfig(botPets: ["codex": "shared-skin"]),
            botRegistry: registry
        )
        let builtinResolution = try #require(builtinOnly.first)
        #expect(builtinResolution.resolvedCanonicalPath == nil)
        #expect(!builtinResolution.isAmbiguous)
        #expect(builtinResolution.candidateCount == 1)
        #expect(builtinResolution.candidateUserCanonicalPaths.isEmpty)
    }

    // MARK: - Transaction service: success, write failure rollback, recovery hint, CAS + concurrency

    @Test("Service clears exact bindings on success and keeps unrelated bindings/config intact")
    func testServiceSuccess() throws {
        let root = try makeTempRoot("managed-pack-service-success")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("fox", isDirectory: true), id: "fox-pack")
        let pack = loadedPack(id: "fox-pack", directoryName: "fox", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "fox-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "fox-pack", "orca:other": "other-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let plan = makePlan(identity: identity, bindings: [binding])
        let fakeTrash = try FakeTrash(root: root)
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashItem: fakeTrash.move
        )
        let outcome = service.execute(plan: plan, expectedConfig: cfg, expectedRevision: write.revision)
        #expect(outcome.succeeded)
        #expect(outcome.clearedEntityIds == ["codex"])
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        let reloaded = store.loadResult()
        #expect(reloaded.config.botPets["codex"] == nil)
        #expect(reloaded.config.botPets["orca:other"] == "other-pack")
        #expect(fakeTrash.movedCount == 1)
        #expect(outcome.deleteResult?.trashedPath != nil)
    }

    @Test("Config write failure rolls the pack back from Trash with all original files intact")
    func testWriteFailureRollsBack() throws {
        let root = try makeTempRoot("managed-pack-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("fox", isDirectory: true), id: "fox-pack")
        let pack = loadedPack(id: "fox-pack", directoryName: "fox", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "fox-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "fox-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let fakeTrash = try FakeTrash(root: root)
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashItem: fakeTrash.move,
            configUpdater: { _, _, _ in throw TestFailure.configWrite }
        )
        let outcome = service.execute(
            plan: makePlan(identity: identity, bindings: [binding]),
            expectedConfig: cfg,
            expectedRevision: write.revision
        )
        guard case .rolledBack = outcome.status else {
            Issue.record("expected rolledBack, got \(outcome.status)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect(try Data(contentsOf: packURL.appendingPathComponent("extras/keep.txt")) == Data("original-orbit-note".utf8))
        #expect(store.loadResult().config.botPets["codex"] == "fox-pack")
        #expect(fakeTrash.movedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: fakeTrash.movedURLs[0].path))
    }

    @Test("Unrecoverable rollback keeps Trash location and reports recovery required")
    func testRollbackFailureRequiresRecovery() throws {
        let root = try makeTempRoot("managed-pack-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("fox", isDirectory: true), id: "fox-pack")
        let pack = loadedPack(id: "fox-pack", directoryName: "fox", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "fox-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let cfg = StageConfig(botPets: ["codex": "fox-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let fakeTrash = try FakeTrash(root: root)
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashItem: fakeTrash.move,
            configUpdater: { _, _, _ in
                // Occupy the original path after trashing, then fail the config write.
                try FileManager.default.createDirectory(at: packURL, withIntermediateDirectories: true)
                try Data([7]).write(to: packURL.appendingPathComponent("replacement.txt"))
                throw TestFailure.configWrite
            }
        )
        let outcome = service.execute(
            plan: makePlan(identity: identity, bindings: [binding]),
            expectedConfig: cfg,
            expectedRevision: write.revision
        )
        guard case .recoveryRequired(_, _, let trashedPath) = outcome.status else {
            Issue.record("expected recoveryRequired, got \(outcome.status)")
            return
        }
        #expect(trashedPath != nil)
        #expect(FileManager.default.fileExists(atPath: trashedPath!))
        #expect(FileManager.default.fileExists(atPath: packURL.appendingPathComponent("replacement.txt").path))
        #expect(store.loadResult().config.botPets["codex"] == "fox-pack")
    }

    @Test("Config revision or snapshot changes reject before touching the pack")
    func testConfigSnapshotMismatchRejectsBeforeTrash() throws {
        let root = try makeTempRoot("managed-pack-cas")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("fox", isDirectory: true), id: "fox-pack")
        let pack = loadedPack(id: "fox-pack", directoryName: "fox", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let cfg = StageConfig(botPets: ["codex": "fox-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: root)
        _ = try store.write(cfg)
        let fakeTrash = try FakeTrash(root: root)
        let service = ManagedPetPackDeletionService(
            configStore: store,
            managedRootURL: managed,
            trashItem: fakeTrash.move
        )
        // Simulate a concurrent config change after the confirmation snapshot.
        try store.write(StageConfig(botPets: ["codex": "other-pack"]))
        let outcome = service.execute(
            plan: makePlan(identity: identity),
            expectedConfig: cfg,
            expectedRevision: nil
        )
        guard case .rejected(let reason) = outcome.status else {
            Issue.record("expected rejected, got \(outcome.status)")
            return
        }
        #expect(reason == "configuration_changed")
        #expect(FileManager.default.fileExists(atPath: packURL.path))
        #expect(fakeTrash.movedCount == 0)
    }

    @Test("Concurrent deletion attempts serialize: exactly one moves the pack and the second is rejected")
    func testConcurrentDeletionSerializes() throws {
        let root = try makeTempRoot("managed-pack-concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("fox", isDirectory: true), id: "fox-pack")
        let pack = loadedPack(id: "fox-pack", directoryName: "fox", url: packURL)
        let identity = try PetAssetLoader.makeManagedPetPackIdentity(pack: pack, managedRootURL: managed)
        let cfg = StageConfig(botPets: ["codex": "fox-pack"])
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let write = try store.write(cfg)
        let binding = ManagedPetPackBinding(
            rawKey: "codex",
            canonicalEntityId: "codex",
            displayName: "Codex",
            rawValue: "fox-pack",
            resolvedCanonicalPath: identity.canonicalPath
        )
        let plan = makePlan(identity: identity, bindings: [binding])
        let fakeTrash = try FakeTrash(root: root)
        let blocking = BlockingTrash(target: fakeTrash)
        let firstService = ManagedPetPackDeletionService(configStore: store, managedRootURL: managed, trashItem: blocking.move)
        let secondService = ManagedPetPackDeletionService(configStore: store, managedRootURL: managed, trashItem: fakeTrash.move)
        let box = LockedBox<ManagedPetPackDeletionOutcome?>(nil)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(firstService.execute(plan: plan, expectedConfig: cfg, expectedRevision: write.revision))
            group.leave()
        }
        #expect(blocking.entered.wait(timeout: .now() + 3) == .success)
        let second = secondService.execute(plan: plan, expectedConfig: cfg, expectedRevision: write.revision)
        guard case .rejected = second.status else {
            Issue.record("expected second attempt rejected, got \(second.status)")
            blocking.proceed.signal()
            group.wait()
            return
        }
        blocking.proceed.signal()
        #expect(group.wait(timeout: .now() + 5) == .success)
        let first = box.get()
        #expect(first?.succeeded == true)
        #expect(fakeTrash.movedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: packURL.path))
        #expect(store.loadResult().config.botPets["codex"] == nil)
    }

    @Test("Collapse state survives syncData refresh")
    func testCollapseStatePersistsAcrossSync() {
        var state = SettingsViewState()
        #expect(state.managedPacksExpanded == true)
        SettingsReducer.reduce(state: &state, action: .toggleManagedPacksExpanded)
        #expect(state.managedPacksExpanded == false)
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: nil,
                config: StageConfig(),
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_000,
                managedPetPacks: []
            )
        )
        #expect(state.managedPacksExpanded == false)
    }

    @Test("Confirmation copy lists pack name, directory and each affected binding in both languages")
    func testConfirmationCopyListsSpecifics() {
        let bindings = [
            ManagedPetPackBinding(rawKey: "codex", canonicalEntityId: "codex", displayName: "Codex", rawValue: "fox"),
            ManagedPetPackBinding(rawKey: "orca:alpha", canonicalEntityId: "orca:alpha", displayName: "Alpha", rawValue: "fox")
        ]
        let zh = SettingsStrings.confirmMovePetPackBody(
            name: "Fox Pack",
            directoryName: "fox-dir",
            bindings: bindings,
            lang: .zh
        )
        #expect(zh.contains("Fox Pack"))
        #expect(zh.contains("fox-dir"))
        #expect(zh.contains("Codex (codex)"))
        #expect(zh.contains("Alpha (orca:alpha)"))
        #expect(zh.contains("取消"))
        #expect(!zh.contains("永久"))
        let en = SettingsStrings.confirmMovePetPackBody(
            name: "Fox Pack",
            directoryName: "fox-dir",
            bindings: bindings,
            lang: .en
        )
        #expect(en.contains("Fox Pack"))
        #expect(en.contains("fox-dir"))
        #expect(en.contains("Codex (codex)"))
        #expect(en.contains("Alpha (orca:alpha)"))
        #expect(en.contains("Trash"))
        #expect(en.contains("Cancel"))
    }
}
