import CoreGraphics
import Foundation
import ImageIO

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

public struct PetManifest: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let description: String?
    public let spritesheetPath: String
    public let frame: PetFrameSize
    public let fps: Double?
    public let defaultAnimation: String?
    public let animations: [String: PetAnimationSpec]

    public init(
        id: String,
        displayName: String,
        description: String? = nil,
        spritesheetPath: String,
        frame: PetFrameSize,
        fps: Double? = nil,
        defaultAnimation: String? = "idle",
        animations: [String: PetAnimationSpec]
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.spritesheetPath = spritesheetPath
        self.frame = frame
        self.fps = fps
        self.defaultAnimation = defaultAnimation
        self.animations = animations
    }
}

public final class LoadedPetPack: @unchecked Sendable {
    public let id: String
    public let directoryName: String
    public let bundlePath: String
    public let isProcedural: Bool
    public let manifest: PetManifest
    public let sheet: CGImage
    public let framesByAnimation: [PetAnimationName: [CGImage]]
    public let durationsByAnimation: [PetAnimationName: [Double]]

    public init(
        id: String,
        directoryName: String,
        bundlePath: String,
        isProcedural: Bool = false,
        manifest: PetManifest,
        sheet: CGImage,
        framesByAnimation: [PetAnimationName: [CGImage]],
        durationsByAnimation: [PetAnimationName: [Double]]
    ) {
        self.id = id
        self.directoryName = directoryName
        self.bundlePath = bundlePath
        self.isProcedural = isProcedural
        self.manifest = manifest
        self.sheet = sheet
        self.framesByAnimation = framesByAnimation
        self.durationsByAnimation = durationsByAnimation
    }

    public func frame(for animation: PetAnimationName, index: Int) -> CGImage? {
        if let list = framesByAnimation[animation], !list.isEmpty {
            let safeIndex = ((index % list.count) + list.count) % list.count
            return list[safeIndex]
        }
        if let idle = framesByAnimation[.idle], !idle.isEmpty {
            let safeIndex = ((index % idle.count) + idle.count) % idle.count
            return idle[safeIndex]
        }
        return framesByAnimation.values.first?.first
    }

    public func durations(for animation: PetAnimationName) -> [Double] {
        if let list = durationsByAnimation[animation], !list.isEmpty {
            return list
        }
        return durationsByAnimation[.idle] ?? [0.15]
    }

    public func jsonSummary(sanitized: Bool = false) -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "displayName": manifest.displayName,
            "display_name": manifest.displayName,
            "directoryName": directoryName,
            "isProcedural": isProcedural,
            "frameWidth": manifest.frame.width,
            "frameHeight": manifest.frame.height
        ]
        if !sanitized {
            dict["bundlePath"] = bundlePath
        }
        return dict
    }
}

public struct PetDiscoveryResult: @unchecked Sendable {
    public let packs: [LoadedPetPack]
    public let scannedDirectories: [String]
    public let errors: [String: String]

    public var loadedCount: Int { packs.count }

    public init(
        packs: [LoadedPetPack],
        scannedDirectories: [String],
        errors: [String: String]
    ) {
        self.packs = packs
        self.scannedDirectories = scannedDirectories
        self.errors = errors
    }
}

