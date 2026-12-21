import CoreGraphics
import Darwin
import Foundation
import ImageIO

public enum PetAssetSource: Equatable, Sendable {
    case preinstalled(HarnessID)
    case preinstalledModel(assetId: String)
    case userDirectory
    case explicitPath
    case procedural(HarnessID?)

    public var isPreinstalled: Bool {
        switch self {
        case .preinstalled, .preinstalledModel:
            return true
        case .userDirectory, .explicitPath, .procedural:
            return false
        }
    }

    public var isPreinstalledModel: Bool {
        if case .preinstalledModel = self { return true }
        return false
    }

    public var preinstalledHarness: HarnessID? {
        if case .preinstalled(let harness) = self { return harness }
        return nil
    }

    public var modelAssetId: String? {
        if case .preinstalledModel(let assetId) = self { return assetId }
        return nil
    }
}

public enum PetAnimationName: String, CaseIterable, Codable, Hashable, Sendable {
    case idle = "idle"
    case runningRight = "running-right"
    case runningLeft = "running-left"
    case waving = "waving"
    case jumping = "jumping"
    case failed = "failed"
    case waiting = "waiting"
    case running = "running"
    case review = "review"

    public var expectedRow: Int {
        switch self {
        case .idle: return 0
        case .runningRight: return 1
        case .runningLeft: return 2
        case .waving: return 3
        case .jumping: return 4
        case .failed: return 5
        case .waiting: return 6
        case .running: return 7
        case .review: return 8
        }
    }

    /// True strictly for horizontal locomotion animations (`running-right`, `running-left`),
    /// keeping walking sprites isolated from static office/work poses (`running`, `coding`, etc.).
    public var isLocomotion: Bool {
        self == .runningRight || self == .runningLeft
    }

    /// True for stationary desk/office states separate from horizontal running locomotion.
    public var isStaticOfficePose: Bool {
        self == .idle || self == .waiting || self == .running || self == .review
    }
}

public struct PetNativeRowSpec: Equatable, Sendable {
    public let row: Int
    public let key: String
    public let frameCount: Int
    public let isExtended: Bool

    public init(row: Int, key: String, frameCount: Int, isExtended: Bool) {
        self.row = row
        self.key = key
        self.frameCount = frameCount
        self.isExtended = isExtended
    }
}

public struct PetFrameSize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct PetAnimationSpec: Codable, Equatable, Sendable {
    public let row: Int
    public let frames: Int
    public let frameDurationsMs: [Int]?

    public init(row: Int, frames: Int, frameDurationsMs: [Int]? = nil) {
        self.row = row
        self.frames = frames
        self.frameDurationsMs = frameDurationsMs
    }
}

/// Optional provenance and palette metadata inside `pet.json`.
/// Unknown or malformed optional color fields are rejected safely without failing legacy packs.
public struct PetManifestMetadata: Codable, Equatable, Sendable {
    public let harness: String?
    public let integrationKey: String?
    public let logicalFrame: PetFrameSize?
    public let pixelScale: Int?
    public let outlineColor: String?
    public let accentColor: String?
    public let primaryColor: String?

    public init(
        harness: String? = nil,
        integrationKey: String? = nil,
        logicalFrame: PetFrameSize? = nil,
        pixelScale: Int? = nil,
        outlineColor: String? = nil,
        accentColor: String? = nil,
        primaryColor: String? = nil
    ) {
        self.harness = harness
        self.integrationKey = integrationKey
        self.logicalFrame = logicalFrame
        self.pixelScale = pixelScale
        self.outlineColor = outlineColor
        self.accentColor = accentColor
        self.primaryColor = primaryColor
    }

    public var validOutlineColorHex: String? {
        outlineColor.flatMap { BotRGB(hexString: $0)?.hexString }
    }

    public var validAccentColorHex: String? {
        if let accent = accentColor.flatMap({ BotRGB(hexString: $0)?.hexString }) {
            return accent
        }
        return primaryColor.flatMap { BotRGB(hexString: $0)?.hexString }
    }
}

public struct PetManifest: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let description: String?
    public let spritesheetPath: String
    public let frame: PetFrameSize
    public let fps: Double?
    public let defaultAnimation: String?
    public let animations: [String: PetAnimationSpec]
    public let metadata: PetManifestMetadata?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case description
        case spritesheetPath
        case frame
        case fps
        case defaultAnimation
        case animations
        case metadata
    }

    public init(
        id: String,
        displayName: String,
        description: String? = nil,
        spritesheetPath: String,
        frame: PetFrameSize,
        fps: Double? = nil,
        defaultAnimation: String? = "idle",
        animations: [String: PetAnimationSpec],
        metadata: PetManifestMetadata? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.spritesheetPath = spritesheetPath
        self.frame = frame
        self.fps = fps
        self.defaultAnimation = defaultAnimation
        self.animations = animations
        self.metadata = metadata
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.spritesheetPath = try container.decode(String.self, forKey: .spritesheetPath)
        self.frame = try container.decode(PetFrameSize.self, forKey: .frame)
        self.fps = try container.decodeIfPresent(Double.self, forKey: .fps)
        self.defaultAnimation = try container.decodeIfPresent(String.self, forKey: .defaultAnimation)
        self.animations = try container.decode([String: PetAnimationSpec].self, forKey: .animations)
        // Optional metadata must never break decoding of legacy manifests carrying non-conforming extras.
        self.metadata = try? container.decodeIfPresent(PetManifestMetadata.self, forKey: .metadata)
    }
}

public final class LoadedPetPack: @unchecked Sendable {
    public let id: String
    public let directoryName: String
    public let bundlePath: String
    public let isProcedural: Bool
    public let source: PetAssetSource
    public let manifest: PetManifest
    public let sheet: CGImage
    public let framesByAnimation: [PetAnimationName: [CGImage]]
    public let durationsByAnimation: [PetAnimationName: [Double]]
    /// Optional extended animation rows (e.g. `thinking`, `coding`, `asking`, `proud`, `handoff`).
    public let extendedFramesByAnimation: [String: [CGImage]]
    public let extendedDurationsByAnimation: [String: [Double]]

    public var isPreinstalled: Bool { source.isPreinstalled }
    public var isPreinstalledModel: Bool { source.isPreinstalledModel }
    public var preinstalledHarness: HarnessID? { source.preinstalledHarness }
    public var modelAssetId: String? { source.modelAssetId }

    /// Stable identifier for persisting user skin choices (`model:<asset-id>`, `preinstalled:<harness>`, or pack `id`).
    public var selectionId: String {
        switch source {
        case .preinstalledModel(let assetId):
            return "\(PetAssetLoader.modelPackPrefix)\(assetId)"
        case .preinstalled(let harness):
            return "\(PetResolver.preinstalledPrefix)\(harness.rawValue)"
        case .userDirectory, .explicitPath, .procedural:
            return id
        }
    }

    public var validAccentColorHex: String? { manifest.metadata?.validAccentColorHex }
    public var validOutlineColorHex: String? { manifest.metadata?.validOutlineColorHex }

    public var totalFrameCount: Int {
        framesByAnimation.values.reduce(0) { $0 + $1.count }
            + extendedFramesByAnimation.values.reduce(0) { $0 + $1.count }
    }

    public init(
        id: String,
        directoryName: String,
        bundlePath: String,
        isProcedural: Bool = false,
        source: PetAssetSource? = nil,
        manifest: PetManifest,
        sheet: CGImage,
        framesByAnimation: [PetAnimationName: [CGImage]],
        durationsByAnimation: [PetAnimationName: [Double]],
        extendedFramesByAnimation: [String: [CGImage]] = [:],
        extendedDurationsByAnimation: [String: [Double]] = [:]
    ) {
        self.id = id
        self.directoryName = directoryName
        self.bundlePath = bundlePath
        self.isProcedural = isProcedural
        self.source = source ?? (isProcedural ? .procedural(nil) : .userDirectory)
        self.manifest = manifest
        self.sheet = sheet
        self.framesByAnimation = framesByAnimation
        self.durationsByAnimation = durationsByAnimation
        self.extendedFramesByAnimation = extendedFramesByAnimation
        self.extendedDurationsByAnimation = extendedDurationsByAnimation
    }

    public func hasExtendedAnimation(_ rawKey: String?) -> Bool {
        guard let key = PetAssetLoader.normalizeExtendedAnimationKey(rawKey) else { return false }
        return extendedFramesByAnimation[key]?.isEmpty == false
    }

    public func frame(for animation: PetAnimationName, index: Int) -> CGImage? {
        frame(for: animation, preferredExtendedKey: nil, index: index).image
    }

    public func frame(
        for animation: PetAnimationName,
        preferredExtendedKey: String?,
        index: Int
    ) -> (image: CGImage?, usedExtended: Bool) {
        // Keep horizontal locomotion sprites strictly separated from static office extended poses.
        if !animation.isLocomotion,
           let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey) {
            if let ext = extendedFramesByAnimation[key], !ext.isEmpty {
                let safeIndex = ((index % ext.count) + ext.count) % ext.count
                return (ext[safeIndex], true)
            }
            if key == "collab", let handoff = extendedFramesByAnimation["handoff"], !handoff.isEmpty {
                let safeIndex = ((index % handoff.count) + handoff.count) % handoff.count
                return (handoff[safeIndex], true)
            }
            if let fallbackBase = PetAssetLoader.extendedAliasBaseFallback(for: key),
               let fallbackFrames = framesByAnimation[fallbackBase], !fallbackFrames.isEmpty {
                let safeIndex = ((index % fallbackFrames.count) + fallbackFrames.count) % fallbackFrames.count
                return (fallbackFrames[safeIndex], false)
            }
        }
        if let list = framesByAnimation[animation], !list.isEmpty {
            let safeIndex = ((index % list.count) + list.count) % list.count
            return (list[safeIndex], false)
        }
        if let idle = framesByAnimation[.idle], !idle.isEmpty {
            let safeIndex = ((index % idle.count) + idle.count) % idle.count
            return (idle[safeIndex], false)
        }
        return (framesByAnimation.values.first?.first, false)
    }

    public func durations(for animation: PetAnimationName) -> [Double] {
        durations(for: animation, preferredExtendedKey: nil)
    }

    public func durations(for animation: PetAnimationName, preferredExtendedKey: String?) -> [Double] {
        if !animation.isLocomotion,
           let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey) {
            if let ext = extendedDurationsByAnimation[key], !ext.isEmpty {
                return ext
            }
            if key == "collab", let handoff = extendedDurationsByAnimation["handoff"], !handoff.isEmpty {
                return handoff
            }
            if let fallbackBase = PetAssetLoader.extendedAliasBaseFallback(for: key),
               let fallbackDurs = durationsByAnimation[fallbackBase], !fallbackDurs.isEmpty {
                return fallbackDurs
            }
        }
        if let list = durationsByAnimation[animation], !list.isEmpty {
            return list
        }
        return durationsByAnimation[.idle] ?? [0.15]
    }

    public func jsonSummary(sanitized: Bool = false) -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "selectionId": selectionId,
            "displayName": manifest.displayName,
            "display_name": manifest.displayName,
            "directoryName": directoryName,
            "isProcedural": isProcedural,
            "isPreinstalled": isPreinstalled,
            "isPreinstalledModel": isPreinstalledModel,
            "modelAssetId": modelAssetId as Any? ?? NSNull(),
            "preinstalledHarness": preinstalledHarness?.rawValue as Any? ?? NSNull(),
            "frameWidth": manifest.frame.width,
            "frameHeight": manifest.frame.height,
            "accentColor": validAccentColorHex as Any? ?? NSNull(),
            "outlineColor": validOutlineColorHex as Any? ?? NSNull()
        ]
        if !sanitized {
            dict["bundlePath"] = bundlePath
        }
        return dict
    }
}

