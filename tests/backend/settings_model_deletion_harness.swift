import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

private enum HarnessError: Error, LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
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
        let destination = directory.appendingPathComponent("\(index)-pack", isDirectory: true)
        try FileManager.default.moveItem(at: url, to: destination)
        lock.lock()
        moved.append(destination)
        lock.unlock()
        return destination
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

private func makeRoot(_ prefix: String) throws -> URL {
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
    let extras = url.appendingPathComponent("extras", isDirectory: true)
    try FileManager.default.createDirectory(at: extras, withIntermediateDirectories: true)
    try Data("original-orbit-note".utf8).write(to: extras.appendingPathComponent("keep.txt"))
    return url
}

private func loadedPack(id: String, directoryName: String, url: URL, displayName: String? = nil) -> LoadedPetPack {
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
        source: .userDirectory,
        manifest: manifest,
        sheet: image,
        framesByAnimation: [.idle: [image]],
        durationsByAnimation: [.idle: [0.2]]
    )
}

private func makeDeps(
    root: URL,
    home: URL,
    managed: URL,
    bots: URL,
    store: ConfigStore,
    resolver: PetResolver,
    registry: BotRegistry,
    fakeTrash: FakeTrash,
    occupied: @escaping () -> Set<String> = { [] },
    trashDirectoryProvider: (@Sendable (URL) -> URL?)? = nil,
    trashItemOverride: (@Sendable (URL) throws -> URL?)? = nil
) -> SettingsDependencies {
    SettingsDependencies(
        configStore: store,
        hookInstaller: HookInstaller(
            config: HookInstallerConfig(
                homeURL: home,
                requireInstalledHelper: false,
                persistConnectionState: false
            )
        ),
        trustStore: InMemoryTTSCommandTrustStore(),
        petResolver: resolver,
        botRegistry: registry,
        launchAtLogin: NoOpLaunchAtLoginController(),
        appIconProvider: NoOpHarnessAppIconProvider(),
        orcaAppInstalledProvider: { false },
        snapshotProvider: { nil },
        nowMs: { 1_000 },
        managedPetsDirectory: managed,
        trashItem: trashItemOverride ?? { url in try fakeTrash.move(url) },
        occupiedManagedPackPathsProvider: occupied,
        trashDirectoryProvider: trashDirectoryProvider
    )
}

@MainActor
private func waitForDeletionToFinish(_ model: SettingsModel, timeout: TimeInterval = 8) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !model.state.isDeletingPetPack, model.state.pendingDeletePack == nil {
            return true
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return false
}

@main
struct SettingsModelDeletionHarness {
    @MainActor
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let isoHome = URL(fileURLWithPath: env["HOME"] ?? "", isDirectory: true)
        let tmp = URL(fileURLWithPath: env["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true)
        let tempPrefixes = ["/tmp/", "/private/tmp/", FileManager.default.temporaryDirectory.path]
        guard tempPrefixes.contains(where: { isoHome.path.hasPrefix($0) }),
              tempPrefixes.contains(where: { tmp.path.hasPrefix($0) }) else {
            throw HarnessError.failed("HOME/TMPDIR must be isolated temporary directories")
        }

        try await testCaseSensitiveDedup()
        try await testOccupiedProviderAndPreviewGuards()
        try await testBindingChangeInvalidatesConfirmation()
        try await testReplacementInvalidatesConfirmation()
        try await testStagedRecoveryStateThroughSettingsModel()
        try await testUnconfirmedOriginalStateThroughSettingsModel()
        print("BACKEND_E2E_OK")
    }

    @MainActor
    private static func testCaseSensitiveDedup() async throws {
        let root = try makeRoot("stage060-case-dedup")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        _ = try store.write(StageConfig(petsDirs: [managed.path]))
        // Two different packages whose paths differ only by case (case-sensitive filesystem identity).
        let upperURL = managed.appendingPathComponent("CasePack", isDirectory: true)
        let lowerURL = managed.appendingPathComponent("casepack", isDirectory: true)
        let upper = loadedPack(id: "case-pack", directoryName: "CasePack", url: upperURL, displayName: "Upper")
        let lower = loadedPack(id: "case-pack", directoryName: "casepack", url: lowerURL, displayName: "Lower")
        let resolver = PetResolver(discovery: PetDiscoveryResult(
            packs: [upper, lower],
            scannedDirectories: [managed.path],
            errors: [:]
        ))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let model = SettingsModel(dependencies: makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash
        ))
        model.openWindowState(tab: .advanced)
        let rows = model.state.managedPetPacks
        guard rows.count == 2,
              Set(rows.map(\.stableID)).count == 2,
              Set(rows.map(\.directoryName)) == ["CasePack", "casepack"] else {
            throw HarnessError.failed("case-only path variants were merged: \(rows.map(\.stableID))")
        }
    }