public enum PetAssetLoader {
    public static var orcaCustomSidekicksDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/orca/sidekicks/custom", isDirectory: true)
    }

    public static var orcaStampsPetsDirectory: URL {
        BotRegistry.defaultBotsDirectory
            .appendingPathComponent("stamps/pets", isDirectory: true)
    }

    /// Resolves pet scan directories in priority order:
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

    /// Recursively scans up to depth 2 in each directory for bundles containing `pet.json`.
    public static func discoverAll(in directories: [URL]) -> PetDiscoveryResult {
        var loadedPacks: [LoadedPetPack] = []
        var seenIds: Set<String> = []
        var seenRealPaths: Set<String> = []
        var errors: [String: String] = [:]
        let scanned = directories.map { $0.path }

        for dir in directories {
            let bundleURLs = findPetBundleDirectories(under: dir, maxDepth: 2)
            for bundleURL in bundleURLs {
                let resolvedPath = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenRealPaths.insert(resolvedPath).inserted else { continue }
                do {
                    let pack = try loadPack(bundleURL: bundleURL)
                    let key = pack.id.lowercased()
                    if seenIds.insert(key).inserted {
                        loadedPacks.append(pack)
                    }
                } catch {
                    errors[PathRedactor.redact(resolvedPath)] = error.localizedDescription
                }
            }
        }

        return PetDiscoveryResult(packs: loadedPacks, scannedDirectories: scanned, errors: errors)
    }

    public static func findPetBundleDirectories(under root: URL, maxDepth: Int = 2) -> [URL] {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        var found: [URL] = []
        var visitedDirs: Set<String> = []

        func visit(_ current: URL, depth: Int) {
            let realDir = current.resolvingSymlinksInPath().standardizedFileURL
            guard visitedDirs.insert(realDir.path).inserted else { return }

            let manifestURL = realDir.appendingPathComponent("pet.json")
            if fm.fileExists(atPath: manifestURL.path) {
                found.append(current)
                return
            }
            guard depth < maxDepth else { return }
            guard let children = try? fm.contentsOfDirectory(
                at: realDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let resolvedChild = child.resolvingSymlinksInPath().standardizedFileURL
                var childIsDir: ObjCBool = false
                if fm.fileExists(atPath: resolvedChild.path, isDirectory: &childIsDir), childIsDir.boolValue {
                    visit(child, depth: depth + 1)
                }
            }
        }

        visit(root, depth: 0)
        return found
    }

    public static let maxFrameDimension: Int = 1024
    public static let maxFramesPerAnimation: Int = 256

    public static func loadPack(bundleURL: URL) throws -> LoadedPetPack {
        let canonicalBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let bundlePrefix = canonicalBundle.path.hasSuffix("/") ? canonicalBundle.path : (canonicalBundle.path + "/")

        let manifestURL = canonicalBundle.appendingPathComponent("pet.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PetManifest.self, from: manifestData)

        let rawSheetURL = canonicalBundle.appendingPathComponent(manifest.spritesheetPath)
        let canonicalSheetURL = rawSheetURL.resolvingSymlinksInPath().standardizedFileURL
        guard canonicalSheetURL.path.hasPrefix(bundlePrefix) else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Spritesheet path escapes pet bundle directory"]
            )
        }

        guard let source = CGImageSourceCreateWithURL(canonicalSheetURL as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to decode spritesheet"]
            )
        }

        let fw = manifest.frame.width
        let fh = manifest.frame.height
        guard fw >= 1, fw <= maxFrameDimension, fh >= 1, fh <= maxFrameDimension else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid frame dimensions \(fw)x\(fh) (must be 1...\(maxFrameDimension))"]
            )
        }

        let sheetBounds = CGRect(x: 0, y: 0, width: sheet.width, height: sheet.height)
        let fallbackDuration = 1.0 / max(1.0, min(60.0, manifest.fps ?? 8.0))
        var framesMap: [PetAnimationName: [CGImage]] = [:]
        var durationsMap: [PetAnimationName: [Double]] = [:]

        for animName in PetAnimationName.allCases {
            guard let spec = manifest.animations[animName.rawValue],
                  spec.row >= 0,
                  spec.frames >= 1,
                  spec.frames <= maxFramesPerAnimation else {
                continue
            }
            var frames: [CGImage] = []
            frames.reserveCapacity(spec.frames)
            for col in 0..<spec.frames {
                let cropRect = CGRect(
                    x: col * fw,
                    y: spec.row * fh,
                    width: fw,
                    height: fh
                )
                guard cropRect.minX >= 0,
                      cropRect.minY >= 0,
                      cropRect.maxX <= sheetBounds.maxX,
                      cropRect.maxY <= sheetBounds.maxY else {
                    break
                }
                if let cropped = sheet.cropping(to: cropRect) {
                    frames.append(cropped)
                }
            }
            if !frames.isEmpty {
                framesMap[animName] = frames
                var durs: [Double] = []
                durs.reserveCapacity(frames.count)
                for idx in 0..<frames.count {
                    if let msList = spec.frameDurationsMs, idx < msList.count, msList[idx] > 0 {
                        durs.append(min(max(Double(msList[idx]) / 1000.0, 0.02), 10.0))
                    } else {
                        durs.append(fallbackDuration)
                    }
                }
                durationsMap[animName] = durs
            }
        }

        guard !framesMap.isEmpty else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No valid animation frames within spritesheet bounds"]
            )
        }

        let packId = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? bundleURL.lastPathComponent
            : manifest.id

        return LoadedPetPack(
            id: packId,
            directoryName: bundleURL.lastPathComponent,
            bundlePath: canonicalBundle.path,
            isProcedural: false,
            manifest: manifest,
            sheet: sheet,
            framesByAnimation: framesMap,
            durationsByAnimation: durationsMap
        )
    }
}