public struct PetDiscoveryResult: @unchecked Sendable {
    public let packs: [LoadedPetPack]
    public let preinstalledByHarness: [HarnessID: LoadedPetPack]
    /// Dynamically discovered independent LLM/model skin packs keyed by lowercase `<asset-id>`.
    public let modelPacksByAssetId: [String: LoadedPetPack]
    public let scannedDirectories: [String]
    public let errors: [String: String]

    public var loadedCount: Int { packs.count }
    public var preinstalledPacks: [LoadedPetPack] {
        HarnessID.sevenTools.compactMap { preinstalledByHarness[$0] }
    }
    public var modelPacks: [LoadedPetPack] {
        modelPacksByAssetId.keys.sorted().compactMap { modelPacksByAssetId[$0] }
    }
    public var userPacks: [LoadedPetPack] {
        packs.filter { !$0.isPreinstalled && !$0.isProcedural }
    }

    public init(
        packs: [LoadedPetPack],
        preinstalledByHarness: [HarnessID: LoadedPetPack] = [:],
        modelPacksByAssetId: [String: LoadedPetPack] = [:],
        scannedDirectories: [String],
        errors: [String: String]
    ) {
        self.packs = packs
        self.preinstalledByHarness = preinstalledByHarness
        self.modelPacksByAssetId = modelPacksByAssetId
        self.scannedDirectories = scannedDirectories
        self.errors = errors
    }
}

public enum PetAssetLoader {
    public static let nativeLogicalFrameWidth: Int = 64
    public static let nativeLogicalFrameHeight: Int = 70
    public static let nativePixelScale: Int = 3
    public static let nativePhysicalFrameWidth: Int = nativeLogicalFrameWidth * nativePixelScale   // 192
    public static let nativePhysicalFrameHeight: Int = nativeLogicalFrameHeight * nativePixelScale // 210
    public static let nativeGridColumns: Int = 8
    public static let nativeGridRows: Int = 19
    public static let nativeSheetWidth: Int = nativeGridColumns * nativePhysicalFrameWidth         // 1536
    public static let nativeSheetHeight: Int = nativeGridRows * nativePhysicalFrameHeight          // 3990
    public static let nativeTotalFrameCount: Int = 113
    public static let preinstalledDirectoryName: String = "harness-pets"
    public static let preinstalledModelPetsDirectoryName: String = "model-pets"
    public static let modelPackPrefix: String = "model:"
    public static let maxModelAssetIdLength: Int = 64
    public static let maxModelPackScanEntries: Int = 128
    public static let preinstalledManifestFilename: String = "pet.json"
    public static let preinstalledSpritesheetFilename: String = "spritesheet.webp"

    /// Exact 19-row / 113-frame specification aligned with `docs/harness-pets.md`.
    public static let native19RowLayout: [PetNativeRowSpec] = [
        PetNativeRowSpec(row: 0, key: "idle", frameCount: 6, isExtended: false),
        PetNativeRowSpec(row: 1, key: "running-right", frameCount: 8, isExtended: false),
        PetNativeRowSpec(row: 2, key: "running-left", frameCount: 8, isExtended: false),
        PetNativeRowSpec(row: 3, key: "waving", frameCount: 4, isExtended: false),
        PetNativeRowSpec(row: 4, key: "jumping", frameCount: 5, isExtended: false),
        PetNativeRowSpec(row: 5, key: "failed", frameCount: 8, isExtended: false),
        PetNativeRowSpec(row: 6, key: "waiting", frameCount: 6, isExtended: false),
        PetNativeRowSpec(row: 7, key: "running", frameCount: 6, isExtended: false),
        PetNativeRowSpec(row: 8, key: "review", frameCount: 6, isExtended: false),
        PetNativeRowSpec(row: 9, key: "thinking", frameCount: 4, isExtended: true),
        PetNativeRowSpec(row: 10, key: "reading", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 11, key: "coding", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 12, key: "searching", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 13, key: "compacting", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 14, key: "asking", frameCount: 4, isExtended: true),
        PetNativeRowSpec(row: 15, key: "proud", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 16, key: "handoff", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 17, key: "dispatch", frameCount: 6, isExtended: true),
        PetNativeRowSpec(row: 18, key: "worker_done", frameCount: 6, isExtended: true)
    ]

    public static var maxManifestBytes: Int { 262_144 } // 256 KiB
    public static var maxSpritesheetBytes: Int { 16 * 1024 * 1024 } // 16 MiB
    public static let maxFrameDimension: Int = 1024
    public static let maxSpritesheetDimension: Int = 4096
    public static let maxDecodedPixelBytes: Int64 = 32 * 1024 * 1024 // 32 MiB RGBA cap
    public static let maxAnimationRowIndex: Int = 256
    public static let maxFramesPerAnimation: Int = 256
    public static let supportedExtendedAnimationKeys: Set<String> = [
        "thinking", "reading", "coding", "running_cmd", "searching", "compacting", "asking", "proud",
        "handoff", "question", "reply", "dispatch", "worker_done", "collab"
    ]

    public static let reservedPreinstalledIdentifiers: Set<String> = {
        var set: Set<String> = []
        for harness in HarnessID.sevenTools {
            for alias in HarnessIdNormalizer.aliases(for: harness) {
                set.insert(alias.lowercased())
            }
            set.insert("preinstalled:\(harness.rawValue.lowercased())")
        }
        return set
    }()

    public static let reservedModelAssetIdentifiers: Set<String> = {
        var set = reservedPreinstalledIdentifiers
        for harness in [HarnessID.orca, HarnessID.external] {
            for alias in HarnessIdNormalizer.aliases(for: harness) {
                set.insert(alias.lowercased())
            }
        }
        set.insert(BotRegistry.onboardingGuideProfileId.lowercased())
        set.formUnion(["__procedural__", "auto", "none", "null", "undefined", "__none__"])
        return set
    }()

    /// Strict slug validator for independent `model-pets/<asset-id>/` directories and manifest IDs.
    /// Rejects path segments, hidden names, reserved harness IDs/aliases, guide IDs, and selector prefixes.
    public static func isValidModelAssetId(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.count <= maxModelAssetIdLength else {
            return false
        }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix(modelPackPrefix),
              !lower.hasPrefix(PetResolver.preinstalledPrefix),
              !reservedModelAssetIdentifiers.contains(lower),
              !HarnessIdNormalizer.isHarnessOrAlias(lower) else {
            return false
        }
        let scalars = Array(trimmed.unicodeScalars)
        guard let first = scalars.first else { return false }
        let firstOK = (first.value >= 0x30 && first.value <= 0x39)
            || (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
        guard firstOK else { return false }
        return scalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
                || v == 0x5F
        }
    }

    public static func extendedAliasBaseFallback(for normalizedKey: String) -> PetAnimationName? {
        switch normalizedKey {
        case "running_cmd": return .running
        case "question": return .waiting
        case "reply": return .waving
        case "collab": return .waving
        default: return nil
        }
    }

