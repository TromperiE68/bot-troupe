import AppKit
import CoreGraphics
import Darwin
import Foundation
import OrcaPetStageCore

private struct SampleStats {
    let count: Int
    let medianMs: Double
    let p95Ms: Double
    let maxMs: Double
}

private func stats(_ samples: [Double]) -> SampleStats {
    let sorted = samples.sorted()
    guard !sorted.isEmpty else { return SampleStats(count: 0, medianMs: 0, p95Ms: 0, maxMs: 0) }
    let median = sorted[sorted.count / 2]
    let p95Index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
    return SampleStats(count: sorted.count, medianMs: median, p95Ms: sorted[p95Index], maxMs: sorted.last ?? 0)
}

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
    let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
    return user + system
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

@main
struct SettingsSyncBench {
    @MainActor
    static func main() {
        let env = ProcessInfo.processInfo.environment
        let tempRoot = env["TMPDIR"] ?? NSTemporaryDirectory()
        let base = URL(fileURLWithPath: tempRoot, isDirectory: true)
            .appendingPathComponent("stage-perf-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        defer { try? FileManager.default.removeItem(at: base) }

        let packCounts = [0, 50, 200]
        let botCount = 50
        let openIterations = 20
        let refreshIterations = 40
        let collapseIterations = 25
        let expandedRenderIterations = 25
        var results: [[String: Any]] = []

        for packCount in packCounts {
            let root = base.appendingPathComponent("n\(packCount)", isDirectory: true)
            let home = root.appendingPathComponent("home", isDirectory: true)
            let managed = home.appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
            let bots = root.appendingPathComponent("bots", isDirectory: true)
            let configURL = root.appendingPathComponent("config.json")
            try! FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
            try! FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])

            for i in 0..<botCount {
                let b = bots.appendingPathComponent(String(format: "bench-bot-%02d", i), isDirectory: true)
                try! FileManager.default.createDirectory(at: b, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
                let json = "{\"id\":\"bench-bot-\(i)\",\"name\":\"Bench Bot \(i)\",\"avatarColor\":\"#6C9BD2\"}\n"
                try! Data(json.utf8).write(to: b.appendingPathComponent("bot.json"))
            }

            let tiny = makeTinyImage()
            var packs: [LoadedPetPack] = []
            for i in 0..<packCount {
                let dirName = String(format: "bench-pack-%03d", i)
                let dir = managed.appendingPathComponent(dirName, isDirectory: true)
                try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
                let id = "bench-pack-\(i)"
                let manifestJSON = "{\"id\":\"\(id)\",\"displayName\":\"Bench Pack \(i)\",\"spritesheetPath\":\"spritesheet.png\",\"frame\":{\"width\":1,\"height\":1},\"animations\":{\"idle\":{\"row\":0,\"frames\":1}}}\n"
                try! Data(manifestJSON.utf8).write(to: dir.appendingPathComponent("pet.json"))
                try! Data([0x89, 0x50, 0x4e, 0x47]).write(to: dir.appendingPathComponent("spritesheet.png"))
                let manifest = PetManifest(
                    id: id,
                    displayName: "Bench Pack \(i)",
                    spritesheetPath: "spritesheet.png",
                    frame: PetFrameSize(width: 1, height: 1),
                    animations: ["idle": PetAnimationSpec(row: 0, frames: 1)]
                )
                packs.append(LoadedPetPack(
                    id: id,
                    directoryName: dirName,
                    bundlePath: dir.path,
                    source: .userDirectory,
                    manifest: manifest,
                    sheet: tiny,
                    framesByAnimation: [.idle: [tiny]],
                    durationsByAnimation: [.idle: [0.2]]
                ))
            }
            let discovery = PetDiscoveryResult(packs: packs, scannedDirectories: [managed.path], errors: [:])
            let resolver = PetResolver(discovery: discovery)
            let registry = BotRegistry(botsDirectory: bots)
            let store = ConfigStore(fileURL: configURL, orcaBotsDirectory: bots)
            let cfg = StageConfig(languageOverride: .en, petsDirs: [managed.path])
            _ = try? store.write(cfg)

            let deps = SettingsDependencies(
                configStore: store,
                hookInstaller: HookInstaller(config: HookInstallerConfig(homeURL: home, requireInstalledHelper: false, persistConnectionState: false)),
                trustStore: InMemoryTTSCommandTrustStore(),
                petResolver: resolver,
                botRegistry: registry,
                launchAtLogin: NoOpLaunchAtLoginController(),
                appIconProvider: NoOpHarnessAppIconProvider(),
                orcaAppInstalledProvider: { false },
                snapshotProvider: { nil },
                nowMs: { 1_000 },
                managedPetsDirectory: managed
            )
            let model = SettingsModel(dependencies: deps)
            model.openWindowState(tab: .pets)
            model.dispatch(.setOrcaSplitNamedBots(false))

            let petSize = CGSize(width: 760, height: 620)
            _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .pets, size: petSize)
            _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .advanced, size: petSize)
            model.refresh()