    @MainActor
    private static func testOccupiedProviderAndPreviewGuards() async throws {
        let root = try makeRoot("stage060-occupied")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("preview-pack", isDirectory: true), id: "preview-pack")
        let pack = loadedPack(id: "preview-pack", directoryName: "preview-pack", url: packURL, displayName: "Preview Pack")
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path], botPets: ["codex": "preview-pack"])
        _ = try store.write(cfg)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [pack], scannedDirectories: [managed.path], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let occupiedBox = LockedBox<Set<String>>([])
        let deps = makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash,
            occupied: { occupiedBox.get() }
        )
        let model = SettingsModel(dependencies: deps)
        model.openWindowState(tab: .advanced)
        guard let row = model.state.managedPetPacks.first(where: { $0.id == "preview-pack" }),
              let canonicalPath = row.managedIdentity?.canonicalPath else {
            throw HarnessError.failed("preview pack row/identity missing")
        }

        // 1) Runtime occupancy provider blocks request and confirm; no side effects.
        occupiedBox.set([canonicalPath])
        model.requestDeletePetPack(row)
        guard model.state.pendingDeletePack == nil,
              model.state.actionErrorMessage != nil,
              fakeTrash.movedCount == 0,
              FileManager.default.fileExists(atPath: packURL.path),
              store.loadResult().config.botPets["codex"] == "preview-pack" else {
            throw HarnessError.failed("occupied request was not rejected safely")
        }
        model.confirmAndDeletePetPack(row)
        guard fakeTrash.movedCount == 0,
              FileManager.default.fileExists(atPath: packURL.path),
              store.loadResult().config.botPets["codex"] == "preview-pack" else {
            throw HarnessError.failed("occupied confirm moved/cleared anything")
        }
        occupiedBox.set([])

        // 2) Active Settings skin-picker preview also blocks; cancel releases it.
        model.openSkinPicker(for: .codex)
        model.dispatch(.previewSkinOption(packId: "preview-pack"))
        model.requestDeletePetPack(row)
        guard model.state.pendingDeletePack == nil, model.state.actionErrorMessage != nil else {
            throw HarnessError.failed("active skin preview did not block delete request")
        }
        model.dispatch(.cancelSkinPicker)
        model.requestDeletePetPack(row)
        guard model.state.pendingDeletePack == row else {
            throw HarnessError.failed("cancel preview did not release pack")
        }
        model.cancelDeletePetPack()

        // 3) With occupancy released, exact confirmation succeeds and clears only the exact binding.
        model.requestDeletePetPack(row)
        model.confirmAndDeletePetPack(row)
        guard await waitForDeletionToFinish(model) else {
            throw HarnessError.failed("deletion did not finish")
        }
        guard fakeTrash.movedCount == 1,
              !FileManager.default.fileExists(atPath: packURL.path),
              store.loadResult().config.botPets["codex"] == nil,
              !model.state.managedPetPacks.contains(where: { $0.stableID == row.stableID }) else {
            throw HarnessError.failed("released pack did not delete cleanly: \(model.state.actionErrorMessage ?? "nil")")
        }
    }

    @MainActor
    private static func testBindingChangeInvalidatesConfirmation() async throws {
        let root = try makeRoot("stage060-binding-change")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL, displayName: "Orbit Pack")
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path], botPets: ["codex": "orbit-pack"])
        _ = try store.write(cfg)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [pack], scannedDirectories: [managed.path], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let model = SettingsModel(dependencies: makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash
        ))
        model.openWindowState(tab: .advanced)
        guard let oldRow = model.state.managedPetPacks.first(where: { $0.id == "orbit-pack" }) else {
            throw HarnessError.failed("orbit row missing")
        }
        model.requestDeletePetPack(oldRow)
        guard model.state.pendingDeletePack == oldRow else {
            throw HarnessError.failed("old confirmation not armed")
        }

        // External binding change + refresh must invalidate the old confirmation.
        let changed = StageConfig(
            languageOverride: .en,
            petsDirs: [managed.path],
            botPets: ["codex": "orbit-pack", "orca:offline": "orbit-pack"]
        )
        _ = try store.write(changed)
        model.refresh()
        guard model.state.pendingDeletePack == nil else {
            throw HarnessError.failed("binding change did not invalidate pending confirmation")
        }
        model.confirmAndDeletePetPack(oldRow)
        guard fakeTrash.movedCount == 0,
              FileManager.default.fileExists(atPath: packURL.path),
              store.loadResult().config.botPets["codex"] == "orbit-pack",
              store.loadResult().config.botPets["orca:offline"] == "orbit-pack" else {
            throw HarnessError.failed("stale confirmation after binding change moved pack or cleared bindings")
        }
    }

    @MainActor
    private static func testReplacementInvalidatesConfirmation() async throws {
        let root = try makeRoot("stage060-replacement-row")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let backup = root.appendingPathComponent("original-backup", isDirectory: true)
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL, displayName: "Orbit Pack")
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path], botPets: ["codex": "orbit-pack"])
        _ = try store.write(cfg)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [pack], scannedDirectories: [managed.path], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let model = SettingsModel(dependencies: makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash
        ))
        model.openWindowState(tab: .advanced)
        guard let oldRow = model.state.managedPetPacks.first(where: { $0.id == "orbit-pack" }) else {
            throw HarnessError.failed("orbit row missing")
        }
        model.requestDeletePetPack(oldRow)
        guard model.state.pendingDeletePack == oldRow else {
            throw HarnessError.failed("old confirmation not armed")
        }

        // Same path is reused by a replacement with a different inode/manifest.
        try FileManager.default.moveItem(at: packURL, to: backup)
        try createPackDir(at: packURL, id: "replacement-pack")
        model.confirmAndDeletePetPack(oldRow)
        guard await waitForDeletionToFinish(model) else {
            throw HarnessError.failed("replacement confirmation did not settle")
        }
        guard fakeTrash.movedCount == 0,
              FileManager.default.fileExists(atPath: packURL.appendingPathComponent("pet.json").path),
              FileManager.default.fileExists(atPath: backup.appendingPathComponent("pet.json").path),
              store.loadResult().config.botPets["codex"] == "orbit-pack",
              model.state.actionErrorMessage != nil else {
            throw HarnessError.failed("replacement was trashed or bindings cleared")
        }
        let replacementManifest = try Data(contentsOf: packURL.appendingPathComponent("pet.json"))
        guard String(data: replacementManifest, encoding: .utf8)?.contains("replacement-pack") == true else {
            throw HarnessError.failed("replacement manifest changed")
        }
    }
    @MainActor
    private static func testStagedRecoveryStateThroughSettingsModel() async throws {
        let root = try makeRoot("stage060-settings-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL, displayName: "Orbit Pack")
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path], botPets: ["codex": "orbit-pack"])
        _ = try store.write(cfg)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [pack], scannedDirectories: [managed.path], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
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
            // Occupy the old path after the pack moved into staging, then make the Trash move fail.
            try? FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
            return readOnlyTrash
        }
        let deps = makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash,
            trashDirectoryProvider: provider
        )
        let model = SettingsModel(dependencies: deps)
        model.openWindowState(tab: .advanced)
        guard let row = model.state.managedPetPacks.first(where: { $0.id == "orbit-pack" }) else {
            throw HarnessError.failed("orbit row missing")
        }
        model.dispatch(.selectManagedPack(row.stableID))
        guard model.state.selectedPackID == row.stableID else {
            throw HarnessError.failed("selection not set for recovery test")
        }
        model.requestDeletePetPack(row)
        model.confirmAndDeletePetPack(row)
        guard await waitForDeletionToFinish(model) else {
            throw HarnessError.failed("staged recovery flow did not settle")
        }

        guard let errorMessage = model.state.actionErrorMessage,
              errorMessage.contains(".orca-pet-stage-staging-"),
              store.loadResult().config.botPets["codex"] == "orbit-pack",
              model.state.selectedPackID == nil,
              !model.state.managedPetPacks.contains(where: { $0.stableID == row.stableID }) else {
            throw HarnessError.failed(
                "recovery state/list not propagated: error=\(model.state.actionErrorMessage ?? "nil") selected=\(model.state.selectedPackID ?? "nil") rows=\(model.state.managedPetPacks.map(\.stableID)) bindings=\(store.loadResult().config.botPets)"
            )
        }
        // The original path is occupied by a new empty dir and must remain untouched.
        guard FileManager.default.fileExists(atPath: packURL.path),
              (try FileManager.default.contentsOfDirectory(atPath: packURL.path)).isEmpty,
              fakeTrash.movedCount == 0 else {
            throw HarnessError.failed("recovery overwrote occupied original or reported fake Trash move")
        }
        let staging = try FileManager.default.contentsOfDirectory(atPath: managed.path)
            .filter { $0.hasPrefix(".orca-pet-stage-staging-") }
        guard staging.count == 1,
              FileManager.default.fileExists(
                atPath: managed.appendingPathComponent(staging[0]).appendingPathComponent("pack/extras/keep.txt").path
              ) else {
            throw HarnessError.failed("staging recovery copy is not findable: \(staging)")
        }
    }

    @MainActor
    private static func testUnconfirmedOriginalStateThroughSettingsModel() async throws {
        let root = try makeRoot("stage060-settings-unconfirmed")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let bots = root.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
        let packURL = try createPackDir(at: managed.appendingPathComponent("orbit", isDirectory: true), id: "orbit-pack")
        let pack = loadedPack(id: "orbit-pack", directoryName: "orbit", url: packURL, displayName: "Orbit Pack")
        let store = ConfigStore(fileURL: root.appendingPathComponent("config.json"), orcaBotsDirectory: bots)
        let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path], botPets: ["codex": "orbit-pack"])
        _ = try store.write(cfg)
        let resolver = PetResolver(discovery: PetDiscoveryResult(packs: [pack], scannedDirectories: [managed.path], errors: [:]))
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let deletingHook: @Sendable (URL) throws -> URL? = { url in
            try FileManager.default.removeItem(at: url)
            return nil
        }
        let deps = makeDeps(
            root: root, home: home, managed: managed, bots: bots,
            store: store, resolver: resolver, registry: registry, fakeTrash: fakeTrash,
            trashItemOverride: deletingHook
        )
        let model = SettingsModel(dependencies: deps)
        model.openWindowState(tab: .advanced)
        guard let row = model.state.managedPetPacks.first(where: { $0.id == "orbit-pack" }) else {
            throw HarnessError.failed("orbit row missing")
        }
        model.dispatch(.selectManagedPack(row.stableID))
        model.requestDeletePetPack(row)
        model.confirmAndDeletePetPack(row)
        guard await waitForDeletionToFinish(model) else {
            throw HarnessError.failed("unconfirmed recovery flow did not settle")
        }
        guard let errorMessage = model.state.actionErrorMessage,
              errorMessage.contains("无法确认原件位置") || errorMessage.contains("location is unconfirmed"),
              !errorMessage.contains("/.vol/"),
              !errorMessage.contains(".orca-pet-stage-staging-"),
              store.loadResult().config.botPets["codex"] == "orbit-pack",
              model.state.selectedPackID == nil,
              !model.state.managedPetPacks.contains(where: { $0.stableID == row.stableID }),
              !FileManager.default.fileExists(atPath: packURL.path) else {
            throw HarnessError.failed(
                "unconfirmed recovery state not propagated: error=\(model.state.actionErrorMessage ?? "nil") selected=\(model.state.selectedPackID ?? "nil") rows=\(model.state.managedPetPacks.map(\.stableID)) bindings=\(store.loadResult().config.botPets)"
            )
        }
        let staging = try FileManager.default.contentsOfDirectory(atPath: managed.path)
            .filter { $0.hasPrefix(".orca-pet-stage-staging-") }
        guard staging.isEmpty, fakeTrash.movedCount == 0 else {
            throw HarnessError.failed("unconfirmed original left guessed staging or fake Trash state")
        }
    }

}