    public static var orcaCustomSidekicksDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/orca/sidekicks/custom", isDirectory: true)
    }

    public static var orcaStampsPetsDirectory: URL {
        BotRegistry.defaultBotsDirectory
            .appendingPathComponent("stamps/pets", isDirectory: true)
    }

    /// Production preinstalled harness root strictly inside `<App>.app/Contents/Resources/harness-pets/`.
    /// Never scans repository checkout paths at runtime.
    public static func preinstalledHarnessPetsDirectory(bundle: Bundle = .main) -> URL? {
        bundle.resourceURL?.appendingPathComponent(preinstalledDirectoryName, isDirectory: true)
    }

    /// Production preinstalled independent model-skin root strictly inside `<App>.app/Contents/Resources/model-pets/`.
    /// Asset IDs under this directory are independent of `HarnessID.integrationKey` and the count is unfixed (0...N).
    public static func preinstalledModelPetsDirectory(bundle: Bundle = .main) -> URL? {
        bundle.resourceURL?.appendingPathComponent(preinstalledModelPetsDirectoryName, isDirectory: true)
    }

    /// Resolves user pet scan directories in priority order (excludes preinstalled app resources):
    /// 1. `config.petsDirs` (default `~/.config/orca-pet-stage/pets`)
    /// 2. Orca native custom sidekicks directory (`~/Library/Application Support/orca/sidekicks/custom`)
    /// 3. Shared Orca bots stamps pets directory (`~/.orca/bots/stamps/pets`) and per-bot `.codex-pet` bundles (`~/.orca/bots/*/*.codex-pet`)
    /// 4. `ORCA_PET_ASSETS_DIR` environment variable (colon-separated or single path)
    public static func defaultSearchDirectories(
        config: StageConfig = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var rawPaths: [String] = []
        rawPaths.append(contentsOf: config.petsDirs)

        let skipSystemDefault = (environment["ORCA_PET_STAGE_NO_DEFAULT_PETS"] == "1")
        if !skipSystemDefault {
            rawPaths.append(orcaCustomSidekicksDirectory.path)
            rawPaths.append(orcaStampsPetsDirectory.path)
            rawPaths.append(BotRegistry.defaultBotsDirectory.path)
        }

        if let envDirs = environment["ORCA_PET_ASSETS_DIR"], !envDirs.isEmpty {
            let parts = envDirs.split(separator: ":").map(String.init)
            rawPaths.append(contentsOf: parts)
        }

        var seen: Set<String> = []
        var urls: [URL] = []
        for raw in rawPaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            if seen.insert(standardized.path).inserted {
                urls.append(standardized)
            }
        }
        return urls
    }

    /// Convenience production loader: loads preinstalled harness packs (`harness-pets/`),
    /// dynamically discovered independent model packs (`model-pets/`), and user directories in strict trust order.
    /// Absent bundle roots return empty without error; user packs cannot impersonate preinstalled or model pack IDs.
    public static func discoverForStage(
        config: StageConfig = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PetDiscoveryResult {
        discoverAll(
            in: defaultSearchDirectories(config: config, environment: environment),
            preinstalledDirectory: preinstalledHarnessPetsDirectory(bundle: bundle),
            modelPetsDirectory: preinstalledModelPetsDirectory(bundle: bundle),
            allowedPreinstalledOwnerUIDs: [getuid(), 0]
        )
    }

    /// Loads only preinstalled independent model packs from `bundle.resourceURL/model-pets/<asset-id>/`.
    public static func discoverModelPets(bundle: Bundle = .main) -> PetDiscoveryResult {
        guard let rootURL = preinstalledModelPetsDirectory(bundle: bundle) else {
            return PetDiscoveryResult(packs: [], preinstalledByHarness: [:], modelPacksByAssetId: [:], scannedDirectories: [], errors: [:])
        }
        return discoverModelPets(in: rootURL, allowedOwnerUIDs: [getuid(), 0])
    }

    /// Dynamically discovers 0...N compliant independent model skins from `<rootURL>/<asset-id>/{pet.json,spritesheet.webp}`.
    /// Enforces layer-by-layer non-symlink traversal, same-FD ownership/hardlink/mode/size validation,
    /// strict lossless VP8L WebP container checks, native 19-row/113-frame bounds, deduplication, and anti-impersonation.
    public static func discoverModelPets(
        in rootURL: URL,
        allowedOwnerUIDs: Set<uid_t> = [getuid(), 0]
    ) -> PetDiscoveryResult {
        let scanned = [rootURL.path]
        let rootFD: Int32
        do {
            rootFD = try openSafeDirectory(at: rootURL, allowedOwnerUIDs: allowedOwnerUIDs)
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == "OrcaPetStage.PetAssetLoader" && nsErr.code == 9 {
                return PetDiscoveryResult(packs: [], preinstalledByHarness: [:], modelPacksByAssetId: [:], scannedDirectories: scanned, errors: [:])
            }
            return PetDiscoveryResult(
                packs: [],
                preinstalledByHarness: [:],
                modelPacksByAssetId: [:],
                scannedDirectories: scanned,
                errors: [PathRedactor.redact(rootURL.path): error.localizedDescription]
            )
        }
        defer { close(rootFD) }

        let dupFD = dup(rootFD)
        guard dupFD >= 0, let dirStream = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return PetDiscoveryResult(
                packs: [],
                preinstalledByHarness: [:],
                modelPacksByAssetId: [:],
                scannedDirectories: scanned,
                errors: [PathRedactor.redact(rootURL.path): "Unable to enumerate model-pets directory"]
            )
        }
        defer { closedir(dirStream) }

        var entryNames: [String] = []
        while let entryPtr = readdir(dirStream) {
            var nameBytes = entryPtr.pointee.d_name
            let name = withUnsafePointer(to: &nameBytes) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cPtr in
                    String(cString: cPtr)
                }
            }
            if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") {
                continue
            }
            entryNames.append(name)
        }

        var errors: [String: String] = [:]
        var sortedEntries = entryNames.sorted()
        if sortedEntries.count > maxModelPackScanEntries {
            errors[PathRedactor.redact(rootURL.path)] = "model-pets directory exceeds maximum entry cap (\(maxModelPackScanEntries))"
            sortedEntries = Array(sortedEntries.prefix(maxModelPackScanEntries))
        }

        var byAssetId: [String: LoadedPetPack] = [:]
        var packs: [LoadedPetPack] = []
        var seenInodes: Set<FileIdentity> = []
        var seenIds: Set<String> = []

        for name in sortedEntries {
            let entryURL = rootURL.appendingPathComponent(name, isDirectory: true).standardizedFileURL
            let displayKey = PathRedactor.redact(entryURL.path)

            var entrySt = stat()
            let statOK = name.withCString { cName in
                fstatat(rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW) == 0
            }
            guard statOK else {
                errors[displayKey] = "Unable to inspect model pack entry"
                continue
            }
            let entryType = entrySt.st_mode & S_IFMT
            if entryType == S_IFLNK {
                errors[displayKey] = "Model pack directory symlink rejected"
                continue
            }
            if entryType != S_IFDIR {
                continue
            }
            guard isValidModelAssetId(name) else {
                errors[displayKey] = "Invalid or reserved model asset-id"
                continue
            }

            let assetIdKey = name.lowercased()
            guard byAssetId[assetIdKey] == nil else {
                errors[displayKey] = "Duplicate model asset-id '\(assetIdKey)'"
                continue
            }

            do {
                let packDirFD = try openSafeSubdirectory(
                    fromDirFD: rootFD,
                    name: name,
                    allowedOwnerUIDs: allowedOwnerUIDs
                )
                defer { close(packDirFD) }

                var dirSt = stat()
                guard fstat(packDirFD, &dirSt) == 0 else {
                    throw loaderError(6, "Model pack directory descriptor is invalid")
                }
                let fid = FileIdentity(device: UInt64(dirSt.st_dev), inode: UInt64(dirSt.st_ino))
                guard seenInodes.insert(fid).inserted else {
                    continue
                }

                let pack = try loadPack(
                    fromDirFD: packDirFD,
                    directoryName: name,
                    bundlePath: entryURL.path,
                    allowedOwnerUIDs: allowedOwnerUIDs,
                    source: .preinstalledModel(assetId: assetIdKey),
                    requirePreinstalledContract: nil,
                    isPreinstalledModel: true
                )

                let packIdKey = pack.id.lowercased()
                if seenIds.contains(packIdKey) || seenIds.contains(assetIdKey) {
                    errors[displayKey] = "Conflicting model pack identifier '\(pack.id)'"
                    continue
                }
                seenIds.insert(packIdKey)
                seenIds.insert(assetIdKey)
                seenIds.insert(pack.selectionId.lowercased())
                byAssetId[assetIdKey] = pack
                packs.append(pack)
            } catch {
                errors[displayKey] = error.localizedDescription
            }
        }

        return PetDiscoveryResult(
            packs: packs,
            preinstalledByHarness: [:],
            modelPacksByAssetId: byAssetId,
            scannedDirectories: scanned,
            errors: errors
        )
    }

    /// Loads only preinstalled harness packs from `bundle.resourceURL/harness-pets/<integrationKey>/`.
    public static func discoverPreinstalled(bundle: Bundle = .main) -> PetDiscoveryResult {
        guard let rootURL = preinstalledHarnessPetsDirectory(bundle: bundle) else {
            return PetDiscoveryResult(packs: [], preinstalledByHarness: [:], scannedDirectories: [], errors: [:])
        }
        return discoverPreinstalled(in: rootURL, allowedOwnerUIDs: [getuid(), 0])
    }

    /// Strictly loads preinstalled 19-row / 113-frame lossless WebP packs for the seven harnesses
    /// from `<rootURL>/<HarnessID.integrationKey>/{pet.json,spritesheet.webp}`.
    public static func discoverPreinstalled(
        in rootURL: URL,
        allowedOwnerUIDs: Set<uid_t> = [getuid(), 0]
    ) -> PetDiscoveryResult {
        let scanned = [rootURL.path]
        let rootFD: Int32
        do {
            rootFD = try openSafeDirectory(at: rootURL, allowedOwnerUIDs: allowedOwnerUIDs)
        } catch {
            // Missing preinstalled directory is valid when packs are not bundled yet; other errors are recorded safely.
            let nsErr = error as NSError
            if nsErr.domain == "OrcaPetStage.PetAssetLoader" && nsErr.code == 9 {
                return PetDiscoveryResult(packs: [], preinstalledByHarness: [:], scannedDirectories: scanned, errors: [:])
            }
            return PetDiscoveryResult(
                packs: [],
                preinstalledByHarness: [:],
                scannedDirectories: scanned,
                errors: [PathRedactor.redact(rootURL.path): error.localizedDescription]
            )
        }
        defer { close(rootFD) }

        var byHarness: [HarnessID: LoadedPetPack] = [:]
        var packs: [LoadedPetPack] = []
        var errors: [String: String] = [:]

        for harness in HarnessID.sevenTools {
            guard let integrationKey = harness.integrationKey else { continue }
            let packDisplayKey = PathRedactor.redact(rootURL.appendingPathComponent(integrationKey).path)
            do {
                let pack = try loadPreinstalledPack(
                    harness: harness,
                    integrationKey: integrationKey,
                    rootDirFD: rootFD,
                    bundlePath: rootURL.appendingPathComponent(integrationKey, isDirectory: true).standardizedFileURL.path,
                    allowedOwnerUIDs: allowedOwnerUIDs
                )
                byHarness[harness] = pack
                packs.append(pack)
            } catch {
                let nsErr = error as NSError
                // Absent harness subfolder silently falls back to procedural companion; corrupt/malicious bundles are recorded.
                if !(nsErr.domain == "OrcaPetStage.PetAssetLoader" && nsErr.code == 9) {
                    errors[packDisplayKey] = error.localizedDescription
                }
            }
        }

        return PetDiscoveryResult(
            packs: packs,
            preinstalledByHarness: byHarness,
            scannedDirectories: scanned,
            errors: errors
        )
    }

    /// Scans user directories only (preserving legacy signature and symlink-rejecting traversal).
    public static func discoverAll(in directories: [URL]) -> PetDiscoveryResult {
        discoverAll(in: directories, preinstalledDirectory: nil, modelPetsDirectory: nil)
    }

    /// Loads preinstalled harness packs first, then scans user directories (preserving existing 2/3-arg signature).
    public static func discoverAll(
        in userDirectories: [URL],
        preinstalledDirectory: URL?,
        allowedPreinstalledOwnerUIDs: Set<uid_t> = [getuid(), 0]
    ) -> PetDiscoveryResult {
        discoverAll(
            in: userDirectories,
            preinstalledDirectory: preinstalledDirectory,
            modelPetsDirectory: nil,
            allowedPreinstalledOwnerUIDs: allowedPreinstalledOwnerUIDs
        )
    }

    /// Loads preinstalled harness packs (`harness-pets/`), then dynamically discovered independent model packs (`model-pets/`),
    /// then user directories safely. Later sources can never shadow or impersonate earlier trusted identifiers.
    public static func discoverAll(
        in userDirectories: [URL],
        preinstalledDirectory: URL?,
        modelPetsDirectory: URL?,
        allowedPreinstalledOwnerUIDs: Set<uid_t> = [getuid(), 0]
    ) -> PetDiscoveryResult {
        var loadedPacks: [LoadedPetPack] = []
        var preinstalledByHarness: [HarnessID: LoadedPetPack] = [:]
        var modelPacksByAssetId: [String: LoadedPetPack] = [:]
        var preinstalledClaimedIds: Set<String> = []
        var seenIds: Set<String> = []
        var seenInodes: Set<FileIdentity> = []
        var errors: [String: String] = [:]
        var scanned: [String] = []

        if let preinstalledDirectory {
            let pre = discoverPreinstalled(in: preinstalledDirectory, allowedOwnerUIDs: allowedPreinstalledOwnerUIDs)
            scanned.append(contentsOf: pre.scannedDirectories)
            for (k, v) in pre.errors {
                errors[k] = v
            }
            for harness in HarnessID.sevenTools {
                if let pack = pre.preinstalledByHarness[harness] {
                    preinstalledByHarness[harness] = pack
                    loadedPacks.append(pack)
                    let ids = [pack.id.lowercased(), harness.rawValue.lowercased(), pack.selectionId.lowercased()]
                        + (harness.integrationKey.map { [$0.lowercased()] } ?? [])
                    for item in ids {
                        seenIds.insert(item)
                        preinstalledClaimedIds.insert(item)
                    }
                    if let fid = statFileIdentity(at: pack.bundlePath) {
                        seenInodes.insert(fid)
                    }
                }
            }
        }

        if let modelPetsDirectory {
            let models = discoverModelPets(in: modelPetsDirectory, allowedOwnerUIDs: allowedPreinstalledOwnerUIDs)
            scanned.append(contentsOf: models.scannedDirectories)
            for (k, v) in models.errors {
                errors[k] = v
            }
            for assetKey in models.modelPacksByAssetId.keys.sorted() {
                guard let pack = models.modelPacksByAssetId[assetKey] else { continue }
                let redactedPath = PathRedactor.redact(pack.bundlePath)
                let packIdKey = pack.id.lowercased()
                let selKey = pack.selectionId.lowercased()
                if let fid = statFileIdentity(at: pack.bundlePath), seenInodes.contains(fid) {
                    continue
                }
                if seenIds.contains(assetKey) || seenIds.contains(packIdKey) || seenIds.contains(selKey) {
                    errors[redactedPath] = "Model pet pack conflicts with an already loaded pack identifier"
                    continue
                }
                if let fid = statFileIdentity(at: pack.bundlePath) {
                    seenInodes.insert(fid)
                }
                modelPacksByAssetId[assetKey] = pack
                loadedPacks.append(pack)
                for item in [assetKey, packIdKey, selKey] {
                    seenIds.insert(item)
                    preinstalledClaimedIds.insert(item)
                }
            }
        }

        scanned.append(contentsOf: userDirectories.map { $0.path })
        let userOwnerUIDs: Set<uid_t> = [getuid()]

        for dir in userDirectories {
            let bundleURLs = findPetBundleDirectories(under: dir, maxDepth: 2, allowedOwnerUIDs: userOwnerUIDs)
            for bundleURL in bundleURLs {
                if let fid = statFileIdentity(at: bundleURL.path), !seenInodes.insert(fid).inserted {
                    continue
                }
                let redactedPath = PathRedactor.redact(bundleURL.standardizedFileURL.path)
                do {
                    let pack = try loadPack(
                        bundleURL: bundleURL,
                        allowedOwnerUIDs: userOwnerUIDs,
                        source: .userDirectory
                    )
                    let key = pack.id.lowercased()
                    // Prevent user directories from spoofing reserved harness IDs, selector prefixes, or loaded preinstalled/model packs.
                    if reservedPreinstalledIdentifiers.contains(key)
                        || key.hasPrefix(modelPackPrefix)
                        || key.hasPrefix(PetResolver.preinstalledPrefix) {
                        errors[redactedPath] = "User pet pack cannot use reserved harness or preinstalled identifier"
                        continue
                    }
                    if preinstalledClaimedIds.contains(key) {
                        errors[redactedPath] = "User pet pack cannot shadow preinstalled pack identifier"
                        continue
                    }
                    if seenIds.contains(key) {
                        continue
                    }
                    seenIds.insert(key)
                    loadedPacks.append(pack)
                } catch {
                    errors[redactedPath] = error.localizedDescription
                }
            }
        }

        return PetDiscoveryResult(
            packs: loadedPacks,
            preinstalledByHarness: preinstalledByHarness,
            modelPacksByAssetId: modelPacksByAssetId,
            scannedDirectories: scanned,
            errors: errors
        )
    }

    /// Walks `root` layer-by-layer with `O_DIRECTORY | O_NOFOLLOW` to locate directories containing a regular `pet.json`.
    /// Rejects symlinks, foreign-owned directories, and group/world-writable directories at every level.
    public static func findPetBundleDirectories(
        under root: URL,
        maxDepth: Int = 2,
        allowedOwnerUIDs: Set<uid_t> = [getuid()]
    ) -> [URL] {
        guard maxDepth >= 0 else { return [] }
        guard let rootFD = try? openSafeDirectory(at: root, allowedOwnerUIDs: allowedOwnerUIDs) else {
            return []
        }

        var found: [URL] = []
        var visitedInodes: Set<FileIdentity> = []

        func visit(dirFD: Int32, url: URL, depth: Int) {
            defer { close(dirFD) }
            var dirSt = stat()
            guard fstat(dirFD, &dirSt) == 0,
                  (dirSt.st_mode & S_IFMT) == S_IFDIR,
                  allowedOwnerUIDs.contains(dirSt.st_uid),
                  (dirSt.st_mode & 0o022) == 0 else {
                return
            }
            let identity = FileIdentity(device: UInt64(dirSt.st_dev), inode: UInt64(dirSt.st_ino))
            guard visitedInodes.insert(identity).inserted else { return }

            var manifestSt = stat()
            let hasManifest = preinstalledManifestFilename.withCString { cName in
                fstatat(dirFD, cName, &manifestSt, AT_SYMLINK_NOFOLLOW) == 0
            }
            if hasManifest {
                // Only treat directories with a non-symlink regular pet.json as candidate bundles.
                if (manifestSt.st_mode & S_IFMT) == S_IFREG {
                    found.append(url.standardizedFileURL)
                }
                return
            }

            guard depth < maxDepth else { return }
            let dupFD = dup(dirFD)
            guard dupFD >= 0 else { return }
            guard let dirStream = fdopendir(dupFD) else {
                close(dupFD)
                return
            }
            defer { closedir(dirStream) }

            var childNames: [String] = []
            while let entryPtr = readdir(dirStream) {
                var nameBytes = entryPtr.pointee.d_name
                let name = withUnsafePointer(to: &nameBytes) { ptr -> String in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cPtr in
                        String(cString: cPtr)
                    }
                }
                if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") {
                    continue
                }
                childNames.append(name)
            }

            for childName in childNames.sorted() {
                guard let childFD = try? openSafeSubdirectory(
                    fromDirFD: dirFD,
                    name: childName,
                    allowedOwnerUIDs: allowedOwnerUIDs
                ) else {
                    continue
                }
                visit(
                    dirFD: childFD,
                    url: url.appendingPathComponent(childName, isDirectory: true),
                    depth: depth + 1
                )
            }
        }

        visit(dirFD: rootFD, url: root, depth: 0)
        return found
    }

    public static func normalizeExtendedAnimationKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let norm = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        guard supportedExtendedAnimationKeys.contains(norm) else { return nil }
        return norm
    }

    /// Safely loads a user or explicit pet bundle using layer-by-layer symlink rejection,
    /// `O_NOFOLLOW` descriptor opening, same-FD ownership/hardlink/size verification, and bounded in-memory decoding.
    public static func loadPack(bundleURL: URL) throws -> LoadedPetPack {
        try loadPack(bundleURL: bundleURL, allowedOwnerUIDs: [getuid()], source: .userDirectory)
    }

    public static func loadPack(
        bundleURL: URL,
        allowedOwnerUIDs: Set<uid_t>,
        source: PetAssetSource
    ) throws -> LoadedPetPack {
        let bundleFD = try openSafeDirectory(at: bundleURL, allowedOwnerUIDs: allowedOwnerUIDs)
        defer { close(bundleFD) }
        return try loadPack(
            fromDirFD: bundleFD,
            directoryName: bundleURL.lastPathComponent,
            bundlePath: bundleURL.standardizedFileURL.path,
            allowedOwnerUIDs: allowedOwnerUIDs,
            source: source,
            requirePreinstalledContract: nil
        )
    }

    private static func loadPreinstalledPack(
        harness: HarnessID,
        integrationKey: String,
        rootDirFD: Int32,
        bundlePath: String,
        allowedOwnerUIDs: Set<uid_t>
    ) throws -> LoadedPetPack {
        let packDirFD = try openSafeSubdirectory(
            fromDirFD: rootDirFD,
            name: integrationKey,
            allowedOwnerUIDs: allowedOwnerUIDs
        )
        defer { close(packDirFD) }
        return try loadPack(
            fromDirFD: packDirFD,
            directoryName: integrationKey,
            bundlePath: bundlePath,
            allowedOwnerUIDs: allowedOwnerUIDs,
            source: .preinstalled(harness),
            requirePreinstalledContract: harness
        )
    }

    private static func loadPack(
        fromDirFD bundleFD: Int32,
        directoryName: String,
        bundlePath: String,
        allowedOwnerUIDs: Set<uid_t>,
        source: PetAssetSource,
        requirePreinstalledContract: HarnessID?,
        isPreinstalledModel: Bool = false
    ) throws -> LoadedPetPack {
        let enforceNativeBundleContract = (requirePreinstalledContract != nil) || isPreinstalledModel
        let manifestData = try readSafeRelativeFile(
            fromDirFD: bundleFD,
            relativePath: preinstalledManifestFilename,
            maxBytes: maxManifestBytes,
            allowedOwnerUIDs: allowedOwnerUIDs,
            exactSingleComponent: preinstalledManifestFilename
        )
        let manifest = try JSONDecoder().decode(PetManifest.self, from: manifestData)

        let exactSheet: String? = enforceNativeBundleContract ? preinstalledSpritesheetFilename : nil
        let sheetData = try readSafeRelativeFile(
            fromDirFD: bundleFD,
            relativePath: manifest.spritesheetPath,
            maxBytes: maxSpritesheetBytes,
            allowedOwnerUIDs: allowedOwnerUIDs,
            exactSingleComponent: exactSheet
        )

        if let expectedHarness = requirePreinstalledContract {
            try validatePreinstalledManifestIdentity(manifest: manifest, expectedHarness: expectedHarness)
            try validateLosslessWebPContainer(sheetData)
        } else if isPreinstalledModel {
            guard isValidModelAssetId(manifest.id) else {
                throw loaderError(12, "Model pack manifest id is invalid or reserved")
            }
            try validateLosslessWebPContainer(sheetData)
        }

        let fw = manifest.frame.width
        let fh = manifest.frame.height
        guard fw >= 1, fw <= maxFrameDimension, fh >= 1, fh <= maxFrameDimension else {
            throw loaderError(2, "Invalid frame dimensions \(fw)x\(fh) (must be 1...\(maxFrameDimension))")
        }
        if enforceNativeBundleContract {
            guard fw == nativePhysicalFrameWidth, fh == nativePhysicalFrameHeight else {
                throw loaderError(10, "Preinstalled frame size must be \(nativePhysicalFrameWidth)x\(nativePhysicalFrameHeight)")
            }
        }

        let imageOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false
        ]
        guard let sourceRef = CGImageSourceCreateWithData(sheetData as CFData, imageOptions as CFDictionary) else {
            throw loaderError(1, "Failed to open spritesheet image source")
        }
        let imageCount = CGImageSourceGetCount(sourceRef)
        guard imageCount == 1 else {
            throw loaderError(11, "Spritesheet must contain exactly 1 static image frame")
        }

        // Verify declared image dimensions BEFORE decoding the full bitmap (anti-OOM / image bomb guard).
        guard let props = CGImageSourceCopyPropertiesAtIndex(sourceRef, 0, imageOptions as CFDictionary) as? [CFString: Any],
              let propW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let propH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            throw loaderError(1, "Failed to read spritesheet pixel dimensions")
        }
        let (propPixels, propPixelsOverflow) = Int64(propW).multipliedReportingOverflow(by: Int64(propH))
        let (propDecodedBytes, propBytesOverflow) = propPixels.multipliedReportingOverflow(by: 4)
        guard propW >= 1, propW <= maxSpritesheetDimension,
              propH >= 1, propH <= maxSpritesheetDimension,
              !propPixelsOverflow, !propBytesOverflow,
              propDecodedBytes <= maxDecodedPixelBytes else {
            throw loaderError(5, "Spritesheet \(propW)x\(propH) exceeds safety limit")
        }
        if enforceNativeBundleContract {
            guard propW == nativeSheetWidth, propH == nativeSheetHeight else {
                throw loaderError(10, "Preinstalled spritesheet dimensions must be \(nativeSheetWidth)x\(nativeSheetHeight)")
            }
        }

        guard let sheet = CGImageSourceCreateImageAtIndex(sourceRef, 0, imageOptions as CFDictionary) else {
            throw loaderError(1, "Failed to decode spritesheet")
        }

        let (sheetPixels, sheetPixelsOverflow) = Int64(sheet.width).multipliedReportingOverflow(by: Int64(sheet.height))
        let (decodedBytes, decodedBytesOverflow) = sheetPixels.multipliedReportingOverflow(by: 4)
        guard sheet.width >= 1, sheet.width <= maxSpritesheetDimension,
              sheet.height >= 1, sheet.height <= maxSpritesheetDimension,
              sheet.width == propW, sheet.height == propH,
              !sheetPixelsOverflow, !decodedBytesOverflow,
              decodedBytes <= maxDecodedPixelBytes else {
            throw loaderError(5, "Decoded spritesheet \(sheet.width)x\(sheet.height) exceeds safety limit")
        }

        let fallbackDuration = 1.0 / max(1.0, min(60.0, manifest.fps ?? 8.0))
        var framesMap: [PetAnimationName: [CGImage]] = [:]
        var durationsMap: [PetAnimationName: [Double]] = [:]
        let baseRawNames = Set(PetAnimationName.allCases.map { $0.rawValue })

        func sliceAnimation(spec: PetAnimationSpec) -> ([CGImage], [Double])? {
            guard spec.row >= 0,
                  spec.row < maxAnimationRowIndex,
                  spec.frames >= 1,
                  spec.frames <= maxFramesPerAnimation else {
                return nil
            }
            let (originY, yOverflow) = spec.row.multipliedReportingOverflow(by: fh)
            let (maxY, maxYOverflow) = originY.addingReportingOverflow(fh)
            let (totalW, wOverflow) = spec.frames.multipliedReportingOverflow(by: fw)
            guard !yOverflow, !maxYOverflow, !wOverflow,
                  originY >= 0, maxY <= sheet.height,
                  totalW > 0, totalW <= sheet.width else {
                return nil
            }

            var frames: [CGImage] = []
            frames.reserveCapacity(spec.frames)
            for col in 0..<spec.frames {
                let (originX, xOverflow) = col.multipliedReportingOverflow(by: fw)
                let (maxX, maxXOverflow) = originX.addingReportingOverflow(fw)
                guard !xOverflow, !maxXOverflow, originX >= 0, maxX <= sheet.width else {
                    return nil
                }
                let cropRect = CGRect(x: originX, y: originY, width: fw, height: fh)
                guard let cropped = sheet.cropping(to: cropRect) else {
                    return nil
                }
                frames.append(cropped)
            }
            guard frames.count == spec.frames else { return nil }

            var durs: [Double] = []
            durs.reserveCapacity(frames.count)
            for idx in 0..<frames.count {
                if let msList = spec.frameDurationsMs, idx < msList.count, msList[idx] > 0 {
                    durs.append(min(max(Double(msList[idx]) / 1000.0, 0.02), 10.0))
                } else {
                    durs.append(fallbackDuration)
                }
            }
            return (frames, durs)
        }

        if enforceNativeBundleContract {
            let label = requirePreinstalledContract?.rawValue ?? directoryName
            guard manifest.animations.count == native19RowLayout.count else {
                throw loaderError(12, "Preinstalled \(label) pack must define exactly \(native19RowLayout.count) animation rows")
            }
            for rowSpec in native19RowLayout {
                guard let spec = manifest.animations[rowSpec.key],
                      spec.row == rowSpec.row,
                      spec.frames == rowSpec.frameCount,
                      let (frames, durs) = sliceAnimation(spec: spec) else {
                    throw loaderError(12, "Invalid native row '\(rowSpec.key)' in preinstalled pack")
                }
                if rowSpec.isExtended {
                    continue
                }
                guard let baseName = PetAnimationName(rawValue: rowSpec.key) else {
                    throw loaderError(12, "Unknown base animation row '\(rowSpec.key)'")
                }
                framesMap[baseName] = frames
                durationsMap[baseName] = durs
            }
        } else {
            for animName in PetAnimationName.allCases {
                guard let spec = manifest.animations[animName.rawValue],
                      let (frames, durs) = sliceAnimation(spec: spec) else {
                    continue
                }
                framesMap[animName] = frames
                durationsMap[animName] = durs
            }
        }

        // Require at least one valid base animation row before attaching optional extended rows.
        guard !framesMap.isEmpty else {
            throw loaderError(3, "No valid base animation frames within spritesheet bounds")
        }

        var extendedFramesMap: [String: [CGImage]] = [:]
        var extendedDurationsMap: [String: [Double]] = [:]
        for rawKey in manifest.animations.keys.sorted() {
            if baseRawNames.contains(rawKey) { continue }
            guard let spec = manifest.animations[rawKey],
                  let key = normalizeExtendedAnimationKey(rawKey),
                  extendedFramesMap[key] == nil,
                  let (frames, durs) = sliceAnimation(spec: spec) else {
                if enforceNativeBundleContract {
                    throw loaderError(12, "Invalid extended row '\(rawKey)' in preinstalled pack")
                }
                continue
            }
            extendedFramesMap[key] = frames
            extendedDurationsMap[key] = durs
        }

        let packId: String
        if let expectedHarness = requirePreinstalledContract {
            let trimmed = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            packId = trimmed.isEmpty ? expectedHarness.rawValue : trimmed
        } else {
            let trimmed = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            packId = trimmed.isEmpty ? directoryName : trimmed
        }

        let pack = LoadedPetPack(
            id: packId,
            directoryName: directoryName,
            bundlePath: bundlePath,
            isProcedural: false,
            source: source,
            manifest: manifest,
            sheet: sheet,
            framesByAnimation: framesMap,
            durationsByAnimation: durationsMap,
            extendedFramesByAnimation: extendedFramesMap,
            extendedDurationsByAnimation: extendedDurationsMap
        )

        if enforceNativeBundleContract, pack.totalFrameCount != nativeTotalFrameCount {
            throw loaderError(12, "Preinstalled pack must contain exactly \(nativeTotalFrameCount) frames")
        }

        return pack
    }

    // MARK: - Strict Path, Descriptor & Container Validation Helpers

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private static func statFileIdentity(at path: String) -> FileIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else {
            return nil
        }
        return FileIdentity(device: UInt64(st.st_dev), inode: UInt64(st.st_ino))
    }

    private static func loaderError(_ code: Int, _ message: String) -> NSError {
        NSError(
            domain: "OrcaPetStage.PetAssetLoader",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private static func openSafeDirectory(at url: URL, allowedOwnerUIDs: Set<uid_t>) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw loaderError(9, "Asset directory does not exist")
            }
            if err == ELOOP || err == ENOTDIR {
                var lst = stat()
                if lstat(url.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw loaderError(6, "Asset directory symlink rejected")
                }
                throw loaderError(6, "Asset path is not a regular directory")
            }
            throw loaderError(6, "Unable to safely open asset directory")
        }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw loaderError(6, "Asset directory descriptor is invalid")
        }
        guard allowedOwnerUIDs.contains(st.st_uid) else {
            close(fd)
            throw loaderError(8, "Asset directory ownership verification failed")
        }
        guard (st.st_mode & 0o022) == 0 else {
            close(fd)
            throw loaderError(8, "Asset directory permissions are insecure")
        }
        return fd
    }

    private static func openSafeSubdirectory(
        fromDirFD parentFD: Int32,
        name: String,
        allowedOwnerUIDs: Set<uid_t>
    ) throws -> Int32 {
        guard isSafeSingleSegment(name) else {
            throw loaderError(4, "Invalid relative directory component")
        }
        let fd = name.withCString { cName in
            openat(parentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw loaderError(9, "Asset subdirectory does not exist")
            }
            if err == ELOOP {
                throw loaderError(6, "Asset subdirectory symlink rejected")
            }
            throw loaderError(6, "Unable to safely open asset subdirectory")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw loaderError(6, "Asset subdirectory descriptor is invalid")
        }
        guard allowedOwnerUIDs.contains(st.st_uid) else {
            close(fd)
            throw loaderError(8, "Asset subdirectory ownership verification failed")
        }
        guard (st.st_mode & 0o022) == 0 else {
            close(fd)
            throw loaderError(8, "Asset subdirectory permissions are insecure")
        }
        return fd
    }

    private static func isSafeSingleSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty,
              segment != ".",
              segment != "..",
              !segment.contains("/"),
              !segment.contains("\\"),
              !segment.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7F }) else {
            return false
        }
        return true
    }

    private static func validateRelativeSegments(_ rawPath: String, exactSingleComponent: String?) throws -> [String] {
        guard !rawPath.isEmpty,
              rawPath == rawPath.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.hasPrefix("/"),
              !rawPath.hasSuffix("/"),
              !rawPath.contains("\\"),
              !rawPath.contains("\0"),
              !rawPath.contains("//") else {
            throw loaderError(4, "Asset path is invalid or escapes bundle directory")
        }
        if let exactSingleComponent {
            guard rawPath == exactSingleComponent else {
                throw loaderError(4, "Asset path must equal '\(exactSingleComponent)'")
            }
            return [rawPath]
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty, segments.allSatisfy(isSafeSingleSegment) else {
            throw loaderError(4, "Asset path escapes pet bundle directory")
        }
        return segments
    }

    private static func readSafeRelativeFile(
        fromDirFD rootDirFD: Int32,
        relativePath: String,
        maxBytes: Int,
        allowedOwnerUIDs: Set<uid_t>,
        exactSingleComponent: String?
    ) throws -> Data {
        let segments = try validateRelativeSegments(relativePath, exactSingleComponent: exactSingleComponent)
        var currentFD = rootDirFD
        var ownsCurrentFD = false
        defer {
            if ownsCurrentFD {
                close(currentFD)
            }
        }

        for dirSegment in segments.dropLast() {
            let nextFD = try openSafeSubdirectory(
                fromDirFD: currentFD,
                name: dirSegment,
                allowedOwnerUIDs: allowedOwnerUIDs
            )
            if ownsCurrentFD {
                close(currentFD)
            }
            currentFD = nextFD
            ownsCurrentFD = true
        }

        guard let fileName = segments.last else {
            throw loaderError(4, "Asset filename is missing")
        }

        let fd = fileName.withCString { cName in
            openat(currentFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw loaderError(9, "Asset file does not exist")
            }
            if err == ELOOP {
                throw loaderError(6, "Asset file symlink rejected")
            }
            throw loaderError(6, "Unable to safely open asset file")
        }
        defer { close(fd) }

        // Re-verify all security invariants on the exact opened file descriptor (prevents TOCTOU swaps).
        var fst = stat()
        guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else {
            throw loaderError(6, "Asset file descriptor is not a regular file")
        }
        guard allowedOwnerUIDs.contains(fst.st_uid) else {
            throw loaderError(8, "Asset file ownership verification failed")
        }
        guard fst.st_nlink == 1 else {
            throw loaderError(8, "Asset file hardlink rejected")
        }
        guard (fst.st_mode & 0o022) == 0 else {
            throw loaderError(8, "Asset file permissions are insecure")
        }
        guard fst.st_size > 0, fst.st_size <= off_t(maxBytes) else {
            throw loaderError(7, "Asset file exceeds maximum allowed size (\(maxBytes) bytes)")
        }

        let capacity = maxBytes + 1
        var buffer = [UInt8](repeating: 0, count: capacity)
        var totalRead = 0
        while totalRead < capacity {
            let remaining = capacity - totalRead
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), remaining)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw loaderError(6, "Failed reading asset file")
            }
            if n == 0 { break }
            totalRead += n
        }
        guard totalRead > 0, totalRead <= maxBytes else {
            throw loaderError(7, "Asset file exceeds maximum allowed size (\(maxBytes) bytes)")
        }
        return Data(buffer[0..<totalRead])
    }

    private static func validatePreinstalledManifestIdentity(
        manifest: PetManifest,
        expectedHarness: HarnessID
    ) throws {
        guard HarnessIdNormalizer.normalize(manifest.id) == expectedHarness else {
            throw loaderError(12, "Preinstalled manifest id does not match harness '\(expectedHarness.rawValue)'")
        }
        if let metaHarness = manifest.metadata?.harness,
           HarnessIdNormalizer.normalize(metaHarness) != expectedHarness {
            throw loaderError(12, "Preinstalled metadata harness mismatch")
        }
        if let metaKey = manifest.metadata?.integrationKey,
           let expectedKey = expectedHarness.integrationKey,
           metaKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != expectedKey {
            throw loaderError(12, "Preinstalled metadata integrationKey mismatch")
        }
    }

    /// Validates that a preinstalled `spritesheet.webp` is a strict static lossless RIFF/VP8L WebP container
    /// without lossy `VP8 `, `ALPH`, `ANIM`, `ANMF`, `EXIF`, `XMP `, or unknown chunks.
    private static func validateLosslessWebPContainer(_ data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 21 else {
            throw loaderError(11, "Preinstalled spritesheet is too small to be a valid WebP file")
        }
        guard Array(bytes[0..<4]) == Array("RIFF".utf8),
              Array(bytes[8..<12]) == Array("WEBP".utf8) else {
            throw loaderError(11, "Preinstalled spritesheet must be a RIFF/WEBP container")
        }
        let riffPayloadSize = readUInt32LE(bytes, offset: 4)
        guard Int64(riffPayloadSize) + 8 == Int64(bytes.count) else {
            throw loaderError(11, "Corrupt WebP RIFF length")
        }

        var offset = 12
        var vp8lCount = 0
        var allowedChunks: Set<String> = ["VP8L", "VP8X", "ICCP"]
        while offset < bytes.count {
            guard offset + 8 <= bytes.count else {
                throw loaderError(11, "Truncated WebP chunk header")
            }
            let fourCC = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(bytes, offset: offset + 4))
            let payloadStart = offset + 8
            let paddedSize = chunkSize + (chunkSize & 1)
            guard chunkSize >= 0, payloadStart + chunkSize <= bytes.count, payloadStart + paddedSize <= bytes.count else {
                throw loaderError(11, "Truncated WebP chunk payload")
            }

            if !allowedChunks.contains(fourCC) {
                throw loaderError(11, "Disallowed WebP chunk '\(fourCC)' in preinstalled spritesheet")
            }

            if fourCC == "VP8X" {
                guard chunkSize == 10 else {
                    throw loaderError(11, "Invalid VP8X chunk size")
                }
                let flags = bytes[payloadStart]
                // Reject ICCP? No; reject animation (0x02), EXIF (0x08), and XMP (0x04) flags in VP8X.
                if (flags & 0x0E) != 0 {
                    throw loaderError(11, "Disallowed metadata or animation flag in VP8X chunk")
                }
                allowedChunks.remove("VP8X")
            } else if fourCC == "VP8L" {
                guard chunkSize >= 5 else {
                    throw loaderError(11, "Truncated VP8L chunk")
                }
                let sig = bytes[payloadStart]
                guard sig == 0x2F else {
                    throw loaderError(11, "Invalid VP8L bitstream signature")
                }
                let headerWord = readUInt32LE(bytes, offset: payloadStart + 1)
                let version = (headerWord >> 29) & 0x7
                guard version == 0 else {
                    throw loaderError(11, "Unsupported VP8L bitstream version")
                }
                vp8lCount += 1
            }

            offset = payloadStart + paddedSize
        }

        guard vp8lCount == 1 else {
            throw loaderError(11, "Preinstalled WebP must contain exactly one VP8L lossless chunk")
        }
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// Resolved presentation result for a first-class harness.
/// Preserves harness identity even when a reversible proxy bot supplies visuals.
public struct HarnessPetResolution: @unchecked Sendable {
    public let harness: HarnessID
    public let profile: BotProfile
    public let pack: LoadedPetPack
    public let selectedPetPackId: String?
    public let assignedSelectionId: String
    public let assignedPetPackId: String
    public let assignedPetName: String
    public let isProcedural: Bool
    public let isPreinstalled: Bool
    public let isPreinstalledModel: Bool
    public let modelAssetId: String?
    public let proxyBotId: String?
    public let accentColorHex: String
    public let outlineColorHex: String
    public let fallbackReason: String?