            var openSamples: [Double] = []
            var refreshSamples: [Double] = []
            var collapseOrcaSamples: [Double] = []
            var collapseAdvancedSamples: [Double] = []
            var expandedAdvancedSamples: [Double] = []
            let startCPU = cpuSeconds()
            func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0 }

            for _ in 0..<openIterations {
                let t0 = now()
                model.openWindowState(tab: .pets)
                _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .pets, size: petSize)
                openSamples.append(now() - t0)
            }
            for _ in 0..<refreshIterations {
                let t0 = now()
                model.refresh()
                refreshSamples.append(now() - t0)
            }
            for _ in 0..<collapseIterations {
                // Ensure expanded immediately before measuring an actual collapse + render.
                if !model.state.orcaExpanded { model.dispatch(.toggleOrcaExpanded) }
                let t0 = now()
                model.dispatch(.toggleOrcaExpanded)
                _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .pets, size: petSize)
                collapseOrcaSamples.append(now() - t0)
                model.dispatch(.toggleOrcaExpanded)
            }
            for _ in 0..<collapseIterations {
                if !model.state.managedPacksExpanded { model.dispatch(.toggleManagedPacksExpanded) }
                let t0 = now()
                model.dispatch(.toggleManagedPacksExpanded)
                _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .advanced, size: petSize)
                collapseAdvancedSamples.append(now() - t0)
                model.dispatch(.toggleManagedPacksExpanded)
            }
            for _ in 0..<expandedRenderIterations {
                let t0 = now()
                _ = SettingsOffscreenRenderer.renderPNG(model: model, tab: .advanced, size: petSize)
                expandedAdvancedSamples.append(now() - t0)
            }
            let batchCPU = cpuSeconds() - startCPU

            let open = stats(openSamples)
            let refresh = stats(refreshSamples)
            let collapseOrca = stats(collapseOrcaSamples)
            let collapseAdvanced = stats(collapseAdvancedSamples)
            let expandedAdvanced = stats(expandedAdvancedSamples)
            results.append([
                "packs": packCount,
                "bots": botCount,
                "iterations": [
                    "open": openIterations,
                    "refresh": refreshIterations,
                    "collapse": collapseIterations,
                    "expandedAdvanced": expandedRenderIterations
                ],
                "openPetsMs": ["n": open.count, "median": open.medianMs, "p95": open.p95Ms, "max": open.maxMs],
                "refreshMs": ["n": refresh.count, "median": refresh.medianMs, "p95": refresh.p95Ms, "max": refresh.maxMs],
                "collapseOrcaPetsMs": ["n": collapseOrca.count, "median": collapseOrca.medianMs, "p95": collapseOrca.p95Ms, "max": collapseOrca.maxMs],
                "collapseAdvancedMs": ["n": collapseAdvanced.count, "median": collapseAdvanced.medianMs, "p95": collapseAdvanced.p95Ms, "max": collapseAdvanced.maxMs],
                "renderAdvancedExpandedMs": ["n": expandedAdvanced.count, "median": expandedAdvanced.medianMs, "p95": expandedAdvanced.p95Ms, "max": expandedAdvanced.maxMs],
                "batchCPUSeconds": batchCPU
            ])
            print("done packs=\(packCount) openP95=\(String(format: "%.2f", open.p95Ms))ms refreshP95=\(String(format: "%.2f", refresh.p95Ms))ms collapseOrcaP95=\(String(format: "%.2f", collapseOrca.p95Ms))ms collapseAdvancedP95=\(String(format: "%.2f", collapseAdvanced.p95Ms))ms expandedAdvancedP95=\(String(format: "%.2f", expandedAdvanced.p95Ms))ms cpu=\(String(format: "%.2f", batchCPU))s")
        }

        let payload: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "mode": "post",
            "results": results
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print("JSON_BEGIN")
            print(text)
            print("JSON_END")
            if let out = env["BENCH_OUT"] {
                try? text.write(toFile: out, atomically: true, encoding: .utf8)
            }
        }
    }
}
