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
        let destination = directory.appendingPathComponent("\(index)-\(url.lastPathComponent)", isDirectory: true)
        try FileManager.default.moveItem(at: url, to: destination)
        lock.lock()
        moved.append(destination)
        lock.unlock()
        return destination
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private func makeImage() -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    var pixel: [UInt8] = [240, 140, 60, 255]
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
private func createPackDir(at url: URL, id: String, displayName: String) throws -> URL {
    try FileManager.default.createDirectory(
        at: url,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
    )
    let json = #"{"id":"\#(id)","displayName":"\#(displayName)","spritesheetPath":"spritesheet.png","frame":{"width":1,"height":1},"animations":{"idle":{"row":0,"frames":1}}}"#
    try Data(json.utf8).write(to: url.appendingPathComponent("pet.json"))
    try Data([1, 2, 3, 4]).write(to: url.appendingPathComponent("spritesheet.png"))
    let extras = url.appendingPathComponent("extras", isDirectory: true)
    try FileManager.default.createDirectory(at: extras, withIntermediateDirectories: true)
    try Data("original-orbit-note".utf8).write(to: extras.appendingPathComponent("keep.txt"))
    return url
}

private func loadedPack(id: String, directoryName: String, url: URL, displayName: String) -> LoadedPetPack {
    let image = makeImage()
    let manifest = PetManifest(
        id: id,
        displayName: displayName,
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

private func createBot(slug: String, displayName: String, color: String, in botsDir: URL) throws {
    let dir = botsDir.appendingPathComponent(slug, isDirectory: true)
    try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
    )
    let json = "{\"id\":\"\(slug)\",\"name\":\"\(displayName)\",\"avatarColor\":\"\(color)\"}\n"
    try Data(json.utf8).write(to: dir.appendingPathComponent("bot.json"))
}

@MainActor
private func makeSnapshot(
    nowMs: Int64,
    language: StageLanguage,
    namedBots: [NamedBotSnapshot],
    includeOrca: Bool
) -> Snapshot {
    var harnesses: [HarnessSnapshot] = []
    for harness in HarnessID.sevenTools {
        let isCodex = harness == .codex
        harnesses.append(
            HarnessSnapshot(
                harness: harness,
                detected: isCodex,
                connection: HarnessConnectionSnapshot(
                    state: .notConnected,
                    hookWrittenAtMs: nil,
                    lastHandshakeAtMs: nil,
                    lastEventAtMs: nil
                ),
                assignedPetPackId: harness.rawValue,
                assignedPetName: harness.displayName,
                isProcedural: true
            )
        )
    }
    if includeOrca {
        harnesses.append(
            HarnessSnapshot(
                harness: .orca,
                detected: true,
                connection: HarnessConnectionSnapshot(
                    state: .connected,
                    connectionId: "conn-fixture",
                    hookWrittenAtMs: nowMs - 2_000,
                    lastHandshakeAtMs: nowMs - 1_000,
                    lastEventAtMs: nowMs - 500
                ),
                namedBots: namedBots,
                assignedPetPackId: "orbit-pack",
                assignedPetName: "Orbit Pack",
                isProcedural: false
            )
        )
    }
    return Snapshot(
        generatedAtMs: nowMs,
        runtimeState: .running,
        visible: true,
        visibilityReason: "fixture",
        language: language,
        harnesses: harnesses,
        orcaSplitNamedBots: true,
        diagnostics: DiagnosticsSummary(
            port: 29884,
            tokenHealth: .ok,
            uptimeSec: 12,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
    )
}

private func savePNG(_ data: Data, name: String, in directory: URL) throws {
    try data.write(to: directory.appendingPathComponent(name))
}

@main
struct SettingsFixtureHarness {
    @MainActor
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let isoHome = URL(fileURLWithPath: env["HOME"] ?? "", isDirectory: true)
        let tmp = URL(fileURLWithPath: env["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true)
        let tempPrefixes = ["/tmp/", "/private/tmp/", FileManager.default.temporaryDirectory.path]
        guard tempPrefixes.contains(where: { isoHome.path.hasPrefix($0) }),
              tempPrefixes.contains(where: { tmp.path.hasPrefix($0) }) else {
            throw HarnessError.failed("refusing to run: HOME/TMPDIR are not isolated temporary directories")
        }
        let evidenceDir = URL(fileURLWithPath: env["EVIDENCE_DIR"] ?? tmp.appendingPathComponent("evidence").path, isDirectory: true)
        try FileManager.default.createDirectory(at: evidenceDir, withIntermediateDirectories: true)

        let root = tmp.appendingPathComponent("stage-fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
        let external = root.appendingPathComponent("external-pets", isDirectory: true)
        let bots = home.appendingPathComponent(".orca/bots", isDirectory: true)
        for dir in [home, managed, external, bots] {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
        guard managed.path.hasPrefix(root.path),
              bots.path.hasPrefix(root.path),
              external.path.hasPrefix(root.path) else {
            throw HarnessError.failed("fixture paths escaped the isolated temp root")
        }

        // Synthetic 50-bot roster; only public minimal fields are written.
        let colors = ["#6C9BD2", "#68AD7D", "#DC8464", "#8D7AC4", "#58A8A8"]
        for i in 0..<50 {
            try createBot(
                slug: String(format: "synthetic-%02d", i),
                displayName: String(format: "Synthetic Bot %02d", i),
                color: colors[i % colors.count],
                in: bots
            )
        }
        try createBot(slug: "offline-bot", displayName: "Offline Bot", color: "#6C9BD2", in: bots)

        var packs: [LoadedPetPack] = []
        let orbitURL = try createPackDir(at: managed.appendingPathComponent("orbit-pack", isDirectory: true), id: "orbit-pack", displayName: "Orbit Pack")
        packs.append(loadedPack(id: "orbit-pack", directoryName: "orbit-pack", url: orbitURL, displayName: "Orbit Pack"))
        let otherURL = try createPackDir(at: managed.appendingPathComponent("other-pack", isDirectory: true), id: "other-pack", displayName: "Other Pack")
        packs.append(loadedPack(id: "other-pack", directoryName: "other-pack", url: otherURL, displayName: "Other Pack"))
        for i in 0..<10 {
            let id = String(format: "studio-pack-%02d", i)
            let url = try createPackDir(
                at: managed.appendingPathComponent(id, isDirectory: true),
                id: id,
                displayName: String(format: "Studio Pack %02d — Long Display Name", i)
            )
            packs.append(loadedPack(id: id, directoryName: id, url: url, displayName: String(format: "Studio Pack %02d — Long Display Name", i)))
        }
        let externalURL = try createPackDir(at: external.appendingPathComponent("external-pack", isDirectory: true), id: "external-pack", displayName: "External Pack")
        packs.append(loadedPack(id: "external-pack", directoryName: "external-pack", url: externalURL, displayName: "External Pack"))

        let config = StageConfig(
            languageOverride: .en,
            petsDirs: [managed.path],
            botPets: [
                "codex": "orbit-pack",
                "orca:offline-bot": "orbit-pack",
                "orca:external-bot": "external-pack",
                "orca:other": "other-pack"
            ]
        )
        let configURL = home.appendingPathComponent(".config/orca-pet-stage/config.json")
        let store = ConfigStore(fileURL: configURL, orcaBotsDirectory: bots)
        _ = try store.write(config)
        let resolver = PetResolver(
            discovery: PetDiscoveryResult(
                packs: packs,
                scannedDirectories: [managed.path, external.path],
                errors: [:]
            )
        )
        let registry = BotRegistry(botsDirectory: bots)
        let fakeTrash = try FakeTrash(root: root)
        let configChanges = LockedCounter()
        let discoveryChanges = LockedCounter()

        let nowMs: Int64 = 1_766_180_000_000
        let namedBots: [NamedBotSnapshot] = (0..<50).map { i in
            NamedBotSnapshot(
                botId: String(format: "synthetic-%02d", i),
                displayName: String(format: "Synthetic Bot %02d", i),
                accentColorHex: colors[i % colors.count],
                urgency: .idle,
                badgeCount: 0,
                assignedPetPackId: "orbit-pack",
                assignedPetName: "Orbit Pack",
                isProcedural: false
            )
        }
        let connectedSnapshot = makeSnapshot(
            nowMs: nowMs,
            language: .en,
            namedBots: namedBots,
            includeOrca: true
        )
        let snapshotBox = LockedBox<Snapshot>(connectedSnapshot)
        let deps = SettingsDependencies(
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
            orcaAppInstalledProvider: { true },
            snapshotProvider: { snapshotBox.get() },
            nowMs: { nowMs },
            onConfigDidChange: { _, _ in configChanges.increment() },
            managedPetsDirectory: managed,
            trashItem: { url in try fakeTrash.move(url) },
            onPetDiscoveryDidChange: { discoveryChanges.increment() }
        )
        let model = SettingsModel(dependencies: deps)
        model.openWindowState(tab: .pets, focusHarness: nil)

        let sizeWide = CGSize(width: 760, height: 620)
        let sizeNarrow = CGSize(width: 480, height: 420)
        func render(_ tab: SettingsTab, _ appearance: NSAppearance.Name, _ size: CGSize, _ name: String) throws {
            model.dispatch(.selectTab(tab))
            guard let data = SettingsOffscreenRenderer.renderPNG(
                model: model,
                tab: tab,
                appearance: appearance,
                size: size
            ) else {
                throw HarnessError.failed("failed to render \(name)")
            }
            try savePNG(data, name: name, in: evidenceDir)
        }

        try render(.pets, .aqua, sizeWide, "pets-orca-light-760x620.png")
        try render(.pets, .darkAqua, sizeWide, "pets-orca-dark-760x620.png")
        try render(.pets, .aqua, sizeNarrow, "pets-orca-light-480x420.png")
        try render(.advanced, .aqua, sizeWide, "advanced-expanded-light-760x620.png")
        model.dispatch(.toggleManagedPacksExpanded)
        try render(.advanced, .aqua, sizeWide, "advanced-collapsed-light-760x620.png")
        model.dispatch(.toggleManagedPacksExpanded)
        model.dispatch(.toggleOrcaExpanded)
        try render(.pets, .aqua, sizeWide, "pets-orca-collapsed-light-760x620.png")
        model.dispatch(.toggleOrcaExpanded)

        // Onboarding / empty state on a second isolated model sharing the same safe fixture.
        let onboardingSnapshot = makeSnapshot(nowMs: nowMs, language: .en, namedBots: [], includeOrca: false)
        snapshotBox.set(onboardingSnapshot)
        let emptyRoot = root.appendingPathComponent("empty-fixture", isDirectory: true)
        let emptyBots = emptyRoot.appendingPathComponent("bots", isDirectory: true)
        try FileManager.default.createDirectory(
            at: emptyBots,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let emptyStore = ConfigStore(
            fileURL: emptyRoot.appendingPathComponent("config.json"),
            orcaBotsDirectory: emptyBots
        )
        _ = try emptyStore.write(StageConfig(languageOverride: .en))
        let onboardingDeps = SettingsDependencies(
            configStore: emptyStore,
            hookInstaller: HookInstaller(
                config: HookInstallerConfig(
                    homeURL: home,
                    requireInstalledHelper: false,
                    persistConnectionState: false
                )
            ),
            trustStore: InMemoryTTSCommandTrustStore(),
            petResolver: PetResolver(discovery: PetDiscoveryResult(packs: [], scannedDirectories: [], errors: [:])),
            botRegistry: BotRegistry(botsDirectory: emptyBots),
            launchAtLogin: NoOpLaunchAtLoginController(),
            appIconProvider: NoOpHarnessAppIconProvider(),
            orcaAppInstalledProvider: { false },
            snapshotProvider: { onboardingSnapshot },
            nowMs: { nowMs },
            managedPetsDirectory: managed,
            trashItem: { url in try fakeTrash.move(url) }
        )
        let onboardingModel = SettingsModel(dependencies: onboardingDeps)
        onboardingModel.openWindowState(tab: .pets, focusHarness: nil)
        try renderOnboarding(
            onboardingModel: onboardingModel,
            tab: .pets,
            appearance: .aqua,
            size: sizeNarrow,
            name: "onboarding-light-480x420.png",
            in: evidenceDir
        )

        // Small read-only / ambiguous-binding fixture so those rows are visible without scrolling.
        let smallRoot = root.appendingPathComponent("small-fixture", isDirectory: true)
        let smallManaged = smallRoot.appendingPathComponent("managed", isDirectory: true)
        let smallExternal = smallRoot.appendingPathComponent("external", isDirectory: true)
        let smallBots = smallRoot.appendingPathComponent("bots", isDirectory: true)
        for dir in [smallManaged, smallExternal, smallBots] {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
        let smallManagedURL = try createPackDir(
            at: smallManaged.appendingPathComponent("small-managed", isDirectory: true),
            id: "small-managed",
            displayName: "Only Managed"
        )
        let smallExternalURL = try createPackDir(
            at: smallExternal.appendingPathComponent("small-external", isDirectory: true),
            id: "small-external",
            displayName: "External Read Only"
        )
        let duplicateManagedURL = try createPackDir(
            at: smallManaged.appendingPathComponent("dup-managed", isDirectory: true),
            id: "dup",
            displayName: "Ambiguous Managed"
        )
        let duplicateExternalURL = try createPackDir(
            at: smallExternal.appendingPathComponent("dup-external", isDirectory: true),
            id: "dup",
            displayName: "Ambiguous External"
        )
        let smallPacks = [
            loadedPack(id: "small-managed", directoryName: "small-managed", url: smallManagedURL, displayName: "Only Managed"),
            loadedPack(id: "small-external", directoryName: "small-external", url: smallExternalURL, displayName: "External Read Only"),
            loadedPack(id: "dup", directoryName: "dup-managed", url: duplicateManagedURL, displayName: "Ambiguous Managed"),
            loadedPack(id: "dup", directoryName: "dup-external", url: duplicateExternalURL, displayName: "Ambiguous External")
        ]
        let smallStore = ConfigStore(
            fileURL: smallRoot.appendingPathComponent("config.json"),
            orcaBotsDirectory: smallBots
        )
        _ = try smallStore.write(StageConfig(
            languageOverride: .en,
            petsDirs: [smallManaged.path],
            botPets: ["orca:dup-bot": "dup"]
        ))
        let smallDeps = SettingsDependencies(
            configStore: smallStore,
            hookInstaller: HookInstaller(
                config: HookInstallerConfig(
                    homeURL: smallRoot,
                    requireInstalledHelper: false,
                    persistConnectionState: false
                )
            ),
            trustStore: InMemoryTTSCommandTrustStore(),
            petResolver: PetResolver(
                discovery: PetDiscoveryResult(
                    packs: smallPacks,
                    scannedDirectories: [smallManaged.path, smallExternal.path],
                    errors: [:]
                )
            ),
            botRegistry: BotRegistry(botsDirectory: smallBots),
            launchAtLogin: NoOpLaunchAtLoginController(),
            appIconProvider: NoOpHarnessAppIconProvider(),
            orcaAppInstalledProvider: { false },
            snapshotProvider: { nil },
            nowMs: { nowMs },
            managedPetsDirectory: smallManaged,
            trashItem: { url in try fakeTrash.move(url) }
        )
        let smallModel = SettingsModel(dependencies: smallDeps)
        smallModel.openWindowState(tab: .advanced, focusHarness: nil)
        guard let ambiguous = smallModel.state.managedPetPacks.first(where: {
            $0.hasAmbiguousBindings && $0.originKind == .managedUserImported
        }) else { throw HarnessError.failed("missing ambiguous managed fixture") }
        smallModel.dispatch(.selectManagedPack(ambiguous.stableID))
        try renderOnboarding(
            onboardingModel: smallModel,
            tab: .advanced,
            appearance: .aqua,
            size: sizeWide,
            name: "advanced-readonly-ambiguous-760x620.png",
            in: evidenceDir
        )

        // End-to-end SettingsModel delete flow with fake Trash and exact bindings.
        model.dispatch(.selectTab(.advanced))
        guard let orbitRow = model.state.managedPetPacks.first(where: { $0.id == "orbit-pack" }) else {
            throw HarnessError.failed("orbit-pack row missing")
        }
        guard let externalRow = model.state.managedPetPacks.first(where: { $0.id == "external-pack" }) else {
            throw HarnessError.failed("external-pack row missing")
        }
        guard orbitRow.isDeletable, !orbitRow.hasAmbiguousBindings else {
            throw HarnessError.failed("orbit-pack should be deletable")
        }
        guard !externalRow.isDeletable else {
            throw HarnessError.failed("external-pack must stay read-only")
        }
        guard Set(orbitRow.boundBotNames) == ["Codex", "Offline Bot"] else {
            throw HarnessError.failed("unexpected orbit bindings: \(orbitRow.boundBotNames)")
        }

        model.dispatch(.selectManagedPack(orbitRow.stableID))
        model.refresh()
        guard model.state.selectedPackID == orbitRow.stableID else {
            throw HarnessError.failed("selection lost on refresh")
        }
        try render(.advanced, .darkAqua, sizeWide, "advanced-selected-dark-760x620.png")

        // Cancel must leave files/config untouched.
        model.requestDeletePetPack(orbitRow)
        guard model.state.pendingDeletePack?.stableID == orbitRow.stableID else {
            throw HarnessError.failed("request did not select exact stable row")
        }
        model.cancelDeletePetPack()
        guard model.state.pendingDeletePack == nil,
              fakeTrash.movedCount == 0,
              FileManager.default.fileExists(atPath: orbitURL.path),
              store.loadResult().config.botPets["codex"] == "orbit-pack" else {
            throw HarnessError.failed("cancel had side effects")
        }

        model.requestDeletePetPack(orbitRow)
        model.confirmAndDeletePetPack(orbitRow)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let stillDeleting = model.state.isDeletingPetPack
            let pending = model.state.pendingDeletePack
            let rowStillListed = model.state.managedPetPacks.contains { $0.stableID == orbitRow.stableID }
            if !stillDeleting && pending == nil && !rowStillListed { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard !model.state.isDeletingPetPack,
              model.state.pendingDeletePack == nil,
              model.state.selectedPackID == nil,
              !model.state.managedPetPacks.contains(where: { $0.stableID == orbitRow.stableID }) else {
            throw HarnessError.failed("delete flow did not finish; actionError=\(model.state.actionErrorMessage ?? "nil")")
        }
        guard fakeTrash.movedCount == 1,
              !FileManager.default.fileExists(atPath: orbitURL.path),
              let trashed = fakeTrash.movedURLs.first,
              FileManager.default.fileExists(atPath: trashed.appendingPathComponent("extras/keep.txt").path) else {
            throw HarnessError.failed("fake Trash did not receive the whole pack")
        }
        let reloaded = store.loadResult().config
        guard reloaded.botPets["codex"] == nil,
              reloaded.botPets["orca:offline-bot"] == nil,
              reloaded.botPets["orca:external-bot"] == "external-pack",
              reloaded.botPets["orca:other"] == "other-pack",
              FileManager.default.fileExists(atPath: externalURL.appendingPathComponent("pet.json").path) else {
            throw HarnessError.failed("binding cleanup or read-only preservation failed")
        }
        guard configChanges.value >= 1, discoveryChanges.value >= 1 else {
            throw HarnessError.failed("config/discovery callbacks were not invoked")
        }

        // Collapse state survives a refresh.
        model.dispatch(.toggleOrcaExpanded)
        model.dispatch(.toggleManagedPacksExpanded)
        guard model.state.orcaExpanded == false, model.state.managedPacksExpanded == false else {
            throw HarnessError.failed("collapse toggles did not apply")
        }
        model.refresh()
        guard model.state.orcaExpanded == false, model.state.managedPacksExpanded == false else {
            throw HarnessError.failed("collapse state did not survive refresh")
        }

        let summary: [String: Any] = [
            "isolatedRoot": root.path,
            "hermeticChecks": [
                "HOME": isoHome.path,
                "TMPDIR": tmp.path,
                "managedRoot": managed.path,
                "configPath": configURL.path,
                "botsDir": bots.path,
                "fakeTrash": fakeTrash.directory.path
            ],
            "deleteFlow": [
                "movedToFakeTrash": fakeTrash.movedCount,
                "trashedPath": fakeTrash.movedURLs.first?.path ?? "",
                "clearedCodex": reloaded.botPets["codex"] == nil,
                "clearedOfflineBot": reloaded.botPets["orca:offline-bot"] == nil,
                "preservedExternalBot": reloaded.botPets["orca:external-bot"] == "external-pack",
                "preservedOther": reloaded.botPets["orca:other"] == "other-pack",
                "externalPackIntact": FileManager.default.fileExists(atPath: externalURL.appendingPathComponent("pet.json").path),
                "configCallbacks": configChanges.value,
                "discoveryCallbacks": discoveryChanges.value
            ],
            "ui": [
                "collapsePersistsAcrossRefresh": true,
                "readOnlyExternalRow": !externalRow.isDeletable,
                "screenshots": [
                    "pets-orca-light-760x620.png",
                    "pets-orca-dark-760x620.png",
                    "pets-orca-light-480x420.png",
                    "advanced-expanded-light-760x620.png",
                    "advanced-selected-dark-760x620.png",
                    "advanced-collapsed-light-760x620.png",
                    "pets-orca-collapsed-light-760x620.png",
                    "onboarding-light-480x420.png",
                    "advanced-readonly-ambiguous-760x620.png"
                ]
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        try jsonData.write(to: evidenceDir.appendingPathComponent("e2e-summary.json"))
        print("E2E_OK \(evidenceDir.path)")
    }

    @MainActor
    private static func renderOnboarding(
        onboardingModel: SettingsModel,
        tab: SettingsTab,
        appearance: NSAppearance.Name,
        size: CGSize,
        name: String,
        in directory: URL
    ) throws {
        onboardingModel.dispatch(.selectTab(tab))
        guard let data = SettingsOffscreenRenderer.renderPNG(
            model: onboardingModel,
            tab: tab,
            appearance: appearance,
            size: size
        ) else {
            throw HarnessError.failed("failed onboarding render")
        }
        try data.write(to: directory.appendingPathComponent(name))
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