    public init(
        harness: HarnessID,
        profile: BotProfile,
        pack: LoadedPetPack,
        selectedPetPackId: String?,
        proxyBotId: String?,
        accentColorHex: String,
        outlineColorHex: String,
        fallbackReason: String? = nil
    ) {
        self.harness = harness
        self.profile = profile
        self.pack = pack
        self.selectedPetPackId = selectedPetPackId
        self.assignedSelectionId = pack.selectionId
        self.assignedPetPackId = pack.id
        self.assignedPetName = pack.manifest.displayName
        self.isProcedural = pack.isProcedural
        self.isPreinstalled = pack.isPreinstalled
        self.isPreinstalledModel = pack.isPreinstalledModel
        self.modelAssetId = pack.modelAssetId
        self.proxyBotId = proxyBotId
        self.accentColorHex = accentColorHex
        self.outlineColorHex = outlineColorHex
        self.fallbackReason = fallbackReason
    }
}

public final class PetResolver: @unchecked Sendable {
    public static let proceduralPackToken = "__procedural__"
    public static let preinstalledPrefix = "preinstalled:"
    public static let modelPackPrefix = PetAssetLoader.modelPackPrefix

    private let lock = NSLock()
    private var _discovery: PetDiscoveryResult
    private var explicitPathCache: [String: LoadedPetPack] = [:]
    private var failedExplicitPaths: Set<String> = []
    private var proceduralCache: [String: LoadedPetPack] = [:]

