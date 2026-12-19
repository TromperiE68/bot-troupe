import CoreGraphics
import Darwin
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
    /// Optional Phase-2 extended animation rows (e.g. `thinking`, `coding`, `asking`, `proud`, `handoff`).
    public let extendedFramesByAnimation: [String: [CGImage]]
    public let extendedDurationsByAnimation: [String: [Double]]

    public init(
        id: String,
        directoryName: String,
        bundlePath: String,
        isProcedural: Bool = false,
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
        if let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey),
           let ext = extendedFramesByAnimation[key], !ext.isEmpty {
            let safeIndex = ((index % ext.count) + ext.count) % ext.count
            return (ext[safeIndex], true)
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
        if let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey),
           let ext = extendedDurationsByAnimation[key], !ext.isEmpty {
            return ext
        }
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

    public static let maxManifestBytes: Int = 262_144 // 256 KiB
    public static let maxFrameDimension: Int = 1024
    public static let maxSpritesheetDimension: Int = 4096
    public static let maxDecodedPixelBytes: Int64 = 32 * 1024 * 1024 // 32 MiB RGBA cap
    public static let maxAnimationRowIndex: Int = 256
    public static let maxFramesPerAnimation: Int = 256
    public static let supportedExtendedAnimationKeys: Set<String> = [
        "thinking", "reading", "coding", "running_cmd", "searching", "compacting", "asking", "proud",
        "handoff", "question", "reply", "dispatch", "worker_done", "collab"
    ]

    public static func normalizeExtendedAnimationKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let norm = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        guard supportedExtendedAnimationKeys.contains(norm) else { return nil }
        return norm
    }

    private static func readBoundedNonSymlinkFile(at url: URL, maxBytes: Int) throws -> Data {
        var lst = stat()
        guard lstat(url.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Asset file must be a regular non-symlink file"]
            )
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Unable to safely open asset file"]
            )
        }
        defer { close(fd) }

        var fst = stat()
        guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Asset file descriptor is not a regular file"]
            )
        }
        guard fst.st_size > 0, fst.st_size <= off_t(maxBytes) else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Asset manifest exceeds maximum allowed size (\(maxBytes) bytes)"]
            )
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
                throw NSError(
                    domain: "OrcaPetStage.PetAssetLoader",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Failed reading asset manifest"]
                )
            }
            if n == 0 { break }
            totalRead += n
        }
        guard totalRead > 0, totalRead <= maxBytes else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Asset manifest exceeds maximum allowed size (\(maxBytes) bytes)"]
            )
        }
        return Data(buffer[0..<totalRead])
    }

    public static func loadPack(bundleURL: URL) throws -> LoadedPetPack {
        let canonicalBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let bundlePrefix = canonicalBundle.path.hasSuffix("/") ? canonicalBundle.path : (canonicalBundle.path + "/")

        let manifestURL = canonicalBundle.appendingPathComponent("pet.json")
        let manifestData = try readBoundedNonSymlinkFile(at: manifestURL, maxBytes: maxManifestBytes)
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

        let fw = manifest.frame.width
        let fh = manifest.frame.height
        guard fw >= 1, fw <= maxFrameDimension, fh >= 1, fh <= maxFrameDimension else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid frame dimensions \(fw)x\(fh) (must be 1...\(maxFrameDimension))"]
            )
        }

        guard let source = CGImageSourceCreateWithURL(canonicalSheetURL as CFURL, nil) else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open spritesheet image source"]
            )
        }

        // Check declared PNG dimensions BEFORE decoding the full bitmap into memory (anti-OOM / image bomb guard).
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let propW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let propH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to read spritesheet pixel dimensions"]
            )
        }
        let (propPixels, propPixelsOverflow) = Int64(propW).multipliedReportingOverflow(by: Int64(propH))
        let (propDecodedBytes, propBytesOverflow) = propPixels.multipliedReportingOverflow(by: 4)
        guard propW >= 1, propW <= maxSpritesheetDimension,
              propH >= 1, propH <= maxSpritesheetDimension,
              !propPixelsOverflow, !propBytesOverflow,
              propDecodedBytes <= maxDecodedPixelBytes else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Spritesheet \(propW)x\(propH) exceeds safety limit"]
            )
        }

        guard let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to decode spritesheet"]
            )
        }

        // Re-verify decoded image bounds against safety cap.
        let (sheetPixels, sheetPixelsOverflow) = Int64(sheet.width).multipliedReportingOverflow(by: Int64(sheet.height))
        let (decodedBytes, decodedBytesOverflow) = sheetPixels.multipliedReportingOverflow(by: 4)
        guard sheet.width >= 1, sheet.width <= maxSpritesheetDimension,
              sheet.height >= 1, sheet.height <= maxSpritesheetDimension,
              !sheetPixelsOverflow, !decodedBytesOverflow,
              decodedBytes <= maxDecodedPixelBytes else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Spritesheet \(sheet.width)x\(sheet.height) exceeds safety limit"]
            )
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
            guard !yOverflow, !maxYOverflow, originY >= 0, maxY <= sheet.height else {
                return nil
            }

            var frames: [CGImage] = []
            frames.reserveCapacity(spec.frames)
            for col in 0..<spec.frames {
                let (originX, xOverflow) = col.multipliedReportingOverflow(by: fw)
                let (maxX, maxXOverflow) = originX.addingReportingOverflow(fw)
                guard !xOverflow, !maxXOverflow, originX >= 0, maxX <= sheet.width else {
                    break
                }
                let cropRect = CGRect(x: originX, y: originY, width: fw, height: fh)
                if let cropped = sheet.cropping(to: cropRect) {
                    frames.append(cropped)
                }
            }
            guard !frames.isEmpty else { return nil }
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

        for animName in PetAnimationName.allCases {
            guard let spec = manifest.animations[animName.rawValue],
                  let (frames, durs) = sliceAnimation(spec: spec) else {
                continue
            }
            framesMap[animName] = frames
            durationsMap[animName] = durs
        }

        // Require at least one valid base animation row before attaching optional extended rows.
        guard !framesMap.isEmpty else {
            throw NSError(
                domain: "OrcaPetStage.PetAssetLoader",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No valid base animation frames within spritesheet bounds"]
            )
        }

        // Load optional Phase-2 extended animation rows in deterministic sorted order.
        var extendedFramesMap: [String: [CGImage]] = [:]
        var extendedDurationsMap: [String: [Double]] = [:]
        for rawKey in manifest.animations.keys.sorted() {
            if baseRawNames.contains(rawKey) { continue }
            guard let spec = manifest.animations[rawKey],
                  let key = normalizeExtendedAnimationKey(rawKey),
                  extendedFramesMap[key] == nil,
                  let (frames, durs) = sliceAnimation(spec: spec) else {
                continue
            }
            extendedFramesMap[key] = frames
            extendedDurationsMap[key] = durs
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
            durationsByAnimation: durationsMap,
            extendedFramesByAnimation: extendedFramesMap,
            extendedDurationsByAnimation: extendedDurationsMap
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