public final class PetResolver: @unchecked Sendable {
    public static let proceduralPackToken = "__procedural__"

    public private(set) var discovery: PetDiscoveryResult
    private var explicitPathCache: [String: LoadedPetPack] = [:]
    private var failedExplicitPaths: Set<String> = []
    private var proceduralCache: [String: LoadedPetPack] = [:]

    public init(discovery: PetDiscoveryResult) {
        self.discovery = discovery
    }

    public func updateDiscovery(_ next: PetDiscoveryResult) {
        discovery = next
        explicitPathCache.removeAll()
        failedExplicitPaths.removeAll()
    }

    public var discoveredPackIds: Set<String> {
        Set(discovery.packs.map { $0.id.lowercased() })
    }

    /// Resolves a pet pack for `profile` using strict priority:
    /// 1. Explicit `config.botPets[botId]` (pack id, directory name, absolute path, or `"__procedural__"`)
    /// 2. Smart name matching (word-boundary first, then case-insensitive substring)
    /// 3. Deterministic assignment across all discovered `.codex-pet` packs
    /// 4. Built-in procedural 16-bit pixel sprite fallback (zero external assets required)
    public func resolvePack(for profile: BotProfile, config: StageConfig) -> LoadedPetPack {
        let explicit = config.botPets[profile.id] ?? profile.petPackId
        if let explicit, !explicit.isEmpty {
            if explicit.lowercased() == Self.proceduralPackToken {
                return proceduralPack(for: profile)
            }
            if let matched = findExplicitPack(query: explicit) {
                return matched
            }
        }

        if let nameMatched = findNameMatchedPack(for: profile) {
            return nameMatched
        }

        if !discovery.packs.isEmpty {
            let idx = Int(StableHash.fnv1a64(profile.id) % UInt64(discovery.packs.count))
            return discovery.packs[idx]
        }

        return proceduralPack(for: profile)
    }

    public func proceduralPack(for profile: BotProfile) -> LoadedPetPack {
        let cacheKey = "\(profile.id)|\(profile.accentColorHex)"
        if let cached = proceduralCache[cacheKey] {
            return cached
        }
        let generated = ProceduralPetGenerator.generatePack(for: profile)
        proceduralCache[cacheKey] = generated
        return generated
    }

    private func findExplicitPack(query rawQuery: String) -> LoadedPetPack? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let lower = query.lowercased()
        let stripped = lower.hasSuffix(".codex-pet") ? String(lower.dropLast(".codex-pet".count)) : lower

        for pack in discovery.packs {
            let packIdLower = pack.id.lowercased()
            let dirLower = pack.directoryName.lowercased()
            let dirStripped = dirLower.hasSuffix(".codex-pet") ? String(dirLower.dropLast(".codex-pet".count)) : dirLower
            if packIdLower == lower || dirLower == lower || dirStripped == stripped || pack.bundlePath == query {
                return pack
            }
        }

        let expanded = (query as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            if let cached = explicitPathCache[expanded] {
                return cached
            }
            if failedExplicitPaths.contains(expanded) {
                return nil
            }
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            if let loaded = try? PetAssetLoader.loadPack(bundleURL: url) {
                explicitPathCache[expanded] = loaded
                return loaded
            } else {
                failedExplicitPaths.insert(expanded)
            }
        }
        return nil
    }

    private func findNameMatchedPack(for profile: BotProfile) -> LoadedPetPack? {
        guard !discovery.packs.isEmpty else { return nil }
        let needles = Array(Set([
            profile.id.lowercased(),
            profile.displayName.lowercased()
        ].filter { $0.count >= 2 }))
        guard !needles.isEmpty else { return nil }

        // Pass 1: exact token / word-boundary match
        for pack in discovery.packs {
            let tokens = tokenize(pack.id) + tokenize(pack.directoryName) + tokenize(pack.manifest.displayName)
            let tokenSet = Set(tokens)
            for needle in needles {
                if tokenSet.contains(needle) {
                    return pack
                }
            }
        }

        // Pass 2: case-insensitive substring match
        for pack in discovery.packs {
            let haystacks = [
                pack.id.lowercased(),
                pack.directoryName.lowercased(),
                pack.manifest.displayName.lowercased()
            ]
            for needle in needles {
                if haystacks.contains(where: { $0.contains(needle) }) {
                    return pack
                }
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