    public var discovery: PetDiscoveryResult {
        lock.lock()
        defer { lock.unlock() }
        return _discovery
    }

    public init(discovery: PetDiscoveryResult) {
        self._discovery = discovery
    }

    public func updateDiscovery(_ next: PetDiscoveryResult) {
        lock.lock()
        _discovery = next
        explicitPathCache.removeAll()
        failedExplicitPaths.removeAll()
        lock.unlock()
    }

    public var discoveredPackIds: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        var ids: Set<String> = []
        for pack in _discovery.packs {
            ids.insert(pack.id.lowercased())
            ids.insert(pack.selectionId.lowercased())
        }
        return ids
    }

    /// Returns only dynamically discovered independent model skin packs (usable by any harness).
    public func availableModelSkinOptions() -> [LoadedPetPack] {
        lock.lock()
        let current = _discovery
        lock.unlock()
        return current.modelPacks
    }

    /// Direct lookup for a preinstalled model skin pack (`"model:<asset-id>"`, `<asset-id>`, or manifest `id`).
    /// Never falls back to user packs or harness-keyed preinstalled packs.
    public func resolveModelPack(query rawQuery: String) -> LoadedPetPack? {
        lock.lock()
        let current = _discovery
        lock.unlock()
        return findModelPack(query: rawQuery, in: current, requirePrefix: false)
    }

    /// Returns selectable packs for the Settings UI skin grid:
    /// preinstalled harness pack(s), then all independent model packs (shared across every tool), then user packs.
    public func availableSkinOptions(for harness: HarnessID? = nil) -> [LoadedPetPack] {
        lock.lock()
        let current = _discovery
        lock.unlock()

        var out: [LoadedPetPack] = []
        var seen: Set<String> = []
        let preinstalledList: [LoadedPetPack]
        if let harness {
            preinstalledList = current.preinstalledByHarness[harness].map { [$0] } ?? []
        } else {
            preinstalledList = current.preinstalledPacks
        }
        for pack in preinstalledList {
            if seen.insert(pack.selectionId.lowercased()).inserted {
                out.append(pack)
            }
        }
        for pack in current.modelPacks {
            if seen.insert(pack.selectionId.lowercased()).inserted {
                out.append(pack)
            }
        }
        for pack in current.userPacks {
            if seen.insert(pack.selectionId.lowercased()).inserted {
                out.append(pack)
            }
        }
        return out
    }

    /// Canonical resolution for a first-class harness (pre-skinning, actual resolved name, user override, reversible proxy).
    /// Priority:
    /// 1. Explicit user skin selection (`config.selectedHarnessPet(for:)` — canonical key then legacy alias)
    /// 2. Reversible proxy bot (`proxyBotId ?? config.proxyBot(for:)` — preserves harness identity & sessions!)
    /// 3. Preinstalled harness pack from `Bundle.main.resourceURL/harness-pets/<integrationKey>/`
    /// 4. Original per-harness procedural pixel companion (uses valid in-pack palette when available)
    public func resolveHarness(
        for harness: HarnessID,
        config: StageConfig,
        proxyBotId explicitProxyBotId: String? = nil,
        orcaBotRegistry: BotRegistry? = nil
    ) -> HarnessPetResolution {
        lock.lock()
        let current = _discovery
        lock.unlock()

        let preinstalledPack = current.preinstalledByHarness[harness]
        let userColorOverride = config.selectedHarnessColor(for: harness)
        let packAccent = preinstalledPack?.validAccentColorHex
        let packOutline = preinstalledPack?.validOutlineColorHex
        let baseAccentHex = userColorOverride ?? packAccent ?? harness.defaultAccentColorHex
        let baseOutlineHex = packOutline ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
        let selectedPet = config.selectedHarnessPet(for: harness)
        let rawProxy = explicitProxyBotId ?? config.proxyBot(for: harness)
        let effectiveProxy: String? = {
            guard let rawProxy else { return nil }
            let stripped = HarnessIdNormalizer.orcaNamedBotSlug(from: rawProxy) ?? rawProxy
            guard let norm = BotIdNormalizer.normalize(stripped),
                  BotRegistry.isPersistable(botId: norm),
                  !HarnessIdNormalizer.isHarnessOrAlias(norm) else {
                return nil
            }
            return norm
        }()

        let identityProfile = BotProfile(
            id: harness.rawValue,
            displayName: harness.displayName,
            accentColorHex: baseAccentHex,
            petPackId: selectedPet,
            source: "harness"
        )

        var fallbackReason: String? = nil

        // 1) Explicit user skin selection always wins (never infers model packs by name).
        if let selectedPet, !selectedPet.isEmpty {
            let lowerSelected = selectedPet.lowercased()
            if lowerSelected == Self.proceduralPackToken {
                let pack = proceduralPack(for: harness, accentColorHex: baseAccentHex, outlineColorHex: baseOutlineHex, displayName: harness.displayName)
                return HarnessPetResolution(
                    harness: harness,
                    profile: identityProfile,
                    pack: pack,
                    selectedPetPackId: selectedPet,
                    proxyBotId: effectiveProxy,
                    accentColorHex: baseAccentHex,
                    outlineColorHex: baseOutlineHex
                )
            }
            // Explicit `model:<asset-id>` binds strictly to `model-pets/` and never falls through to spoofed user packs.
            if lowerSelected.hasPrefix(Self.modelPackPrefix) {
                if let modelMatched = findModelPack(query: selectedPet, in: current, requirePrefix: true) {
                    let resolvedAccent = userColorOverride ?? modelMatched.validAccentColorHex ?? harness.defaultAccentColorHex
                    let resolvedOutline = modelMatched.validOutlineColorHex ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
                    let profile = BotProfile(
                        id: harness.rawValue,
                        displayName: harness.displayName,
                        accentColorHex: resolvedAccent,
                        petPackId: selectedPet,
                        source: "harness"
                    )
                    return HarnessPetResolution(
                        harness: harness,
                        profile: profile,
                        pack: modelMatched,
                        selectedPetPackId: selectedPet,
                        proxyBotId: effectiveProxy,
                        accentColorHex: resolvedAccent,
                        outlineColorHex: resolvedOutline
                    )
                }
                fallbackReason = "selected_pack_unavailable"
            } else if lowerSelected.hasPrefix(Self.preinstalledPrefix) {
                if let preMatched = findPreinstalledPack(query: selectedPet, in: current) {
                    let resolvedAccent = userColorOverride ?? preMatched.validAccentColorHex ?? harness.defaultAccentColorHex
                    let resolvedOutline = preMatched.validOutlineColorHex ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
                    let profile = BotProfile(
                        id: harness.rawValue,
                        displayName: harness.displayName,
                        accentColorHex: resolvedAccent,
                        petPackId: selectedPet,
                        source: "harness"
                    )
                    return HarnessPetResolution(
                        harness: harness,
                        profile: profile,
                        pack: preMatched,
                        selectedPetPackId: selectedPet,
                        proxyBotId: effectiveProxy,
                        accentColorHex: resolvedAccent,
                        outlineColorHex: resolvedOutline
                    )
                }
                fallbackReason = "selected_pack_unavailable"
            } else if let preMatched = findPreinstalledPack(query: selectedPet, in: current) {
                let resolvedAccent = userColorOverride ?? preMatched.validAccentColorHex ?? harness.defaultAccentColorHex
                let resolvedOutline = preMatched.validOutlineColorHex ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
                let profile = BotProfile(
                    id: harness.rawValue,
                    displayName: harness.displayName,
                    accentColorHex: resolvedAccent,
                    petPackId: selectedPet,
                    source: "harness"
                )
                return HarnessPetResolution(
                    harness: harness,
                    profile: profile,
                    pack: preMatched,
                    selectedPetPackId: selectedPet,
                    proxyBotId: effectiveProxy,
                    accentColorHex: resolvedAccent,
                    outlineColorHex: resolvedOutline
                )
            } else if let modelMatched = findModelPack(query: selectedPet, in: current, requirePrefix: false) {
                let resolvedAccent = userColorOverride ?? modelMatched.validAccentColorHex ?? harness.defaultAccentColorHex
                let resolvedOutline = modelMatched.validOutlineColorHex ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
                let profile = BotProfile(
                    id: harness.rawValue,
                    displayName: harness.displayName,
                    accentColorHex: resolvedAccent,
                    petPackId: selectedPet,
                    source: "harness"
                )
                return HarnessPetResolution(
                    harness: harness,
                    profile: profile,
                    pack: modelMatched,
                    selectedPetPackId: selectedPet,
                    proxyBotId: effectiveProxy,
                    accentColorHex: resolvedAccent,
                    outlineColorHex: resolvedOutline
                )
            } else if let userMatched = findExplicitUserOrPathPack(query: selectedPet, in: current) {
                let resolvedAccent = userColorOverride ?? userMatched.validAccentColorHex ?? baseAccentHex
                let resolvedOutline = userMatched.validOutlineColorHex ?? baseOutlineHex
                let profile = BotProfile(
                    id: harness.rawValue,
                    displayName: harness.displayName,
                    accentColorHex: resolvedAccent,
                    petPackId: selectedPet,
                    source: "harness"
                )
                return HarnessPetResolution(
                    harness: harness,
                    profile: profile,
                    pack: userMatched,
                    selectedPetPackId: selectedPet,
                    proxyBotId: effectiveProxy,
                    accentColorHex: resolvedAccent,
                    outlineColorHex: resolvedOutline
                )
            } else {
                fallbackReason = "selected_pack_unavailable"
            }
        }

        // 2) Reversible proxy bot borrows visuals only (identity & sessions remain bound to `harness`).
        if let effectiveProxy {
            let proxyEntityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(effectiveProxy)"
            let proxyProfile = orcaBotRegistry?.profile(for: proxyEntityId, config: config)
                ?? BotProfile(
                    id: proxyEntityId,
                    displayName: BotIdNormalizer.defaultDisplayName(for: effectiveProxy),
                    accentColorHex: config.botColors[proxyEntityId] ?? config.botColors[effectiveProxy],
                    petPackId: config.botPets[proxyEntityId] ?? config.botPets[effectiveProxy],
                    source: "proxy"
                )
            let proxyPack = resolveProxyVisualPack(for: proxyProfile, slug: effectiveProxy, config: config, current: current)
            let proxyAccent = userColorOverride ?? proxyPack.validAccentColorHex ?? proxyProfile.accentColorHex
            let proxyOutline = proxyPack.validOutlineColorHex ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
            let preservedIdentity = BotProfile(
                id: harness.rawValue,
                displayName: harness.displayName,
                accentColorHex: proxyAccent,
                petPackId: selectedPet,
                source: "harness"
            )
            return HarnessPetResolution(
                harness: harness,
                profile: preservedIdentity,
                pack: proxyPack,
                selectedPetPackId: selectedPet,
                proxyBotId: effectiveProxy,
                accentColorHex: proxyAccent,
                outlineColorHex: proxyOutline,
                fallbackReason: fallbackReason
            )
        }

        // 3) Preinstalled pack from Bundle.main.resourceURL/harness-pets/<integrationKey>/.
        if let preinstalledPack {
            return HarnessPetResolution(
                harness: harness,
                profile: identityProfile,
                pack: preinstalledPack,
                selectedPetPackId: selectedPet,
                proxyBotId: nil,
                accentColorHex: baseAccentHex,
                outlineColorHex: baseOutlineHex,
                fallbackReason: fallbackReason
            )
        }

        // 4) Safe fallback to this harness's own original procedural pixel companion.
        let fallbackPack = proceduralPack(
            for: harness,
            accentColorHex: baseAccentHex,
            outlineColorHex: baseOutlineHex,
            displayName: harness.displayName
        )
        return HarnessPetResolution(
            harness: harness,
            profile: identityProfile,
            pack: fallbackPack,
            selectedPetPackId: selectedPet,
            proxyBotId: nil,
            accentColorHex: baseAccentHex,
            outlineColorHex: baseOutlineHex,
            fallbackReason: fallbackReason ?? (harness.integrationKey != nil ? "preinstalled_pack_missing" : nil)
        )
    }

    /// Resolves a pet pack for `profile`.
    /// - Onboarding guide pet always gets its own ephemeral procedural companion.
    /// - First-class harnesses route through `resolveHarness`.
    /// - Orca named bots (`orca:<slug>` or non-harness slugs) resolve strictly from user packs or procedural fallback.
    public func resolvePack(for profile: BotProfile, config: StageConfig) -> LoadedPetPack {
        if profile.id == BotRegistry.onboardingGuideProfileId || profile.source == "guide" {
            return proceduralPack(for: profile)
        }

        if profile.source != "orca-named",
           HarnessIdNormalizer.orcaNamedBotSlug(from: profile.id) == nil,
           let harness = HarnessIdNormalizer.normalize(profile.id),
           harness.isFirstClass {
            return resolveHarness(for: harness, config: config).pack
        }

        lock.lock()
        let current = _discovery
        lock.unlock()

        let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: profile.id)
        let explicit = config.botPets[profile.id]
            ?? (orcaSlug.flatMap { config.botPets[$0] })
            ?? profile.petPackId

        if let explicit, !explicit.isEmpty {
            let lowerExplicit = explicit.lowercased()
            if lowerExplicit == Self.proceduralPackToken {
                return proceduralPack(for: profile)
            }
            if lowerExplicit.hasPrefix(Self.modelPackPrefix) {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: true) {
                    return modelMatched
                }
            } else if lowerExplicit.hasPrefix(Self.preinstalledPrefix) {
                if let preMatched = findPreinstalledPack(query: explicit, in: current) {
                    return preMatched
                }
            } else {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: false) {
                    return modelMatched
                }
                if let matched = findExplicitUserOrPathPack(query: explicit, in: current) {
                    return matched
                }
                if let preMatched = findPreinstalledPack(query: explicit, in: current) {
                    return preMatched
                }
            }
        }

        let userPacks = current.userPacks
        if let nameMatched = findNameMatchedPack(for: profile, in: userPacks) {
            return nameMatched
        }

        if !userPacks.isEmpty {
            let hashKey = orcaSlug ?? profile.id
            let idx = Int(StableHash.fnv1a64(hashKey) % UInt64(userPacks.count))
            return userPacks[idx]
        }

        return proceduralPack(for: profile)
    }

    public func proceduralPack(for profile: BotProfile) -> LoadedPetPack {
        let cacheKey = "profile|\(profile.id)|\(profile.source)|\(profile.accentColorHex)|\(profile.displayName)"
        lock.lock()
        if let cached = proceduralCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let generated = ProceduralPetGenerator.generatePack(for: profile)
        lock.lock()
        proceduralCache[cacheKey] = generated
        lock.unlock()
        return generated
    }

    public func proceduralPack(
        for harness: HarnessID,
        accentColorHex: String? = nil,
        outlineColorHex: String? = nil,
        displayName: String? = nil
    ) -> LoadedPetPack {
        let accent = accentColorHex.flatMap { BotRGB(hexString: $0)?.hexString } ?? harness.defaultAccentColorHex
        let outline = outlineColorHex.flatMap { BotRGB(hexString: $0)?.hexString } ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
        let label = displayName ?? harness.displayName
        let cacheKey = "harness|\(harness.rawValue)|\(accent)|\(outline)|\(label)"
        lock.lock()
        if let cached = proceduralCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let generated = ProceduralPetGenerator.generatePack(
            for: harness,
            accentColorHex: accent,
            outlineColorHex: outline,
            displayName: label
        )
        lock.lock()
        proceduralCache[cacheKey] = generated
        lock.unlock()
        return generated
    }

    private func resolveProxyVisualPack(
        for proxyProfile: BotProfile,
        slug: String,
        config: StageConfig,
        current: PetDiscoveryResult
    ) -> LoadedPetPack {
        let explicit = config.botPets["\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"]
            ?? config.botPets[slug]
            ?? proxyProfile.petPackId
        if let explicit, !explicit.isEmpty {
            let lowerExplicit = explicit.lowercased()
            if lowerExplicit == Self.proceduralPackToken {
                return proceduralPack(for: proxyProfile)
            }
            if lowerExplicit.hasPrefix(Self.modelPackPrefix) {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: true) {
                    return modelMatched
                }
            } else {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: false) {
                    return modelMatched
                }
                if let matched = findExplicitUserOrPathPack(query: explicit, in: current) {
                    return matched
                }
            }
        }
        let userPacks = current.userPacks
        let lookupProfile = BotProfile(
            id: slug,
            displayName: proxyProfile.displayName,
            accentColorHex: proxyProfile.accentColorHex,
            petPackId: proxyProfile.petPackId,
            source: "proxy"
        )
        if let nameMatched = findNameMatchedPack(for: lookupProfile, in: userPacks) {
            return nameMatched
        }
        return proceduralPack(for: lookupProfile)
    }

    private func findModelPack(
        query rawQuery: String,
        in current: PetDiscoveryResult,
        requirePrefix: Bool
    ) -> LoadedPetPack? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let lower = query.lowercased()

        if lower.hasPrefix(Self.modelPackPrefix) {
            let assetId = String(lower.dropFirst(Self.modelPackPrefix.count))
            guard !assetId.isEmpty else { return nil }
            return current.modelPacksByAssetId[assetId]
        }
        guard !requirePrefix else { return nil }

        if let byAssetId = current.modelPacksByAssetId[lower] {
            return byAssetId
        }
        for pack in current.modelPacks where pack.id.lowercased() == lower {
            return pack
        }
        return nil
    }

    private func findPreinstalledPack(query rawQuery: String, in current: PetDiscoveryResult) -> LoadedPetPack? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let lower = query.lowercased()

        let strippedPrefix = lower.hasPrefix(Self.preinstalledPrefix)
            ? String(lower.dropFirst(Self.preinstalledPrefix.count))
            : lower

        if let harness = HarnessIdNormalizer.normalize(strippedPrefix),
           let pack = current.preinstalledByHarness[harness] {
            return pack
        }
        for pack in current.preinstalledPacks where pack.id.lowercased() == lower {
            return pack
        }
        return nil
    }

    private func findExplicitUserOrPathPack(query rawQuery: String, in current: PetDiscoveryResult) -> LoadedPetPack? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let lower = query.lowercased()
        let stripped = lower.hasSuffix(".codex-pet") ? String(lower.dropLast(".codex-pet".count)) : lower

        for pack in current.userPacks {
            let packIdLower = pack.id.lowercased()
            let dirLower = pack.directoryName.lowercased()
            let dirStripped = dirLower.hasSuffix(".codex-pet") ? String(dirLower.dropLast(".codex-pet".count)) : dirLower
            if packIdLower == lower || dirLower == lower || dirStripped == stripped || pack.bundlePath == query {
                return pack
            }
        }

        let expanded = (query as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            lock.lock()
            if let cached = explicitPathCache[expanded] {
                lock.unlock()
                return cached
            }
            if failedExplicitPaths.contains(expanded) {
                lock.unlock()
                return nil
            }
            lock.unlock()

            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            if let loaded = try? PetAssetLoader.loadPack(
                bundleURL: url,
                allowedOwnerUIDs: [getuid()],
                source: .explicitPath
            ) {
                lock.lock()
                explicitPathCache[expanded] = loaded
                lock.unlock()
                return loaded
            } else {
                lock.lock()
                failedExplicitPaths.insert(expanded)
                lock.unlock()
            }
        }
        return nil
    }

    private func findNameMatchedPack(for profile: BotProfile, in packs: [LoadedPetPack]) -> LoadedPetPack? {
        guard !packs.isEmpty else { return nil }
        let idNeedle = (HarnessIdNormalizer.orcaNamedBotSlug(from: profile.id) ?? profile.id).lowercased()
        let needles = Array(Set([
            idNeedle,
            profile.displayName.lowercased()
        ].filter { $0.count >= 2 }))
        guard !needles.isEmpty else { return nil }

        // Pass 1: exact token / word-boundary match
        for pack in packs {
            let tokens = tokenize(pack.id) + tokenize(pack.directoryName) + tokenize(pack.manifest.displayName)
            let tokenSet = Set(tokens)
            for needle in needles where tokenSet.contains(needle) {
                return pack
            }
        }

        // Pass 2: case-insensitive substring match
        for pack in packs {
            let haystacks = [
                pack.id.lowercased(),
                pack.directoryName.lowercased(),
                pack.manifest.displayName.lowercased()
            ]
            for needle in needles where haystacks.contains(where: { $0.contains(needle) }) {
                return pack
            }
        }
        return nil
    }

    private func tokenize(_ raw: String) -> [String] {
        raw.lowercased()
            .replacingOccurrences(of: ".codex-pet", with: "")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !$0.isEmpty }
    }
}
