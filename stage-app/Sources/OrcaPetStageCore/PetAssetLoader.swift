import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

public enum PetPackOriginKind: String, Equatable, Sendable {
    case managedUserImported = "managed_user_imported"
    case externalReadOnly = "external_read_only"
    case preinstalled = "preinstalled"
    case preinstalledModel = "preinstalled_model"
    case procedural = "procedural"

    public var isDeletable: Bool {
        self == .managedUserImported
    }
}

public struct PetPackDeleteResult: Equatable, Sendable {
    public let packId: String
    public let selectionId: String
    public let directoryName: String
    public let deletedPath: String
    public let trashedPath: String?
    public let matchingPackIds: Set<String>
    public let trashedDirectoryPath: String?
    public let trashedEntryName: String?
    public let trashedDirectoryDevice: UInt64?
    public let trashedDirectoryInode: UInt64?

    public init(
        packId: String,
        selectionId: String,
        directoryName: String,
        deletedPath: String,
        trashedPath: String? = nil,
        matchingPackIds: Set<String>,
        trashedDirectoryPath: String? = nil,
        trashedEntryName: String? = nil,
        trashedDirectoryDevice: UInt64? = nil,
        trashedDirectoryInode: UInt64? = nil
    ) {
        self.packId = packId
        self.selectionId = selectionId
        self.directoryName = directoryName
        self.deletedPath = deletedPath
        self.trashedPath = trashedPath
        self.matchingPackIds = matchingPackIds
        self.trashedDirectoryPath = trashedDirectoryPath
        self.trashedEntryName = trashedEntryName
        self.trashedDirectoryDevice = trashedDirectoryDevice
        self.trashedDirectoryInode = trashedDirectoryInode
    }
}

public enum PetPackDeleteError: LocalizedError, Equatable, Sendable {
    case protectedOrigin(PetPackOriginKind)
    case invalidBundlePath(String)
    case invalidManagedRoot(String)
    case symlinkRejected(String)
    case notDirectory(String)
    case ownershipMismatch(String)
    case outsideManagedRoot(String)
    case missingManifest(String)
    case identityChanged(String)
    case removalFailed(String)
    case invalidTreeEntry(String)
    case sharedOrHardlinkedEntry(String)
    case unsafePermissions(String)
    case busy(String)
    case trashLocationMissing(String)
    case restoreFailed(String)
    case stagedPackRecoveryRequired(path: String, detail: String)
    case originalLocationUnconfirmed(String)

    public var errorDescription: String? {
        switch self {
        case .protectedOrigin(let origin):
            return "Cannot delete protected pet pack (origin: \(origin.rawValue))"
        case .invalidBundlePath(let detail):
            return "Invalid pet pack path: \(detail)"
        case .invalidManagedRoot(let detail):
            return "Invalid managed pets root: \(detail)"
        case .symlinkRejected(let path):
            return "Refusing to delete symlinked pet pack path: \(PathRedactor.redact(path))"
        case .notDirectory(let path):
            return "Pet pack path is not a regular directory: \(PathRedactor.redact(path))"
        case .ownershipMismatch(let path):
            return "Pet pack ownership mismatch: \(PathRedactor.redact(path))"
        case .outsideManagedRoot(let path):
            return "Pet pack is outside the managed pets directory: \(PathRedactor.redact(path))"
        case .missingManifest(let path):
            return "Pet pack directory is missing a regular pet.json: \(PathRedactor.redact(path))"
        case .identityChanged(let path):
            return "Pet pack directory changed during verification: \(PathRedactor.redact(path))"
        case .removalFailed(let detail):
            return "Failed to remove pet pack directory: \(detail)"
        case .invalidTreeEntry(let detail):
            return "Pet pack contains an unsupported or symlinked entry: \(detail)"
        case .sharedOrHardlinkedEntry(let path):
            return "Pet pack contains a shared or hardlinked entry: \(PathRedactor.redact(path))"
        case .unsafePermissions(let path):
            return "Pet pack permissions are not private enough: \(PathRedactor.redact(path))"
        case .busy(let path):
            return "Pet pack is already being moved: \(PathRedactor.redact(path))"
        case .trashLocationMissing(let path):
            return "The system did not return the Trash location for: \(PathRedactor.redact(path))"
        case .restoreFailed(let detail):
            return "Failed to restore the pet pack from Trash: \(detail)"
        case .stagedPackRecoveryRequired(let path, let detail):
            return "Verified original pet pack is preserved at \(PathRedactor.redact(path)); manual recovery required: \(detail)"
        case .originalLocationUnconfirmed(let detail):
            return "Verified original pet pack location is unconfirmed; no guessed recovery path is reported: \(detail)"
        }
    }
}

/// Holds an open descriptor to the original pack directory plus its verified identity.
/// F_GETPATH resolves the object's current path even after an external rename/move, and the
/// location is accepted only after re-verifying the open inode, path entry and manifest/tree.
final class PetPackOriginalLease: @unchecked Sendable {
    let fd: Int32
    let identity: ManagedPetPackIdentity

    init(fd: Int32, identity: ManagedPetPackIdentity) {
        self.fd = fd
        self.identity = identity
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    func verifiedLocation() -> URL? {
        var fdSt = stat()
        guard fstat(fd, &fdSt) == 0,
              (fdSt.st_mode & S_IFMT) == S_IFDIR,
              UInt64(fdSt.st_dev) == identity.device,
              UInt64(fdSt.st_ino) == identity.inode else {
            return nil
        }
        var pathBuffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        var candidates: [String] = []
        if fcntl(fd, F_GETPATH, &pathBuffer) == 0 {
            let path = String(cString: pathBuffer)
            if path.hasPrefix("/"), !path.contains("\0") {
                candidates.append(path)
            }
        }
        // Inode-addressed fallback remains valid even if the original's parent path was replaced.
        candidates.append("/.vol/\(identity.device)/\(identity.inode)")
        for path in candidates {
            var pathSt = stat()
            guard lstat(path, &pathSt) == 0,
                  (pathSt.st_mode & S_IFMT) == S_IFDIR,
                  UInt64(pathSt.st_dev) == identity.device,
                  UInt64(pathSt.st_ino) == identity.inode else {
                continue
            }
            guard (try? PetAssetLoader.validateOriginalLeaseFD(
                fd,
                displayPath: path,
                identity: identity
            )) != nil else {
                continue
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }
}

/// Retains the original pack descriptor across the asynchronous config write so rollback can
/// locate and re-verify the original even if the Trash entry was renamed/replaced meanwhile.
final class PetPackTrashTransaction: @unchecked Sendable {
    let deleteResult: PetPackDeleteResult
    let originalLease: PetPackOriginalLease

    init(deleteResult: PetPackDeleteResult, originalLease: PetPackOriginalLease) {
        self.deleteResult = deleteResult
        self.originalLease = originalLease
    }

    func verifiedOriginalLocation() -> URL? {
        originalLease.verifiedLocation()
    }
}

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
    /// Optional pure filename (e.g. `"spritesheet_extra.webp"`) in the same pack directory
    /// for v0.6 dual-sheet packs. `nil` uses the manifest's primary `spritesheetPath`.
    public let spritesheetPath: String?
    /// Optional explicit loop flag (`nil` preserves legacy looping behavior).
    public let loop: Bool?

    public init(
        row: Int,
        frames: Int,
        frameDurationsMs: [Int]? = nil,
        spritesheetPath: String? = nil,
        loop: Bool? = nil
    ) {
        self.row = row
        self.frames = frames
        self.frameDurationsMs = frameDurationsMs
        self.spritesheetPath = spritesheetPath
        self.loop = loop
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
    /// Optional extended animation rows (e.g. `thinking`, `coding`, `asking`, `proud`, `handoff`, and v0.6 extra-sheet rows).
    public let extendedFramesByAnimation: [String: [CGImage]]
    public let extendedDurationsByAnimation: [String: [Double]]
    /// Optional loop flags declared per base animation row (absent key defaults to `true`).
    public let baseLoopsByAnimation: [PetAnimationName: Bool]
    /// Optional loop flags declared per extended animation key (absent key defaults to `true`).
    public let extendedLoopsByAnimation: [String: Bool]
    /// Non-fatal diagnostics recorded while loading optional secondary spritesheets or extended rows.
    public let loadWarnings: [String]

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

    /// Classifies pack provenance against `managedPetsDir` (default `~/.config/orca-pet-stage/pets`).
    /// Only non-symlink direct child directories of `managedPetsDir` containing a regular `pet.json`
    /// resolve to `.managedUserImported` and are eligible for in-app deletion.
    public func originKind(
        managedPetsDir: URL = PetAssetLoader.defaultManagedPetsDirectory
    ) -> PetPackOriginKind {
        if isProcedural {
            return .procedural
        }
        switch source {
        case .procedural:
            return .procedural
        case .preinstalled:
            return .preinstalled
        case .preinstalledModel:
            return .preinstalledModel
        case .explicitPath:
            return .externalReadOnly
        case .userDirectory:
            do {
                _ = try PetAssetLoader.verifyManagedUserPackForDeletion(
                    pack: self,
                    managedRootURL: managedPetsDir
                )
                return .managedUserImported
            } catch {
                return .externalReadOnly
            }
        }
    }

    /// True only when this pack resolves to `.managedUserImported` under `managedPetsDir`.
    public func isDeletable(
        managedPetsDir: URL = PetAssetLoader.defaultManagedPetsDirectory
    ) -> Bool {
        originKind(managedPetsDir: managedPetsDir).isDeletable
    }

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
        extendedDurationsByAnimation: [String: [Double]] = [:],
        baseLoopsByAnimation: [PetAnimationName: Bool] = [:],
        extendedLoopsByAnimation: [String: Bool] = [:],
        loadWarnings: [String] = []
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
        self.baseLoopsByAnimation = baseLoopsByAnimation
        self.extendedLoopsByAnimation = extendedLoopsByAnimation
        self.loadWarnings = loadWarnings
    }

    public func shouldLoop(for animation: PetAnimationName) -> Bool {
        baseLoopsByAnimation[animation] ?? true
    }

    public func shouldLoopExtendedAnimation(_ rawKey: String?) -> Bool {
        guard let key = PetAssetLoader.normalizeExtendedAnimationKey(rawKey) else { return true }
        return extendedLoopsByAnimation[key] ?? true
    }

    public func shouldLoop(for animation: PetAnimationName, preferredExtendedKey: String?) -> Bool {
        if let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey) {
            if animation.isLocomotion {
                if LoadedPetPack.isMatchingLocomotionExtendedKey(key, for: animation),
                   extendedFramesByAnimation[key]?.isEmpty == false {
                    return extendedLoopsByAnimation[key] ?? true
                }
            } else {
                if extendedFramesByAnimation[key]?.isEmpty == false {
                    return extendedLoopsByAnimation[key] ?? true
                }
                if key == "collab", extendedFramesByAnimation["handoff"]?.isEmpty == false {
                    return extendedLoopsByAnimation["handoff"] ?? true
                }
                if let fallbackBase = PetAssetLoader.extendedAliasBaseFallback(for: key),
                   framesByAnimation[fallbackBase]?.isEmpty == false {
                    return baseLoopsByAnimation[fallbackBase] ?? true
                }
            }
        }
        return baseLoopsByAnimation[animation] ?? true
    }

    private static func isMatchingLocomotionExtendedKey(_ normalizedKey: String, for animation: PetAnimationName) -> Bool {
        switch animation {
        case .runningRight: return normalizedKey == "walking_right"
        case .runningLeft: return normalizedKey == "walking_left"
        default: return false
        }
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
        // Keep horizontal locomotion sprites strictly separated from static office extended poses,
        // while allowing matching `walking_right`/`walking_left` locomotion extended rows.
        if let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey) {
            if animation.isLocomotion {
                if LoadedPetPack.isMatchingLocomotionExtendedKey(key, for: animation),
                   let ext = extendedFramesByAnimation[key], !ext.isEmpty {
                    let safeIndex = ((index % ext.count) + ext.count) % ext.count
                    return (ext[safeIndex], true)
                }
            } else {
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
        if let key = PetAssetLoader.normalizeExtendedAnimationKey(preferredExtendedKey) {
            if animation.isLocomotion {
                if LoadedPetPack.isMatchingLocomotionExtendedKey(key, for: animation),
                   let ext = extendedDurationsByAnimation[key], !ext.isEmpty {
                    return ext
                }
            } else {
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

    /// Exact 19-row / 113-frame primary spritesheet specification aligned with `docs/pets.md`
    /// (v0.6 dual-sheet packs add 12 rows / 54 frames in `spritesheet_extra.webp` for 31 rows / 167 frames total).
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
        "handoff", "question", "reply", "dispatch", "worker_done", "collab",
        "walking_right", "walking_left", "dozing", "sleeping",
        "transition_work_in", "transition_work_out", "transition_sleep_in", "transition_wake_up"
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
            || (first.value >= 0x61 && first.value <= 0x7A)
        guard firstOK else { return false }
        return scalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39)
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

    public static var defaultManagedPetsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/orca-pet-stage/pets", isDirectory: true)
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
        func decodeVerifiedImage(data: Data, enforceNativeDimensions: Bool) throws -> CGImage {
            guard let src = CGImageSourceCreateWithData(data as CFData, imageOptions as CFDictionary) else {
                throw loaderError(1, "Failed to open spritesheet image source")
            }
            guard CGImageSourceGetCount(src) == 1 else {
                throw loaderError(11, "Spritesheet must contain exactly 1 static image frame")
            }
            // Verify declared image dimensions BEFORE decoding the full bitmap (anti-OOM / image bomb guard).
            guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, imageOptions as CFDictionary) as? [CFString: Any],
                  let pW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let pH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
                throw loaderError(1, "Failed to read spritesheet pixel dimensions")
            }
            let (pPixels, pPixelsOverflow) = Int64(pW).multipliedReportingOverflow(by: Int64(pH))
            let (pDecodedBytes, pBytesOverflow) = pPixels.multipliedReportingOverflow(by: 4)
            guard pW >= 1, pW <= maxSpritesheetDimension,
                  pH >= 1, pH <= maxSpritesheetDimension,
                  !pPixelsOverflow, !pBytesOverflow,
                  pDecodedBytes <= maxDecodedPixelBytes else {
                throw loaderError(5, "Spritesheet \(pW)x\(pH) exceeds safety limit")
            }
            if enforceNativeDimensions {
                guard pW == nativeSheetWidth, pH == nativeSheetHeight else {
                    throw loaderError(10, "Preinstalled spritesheet dimensions must be \(nativeSheetWidth)x\(nativeSheetHeight)")
                }
            }
            guard let decoded = CGImageSourceCreateImageAtIndex(src, 0, imageOptions as CFDictionary) else {
                throw loaderError(1, "Failed to decode spritesheet")
            }
            let (dPixels, dPixelsOverflow) = Int64(decoded.width).multipliedReportingOverflow(by: Int64(decoded.height))
            let (dBytes, dBytesOverflow) = dPixels.multipliedReportingOverflow(by: 4)
            guard decoded.width >= 1, decoded.width <= maxSpritesheetDimension,
                  decoded.height >= 1, decoded.height <= maxSpritesheetDimension,
                  decoded.width == pW, decoded.height == pH,
                  !dPixelsOverflow, !dBytesOverflow,
                  dBytes <= maxDecodedPixelBytes else {
                throw loaderError(5, "Decoded spritesheet \(decoded.width)x\(decoded.height) exceeds safety limit")
            }
            return decoded
        }

        let sheet = try decodeVerifiedImage(data: sheetData, enforceNativeDimensions: enforceNativeBundleContract)

        let fallbackDuration = 1.0 / max(1.0, min(60.0, manifest.fps ?? 8.0))
        var framesMap: [PetAnimationName: [CGImage]] = [:]
        var durationsMap: [PetAnimationName: [Double]] = [:]
        var baseLoopsMap: [PetAnimationName: Bool] = [:]
        let baseRawNames = Set(PetAnimationName.allCases.map { $0.rawValue })
        let nativeRowKeys = Set(native19RowLayout.map { $0.key })
        var extraSheetCache: [String: CGImage] = [:]
        var failedExtraSheets: [String: String] = [:]
        var loadWarnings: [String] = []
        let canonicalBundleDir = canonicalizeRealPath(bundlePath)

        func loadExtraSheetIfValid(filename rawFilename: String) -> CGImage? {
            if rawFilename == manifest.spritesheetPath {
                return sheet
            }
            if let cached = extraSheetCache[rawFilename] {
                return cached
            }
            if failedExtraSheets[rawFilename] != nil {
                return nil
            }
            // Enforce pure single filename (no slashes, backslashes, '..', control chars, or surrounding whitespace).
            guard rawFilename == rawFilename.trimmingCharacters(in: .whitespacesAndNewlines),
                  isSafeSingleSegment(rawFilename) else {
                let reason = "Rejected unsafe extra spritesheet filename '\(rawFilename)'"
                failedExtraSheets[rawFilename] = reason
                loadWarnings.append(reason)
                return nil
            }
            // Explicit lstat non-symlink + canonical containment inside the pack directory.
            var trimmedBundle = bundlePath
            while trimmedBundle.count > 1 && trimmedBundle.hasSuffix("/") {
                trimmedBundle.removeLast()
            }
            let extraURLPath = "\(trimmedBundle)/\(rawFilename)"
            var extraLst = stat()
            guard lstat(extraURLPath, &extraLst) == 0 else {
                let reason = "Extra spritesheet '\(rawFilename)' is missing or unreadable"
                failedExtraSheets[rawFilename] = reason
                loadWarnings.append(reason)
                return nil
            }
            guard (extraLst.st_mode & S_IFMT) != S_IFLNK else {
                let reason = "Extra spritesheet symlink rejected: '\(rawFilename)'"
                failedExtraSheets[rawFilename] = reason
                loadWarnings.append(reason)
                return nil
            }
            guard let canonicalDir = canonicalBundleDir,
                  let canonicalExtra = canonicalizeRealPath(extraURLPath),
                  canonicalExtra == "\(canonicalDir)/\(rawFilename)" else {
                let reason = "Extra spritesheet escapes pack directory: '\(rawFilename)'"
                failedExtraSheets[rawFilename] = reason
                loadWarnings.append(reason)
                return nil
            }
            do {
                let extraData = try readSafeRelativeFile(
                    fromDirFD: bundleFD,
                    relativePath: rawFilename,
                    maxBytes: maxSpritesheetBytes,
                    allowedOwnerUIDs: allowedOwnerUIDs,
                    exactSingleComponent: rawFilename
                )
                if enforceNativeBundleContract && rawFilename.lowercased().hasSuffix(".webp") {
                    try validateLosslessWebPContainer(extraData)
                }
                let decoded = try decodeVerifiedImage(data: extraData, enforceNativeDimensions: false)
                extraSheetCache[rawFilename] = decoded
                return decoded
            } catch {
                let reason = "Failed loading extra spritesheet '\(rawFilename)': \(error.localizedDescription)"
                failedExtraSheets[rawFilename] = reason
                loadWarnings.append(reason)
                return nil
            }
        }

        func sliceAnimation(spec: PetAnimationSpec, from targetSheet: CGImage) -> ([CGImage], [Double])? {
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
                  originY >= 0, maxY <= targetSheet.height,
                  totalW > 0, totalW <= targetSheet.width else {
                return nil
            }

            var frames: [CGImage] = []
            frames.reserveCapacity(spec.frames)
            for col in 0..<spec.frames {
                let (originX, xOverflow) = col.multipliedReportingOverflow(by: fw)
                let (maxX, maxXOverflow) = originX.addingReportingOverflow(fw)
                guard !xOverflow, !maxXOverflow, originX >= 0, maxX <= targetSheet.width else {
                    return nil
                }
                let cropRect = CGRect(x: originX, y: originY, width: fw, height: fh)
                guard let cropped = targetSheet.cropping(to: cropRect) else {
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
            guard manifest.animations.count >= native19RowLayout.count else {
                throw loaderError(12, "Preinstalled \(label) pack must define at least \(native19RowLayout.count) animation rows")
            }
            for rowSpec in native19RowLayout {
                guard let spec = manifest.animations[rowSpec.key],
                      spec.spritesheetPath == nil || spec.spritesheetPath == manifest.spritesheetPath,
                      spec.row == rowSpec.row,
                      spec.frames == rowSpec.frameCount,
                      let (frames, durs) = sliceAnimation(spec: spec, from: sheet) else {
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
                if let loop = spec.loop {
                    baseLoopsMap[baseName] = loop
                }
            }
        } else {
            for animName in PetAnimationName.allCases {
                guard let spec = manifest.animations[animName.rawValue] else {
                    continue
                }
                let targetSheet: CGImage
                if let altSheet = spec.spritesheetPath, !altSheet.isEmpty {
                    guard let loaded = loadExtraSheetIfValid(filename: altSheet) else {
                        continue
                    }
                    targetSheet = loaded
                } else {
                    targetSheet = sheet
                }
                guard let (frames, durs) = sliceAnimation(spec: spec, from: targetSheet) else {
                    continue
                }
                framesMap[animName] = frames
                durationsMap[animName] = durs
                if let loop = spec.loop {
                    baseLoopsMap[animName] = loop
                }
            }
        }

        // Require at least one valid base animation row before attaching optional extended rows.
        guard !framesMap.isEmpty else {
            throw loaderError(3, "No valid base animation frames within spritesheet bounds")
        }

        var extendedFramesMap: [String: [CGImage]] = [:]
        var extendedDurationsMap: [String: [Double]] = [:]
        var extendedLoopsMap: [String: Bool] = [:]
        var nativeExtendedFrameCount = 0
        for rawKey in manifest.animations.keys.sorted() {
            if baseRawNames.contains(rawKey) { continue }
            guard let spec = manifest.animations[rawKey] else { continue }
            let isNative19Row = nativeRowKeys.contains(rawKey)
            let isExtraSheetRow = (spec.spritesheetPath != nil && spec.spritesheetPath != manifest.spritesheetPath)
            guard let key = normalizeExtendedAnimationKey(rawKey) else {
                if enforceNativeBundleContract && isNative19Row {
                    throw loaderError(12, "Invalid extended row '\(rawKey)' in preinstalled pack")
                }
                continue
            }
            guard extendedFramesMap[key] == nil else {
                continue
            }
            if enforceNativeBundleContract && !isNative19Row && !isExtraSheetRow {
                throw loaderError(12, "Unexpected primary-sheet row '\(rawKey)' in preinstalled pack")
            }
            let targetSheet: CGImage
            if let altSheet = spec.spritesheetPath, !altSheet.isEmpty {
                guard let loaded = loadExtraSheetIfValid(filename: altSheet) else {
                    if enforceNativeBundleContract && isNative19Row {
                        throw loaderError(12, "Invalid native extended row '\(rawKey)' in preinstalled pack")
                    }
                    // Optional secondary spritesheet failed validation or is missing: skip only this animation.
                    continue
                }
                targetSheet = loaded
            } else {
                targetSheet = sheet
            }
            guard let (frames, durs) = sliceAnimation(spec: spec, from: targetSheet) else {
                if enforceNativeBundleContract && isNative19Row {
                    throw loaderError(12, "Invalid extended row '\(rawKey)' in preinstalled pack")
                }
                if isExtraSheetRow {
                    loadWarnings.append("Skipped out-of-bounds extra animation '\(rawKey)'")
                }
                continue
            }
            extendedFramesMap[key] = frames
            extendedDurationsMap[key] = durs
            if let loop = spec.loop {
                extendedLoopsMap[key] = loop
            }
            if isNative19Row {
                nativeExtendedFrameCount += frames.count
            }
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
            extendedDurationsByAnimation: extendedDurationsMap,
            baseLoopsByAnimation: baseLoopsMap,
            extendedLoopsByAnimation: extendedLoopsMap,
            loadWarnings: loadWarnings
        )

        if enforceNativeBundleContract {
            let primaryFrameCount = framesMap.values.reduce(0) { $0 + $1.count } + nativeExtendedFrameCount
            guard primaryFrameCount == nativeTotalFrameCount else {
                throw loaderError(12, "Preinstalled pack must contain exactly \(nativeTotalFrameCount) frames in primary spritesheet")
            }
        }

        return pack
    }

    // MARK: - Strict Path, Descriptor & Container Validation Helpers

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    /// The real macOS Trash implementation, injectable at app/test boundaries.
    public static func systemTrashItem(at url: URL) throws -> URL? {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
        guard let resultingURL, resultingURL.isFileURL else {
            return nil
        }
        return resultingURL as URL
    }

    /// Safe deletion entry point retained for callers that already hold a loaded pack.
    /// Always requires an explicit trash implementation; tests inject a fake Trash and production
    /// passes `systemTrashItem(at:)` through `SettingsDependencies`.
    @discardableResult
    public static func deleteManagedUserPack(
        pack: LoadedPetPack,
        managedRootURL: URL = defaultManagedPetsDirectory,
        trashItem: @escaping (URL) throws -> URL?
    ) throws -> PetPackDeleteResult {
        let identity = try makeManagedPetPackIdentity(pack: pack, managedRootURL: managedRootURL)
        let matchingIds = Set(
            [identity.packId, identity.selectionId, identity.directoryName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let plan = ManagedPetPackDeletionPlan(
            identity: identity,
            bindings: [],
            matchingPackIds: matchingIds
        )
        return try trashManagedUserPack(
            plan: plan,
            managedRootURL: managedRootURL,
            trashItem: trashItem
        )
    }

    fileprivate struct VerifiedManagedPackTarget {
        let canonicalRootPath: String
        let canonicalPackPath: String
        let directoryName: String
        let device: UInt64
        let inode: UInt64
        let packId: String
        let selectionId: String
        let manifestSHA256: String
    }

    fileprivate static func verifyManagedUserPackForDeletion(
        pack: LoadedPetPack,
        managedRootURL: URL,
        validateTree: Bool = false
    ) throws -> VerifiedManagedPackTarget {
        if pack.isProcedural {
            throw PetPackDeleteError.protectedOrigin(.procedural)
        }
        switch pack.source {
        case .procedural:
            throw PetPackDeleteError.protectedOrigin(.procedural)
        case .preinstalled:
            throw PetPackDeleteError.protectedOrigin(.preinstalled)
        case .preinstalledModel:
            throw PetPackDeleteError.protectedOrigin(.preinstalledModel)
        case .explicitPath:
            throw PetPackDeleteError.protectedOrigin(.externalReadOnly)
        case .userDirectory:
            break
        }

        let rawBundlePath = pack.bundlePath
        guard !rawBundlePath.isEmpty,
              rawBundlePath.hasPrefix("/"),
              !rawBundlePath.contains("\0") else {
            throw PetPackDeleteError.invalidBundlePath("path must be absolute and non-empty")
        }

        // Normalize trailing slashes for lstat/URL checks without resolving symlinks.
        var trimmedBundlePath = rawBundlePath
        while trimmedBundlePath.count > 1 && trimmedBundlePath.hasSuffix("/") {
            trimmedBundlePath.removeLast()
        }
        guard trimmedBundlePath != "/" else {
            throw PetPackDeleteError.invalidBundlePath("root directory is not allowed")
        }

        let rawURL = URL(fileURLWithPath: trimmedBundlePath, isDirectory: true)
        let dirName = rawURL.lastPathComponent
        guard isSafeSingleSegment(dirName) else {
            throw PetPackDeleteError.invalidBundlePath("invalid pack directory name")
        }

        let root = try openValidatedManagedRoot(managedRootURL)
        defer { close(root.rootFD) }

        // Enforce strict direct-child canonical containment under the managed root.
        let parentPath = rawURL.deletingLastPathComponent().path
        guard let canonicalParentPath = canonicalizeRealPath(parentPath),
              canonicalParentPath == root.canonicalPath else {
            throw PetPackDeleteError.outsideManagedRoot(trimmedBundlePath)
        }

        // Open the verified direct child from the trusted root descriptor with O_NOFOLLOW.
        let packFD = dirName.withCString { cName in
            openat(root.rootFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard packFD >= 0 else {
            let err = errno
            var entrySt = stat()
            let entrySymlink = dirName.withCString { cName in
                fstatat(root.rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW) == 0
                    && (entrySt.st_mode & S_IFMT) == S_IFLNK
            }
            if err == ELOOP || entrySymlink {
                throw PetPackDeleteError.symlinkRejected(trimmedBundlePath)
            }
            if err == ENOENT {
                throw PetPackDeleteError.invalidBundlePath("pack directory does not exist or cannot be inspected")
            }
            throw PetPackDeleteError.notDirectory(trimmedBundlePath)
        }
        defer { close(packFD) }

        guard let canonicalPackPath = canonicalizeRealPath(trimmedBundlePath) else {
            throw PetPackDeleteError.invalidBundlePath("unable to resolve canonical pack path")
        }
        let expectedChildPath = "\(root.canonicalPath)/\(dirName)"
        guard canonicalPackPath == expectedChildPath,
              canonicalPackPath.hasPrefix("\(root.canonicalPath)/"),
              canonicalPackPath != root.canonicalPath else {
            throw PetPackDeleteError.outsideManagedRoot(trimmedBundlePath)
        }

        var openSt = stat()
        guard fstat(packFD, &openSt) == 0,
              (openSt.st_mode & S_IFMT) == S_IFDIR else {
            throw PetPackDeleteError.identityChanged(trimmedBundlePath)
        }

        let validated = try validateManagedPackFD(
            packFD,
            displayPath: trimmedBundlePath,
            directoryName: dirName,
            expectedPackId: pack.id,
            expectedManifestHash: nil,
            expectedDevice: nil,
            expectedInode: nil,
            validateTree: validateTree
        )

        return VerifiedManagedPackTarget(
            canonicalRootPath: root.canonicalPath,
            canonicalPackPath: canonicalPackPath,
            directoryName: dirName,
            device: validated.device,
            inode: validated.inode,
            packId: validated.packId,
            selectionId: validated.selectionId,
            manifestSHA256: validated.manifestSHA256
        )
    }

    private struct PackTreeScanState {
        var fileCount = 0
        var totalBytes: Int64 = 0
    }

    private static let maxManagedPackManifestBytes = 256 * 1024
    private static let maxManagedPackFileBytes: Int64 = 64 * 1024 * 1024
    private static let maxManagedPackTotalBytes: Int64 = 256 * 1024 * 1024
    private static let maxManagedPackTreeDepth = 8
    private static let maxManagedPackTreeFiles = 4096
    /// Root-owned macOS standard aliases only; any other symlink in an ancestor path is rejected.
    private static let trustedRootSymlinkTargets: [String: [String]] = [
        "var": ["private", "var"],
        "tmp": ["private", "tmp"],
        "etc": ["private", "etc"],
        "home": ["System", "Volumes", "Data", "home"]
    ]
    private static let trashInFlightLock = NSLock()
    private static var trashInFlightPaths = Set<String>()

    private static func beginTrashInFlight(_ canonicalPath: String) -> Bool {
        trashInFlightLock.lock()
        defer { trashInFlightLock.unlock() }
        guard !trashInFlightPaths.contains(canonicalPath) else { return false }
        trashInFlightPaths.insert(canonicalPath)
        return true
    }

    private static func endTrashInFlight(_ canonicalPath: String) {
        trashInFlightLock.lock()
        trashInFlightPaths.remove(canonicalPath)
        trashInFlightLock.unlock()
    }

    private static func openValidatedManagedRoot(
        _ managedRootURL: URL
    ) throws -> (canonicalPath: String, rootFD: Int32) {
        let rawRootPath = managedRootURL.path
        guard !rawRootPath.isEmpty,
              rawRootPath.hasPrefix("/"),
              !rawRootPath.contains("\0") else {
            throw PetPackDeleteError.invalidManagedRoot("root path must be absolute and non-empty")
        }
        var trimmedRootPath = rawRootPath
        while trimmedRootPath.count > 1 && trimmedRootPath.hasSuffix("/") {
            trimmedRootPath.removeLast()
        }
        guard trimmedRootPath != "/" else {
            throw PetPackDeleteError.invalidManagedRoot("root directory is not allowed")
        }

        let rawComponents = trimmedRootPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !rawComponents.isEmpty,
              rawComponents.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PetPackDeleteError.invalidManagedRoot("root path contains an unsafe component")
        }

        var components = rawComponents
        var currentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw PetPackDeleteError.invalidManagedRoot("unable to open filesystem root")
        }

        // macOS standard top-level aliases (/var, /tmp, /etc, /home) are allowed only when the
        // root-owned symlink still points at its exact canonical target. Any other ancestor
        // symlink is rejected; every component is then opened descriptor-relative with O_NOFOLLOW.
        if let first = components.first, let mapped = trustedRootSymlinkTargets[first] {
            var firstSt = stat()
            let listed = first.withCString { cName in
                fstatat(currentFD, cName, &firstSt, AT_SYMLINK_NOFOLLOW)
            }
            if listed == 0, (firstSt.st_mode & S_IFMT) == S_IFLNK {
                guard firstSt.st_uid == 0, (firstSt.st_mode & 0o022) == 0 else {
                    close(currentFD)
                    throw PetPackDeleteError.symlinkRejected("/\(first)")
                }
                var targetBuffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = first.withCString { cName in
                    readlinkat(currentFD, cName, &targetBuffer, targetBuffer.count - 1)
                }
                guard length > 0 else {
                    close(currentFD)
                    throw PetPackDeleteError.symlinkRejected("/\(first)")
                }
                targetBuffer[Int(length)] = 0
                var target = String(cString: targetBuffer)
                while target.hasPrefix("/") { target.removeFirst() }
                guard target == mapped.joined(separator: "/") else {
                    close(currentFD)
                    throw PetPackDeleteError.symlinkRejected("/\(first)")
                }
                components = mapped + components.dropFirst()
            }
        }

        var walked: [String] = []
        for component in components {
            let prefix = "/" + (walked + [component]).joined(separator: "/")
            var listed = stat()
            let listedRC = component.withCString { cName in
                fstatat(currentFD, cName, &listed, AT_SYMLINK_NOFOLLOW)
            }
            guard listedRC == 0 else {
                close(currentFD)
                throw PetPackDeleteError.invalidManagedRoot("managed pets root path component is missing: \(prefix)")
            }
            let listedType = listed.st_mode & S_IFMT
            if listedType == S_IFLNK {
                close(currentFD)
                throw PetPackDeleteError.symlinkRejected(prefix)
            }
            guard listedType == S_IFDIR else {
                close(currentFD)
                throw PetPackDeleteError.invalidManagedRoot("root path component is not a directory: \(prefix)")
            }
            let nextFD = component.withCString { cName in
                openat(currentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard nextFD >= 0 else {
                let err = errno
                close(currentFD)
                if err == ELOOP {
                    throw PetPackDeleteError.symlinkRejected(prefix)
                }
                throw PetPackDeleteError.invalidManagedRoot("unable to open root path component: \(prefix)")
            }
            var openSt = stat()
            guard fstat(nextFD, &openSt) == 0,
                  openSt.st_dev == listed.st_dev,
                  openSt.st_ino == listed.st_ino else {
                close(nextFD)
                close(currentFD)
                throw PetPackDeleteError.invalidManagedRoot("root path component changed during validation: \(prefix)")
            }
            close(currentFD)
            currentFD = nextFD
            walked.append(component)
        }

        var rootSt = stat()
        guard fstat(currentFD, &rootSt) == 0,
              (rootSt.st_mode & S_IFMT) == S_IFDIR else {
            close(currentFD)
            throw PetPackDeleteError.invalidManagedRoot("managed pets root descriptor is invalid")
        }
        guard rootSt.st_uid == getuid() else {
            close(currentFD)
            throw PetPackDeleteError.ownershipMismatch(trimmedRootPath)
        }
        guard (rootSt.st_mode & 0o022) == 0 else {
            close(currentFD)
            throw PetPackDeleteError.unsafePermissions(trimmedRootPath)
        }

        guard let canonicalRootPath = canonicalizeRealPath(trimmedRootPath),
              canonicalRootPath != "/" else {
            close(currentFD)
            throw PetPackDeleteError.invalidManagedRoot("managed pets root cannot be canonicalized")
        }
        var canonicalSt = stat()
        guard stat(canonicalRootPath, &canonicalSt) == 0,
              canonicalSt.st_dev == rootSt.st_dev,
              canonicalSt.st_ino == rootSt.st_ino else {
            close(currentFD)
            throw PetPackDeleteError.invalidManagedRoot("managed pets root changed during validation")
        }
        return (canonicalRootPath, currentFD)
    }

    private static func readManagedManifestFD(
        _ packFD: Int32,
        displayPath: String,
        directoryName: String
    ) throws -> (manifest: PetManifest, packId: String, selectionId: String, sha256: String) {
        let manifestFD = preinstalledManifestFilename.withCString { cName in
            openat(packFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard manifestFD >= 0 else {
            let err = errno
            if err == ELOOP {
                throw PetPackDeleteError.symlinkRejected("\(displayPath)/pet.json")
            }
            throw PetPackDeleteError.missingManifest(displayPath)
        }
        defer { close(manifestFD) }

        var manifestSt = stat()
        guard fstat(manifestFD, &manifestSt) == 0,
              (manifestSt.st_mode & S_IFMT) == S_IFREG else {
            throw PetPackDeleteError.missingManifest(displayPath)
        }
        guard manifestSt.st_uid == getuid() else {
            throw PetPackDeleteError.ownershipMismatch("\(displayPath)/pet.json")
        }
        guard manifestSt.st_nlink == 1 else {
            throw PetPackDeleteError.sharedOrHardlinkedEntry("\(displayPath)/pet.json")
        }
        guard (manifestSt.st_mode & 0o022) == 0 else {
            throw PetPackDeleteError.unsafePermissions("\(displayPath)/pet.json")
        }
        guard manifestSt.st_size >= 0,
              manifestSt.st_size <= off_t(maxManagedPackManifestBytes) else {
            throw PetPackDeleteError.invalidTreeEntry("pet.json size is outside the allowed range")
        }

        var data = Data()
        data.reserveCapacity(Int(manifestSt.st_size))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < Int(manifestSt.st_size) {
            let remaining = Int(manifestSt.st_size) - data.count
            let chunk = min(buffer.count, remaining)
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                read(manifestFD, raw.baseAddress, chunk)
            }
            if n > 0 {
                data.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw PetPackDeleteError.missingManifest(displayPath)
            }
        }

        let manifest: PetManifest
        do {
            manifest = try JSONDecoder().decode(PetManifest.self, from: data)
        } catch {
            throw PetPackDeleteError.invalidTreeEntry("pet.json is not a valid pack manifest")
        }
        let trimmedId = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let packId = trimmedId.isEmpty ? directoryName : trimmedId
        guard isSafeSingleSegment(packId) else {
            throw PetPackDeleteError.invalidTreeEntry("manifest id is not a safe single segment")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (manifest, packId, packId, digest)
    }

    private static func validateManagedPackFD(
        _ packFD: Int32,
        displayPath: String,
        directoryName: String,
        expectedPackId: String?,
        expectedManifestHash: String?,
        expectedDevice: UInt64?,
        expectedInode: UInt64?,
        validateTree: Bool
    ) throws -> (device: UInt64, inode: UInt64, packId: String, selectionId: String, manifestSHA256: String) {
        var packSt = stat()
        guard fstat(packFD, &packSt) == 0,
              (packSt.st_mode & S_IFMT) == S_IFDIR else {
            throw PetPackDeleteError.notDirectory(displayPath)
        }
        guard packSt.st_uid == getuid() else {
            throw PetPackDeleteError.ownershipMismatch(displayPath)
        }
        guard (packSt.st_mode & 0o022) == 0 else {
            throw PetPackDeleteError.unsafePermissions(displayPath)
        }
        let device = UInt64(packSt.st_dev)
        let inode = UInt64(packSt.st_ino)
        if let expectedDevice, expectedDevice != device {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        if let expectedInode, expectedInode != inode {
            throw PetPackDeleteError.identityChanged(displayPath)
        }

        let manifestResult = try readManagedManifestFD(
            packFD,
            displayPath: displayPath,
            directoryName: directoryName
        )
        if let expectedPackId, manifestResult.packId != expectedPackId {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        if let expectedManifestHash,
           expectedManifestHash.lowercased() != manifestResult.sha256.lowercased() {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        if validateTree {
            var state = PackTreeScanState()
            try validateIndependentPackTree(
                packFD,
                displayPath: displayPath,
                depth: 0,
                state: &state
            )
        }
        return (
            device: device,
            inode: inode,
            packId: manifestResult.packId,
            selectionId: manifestResult.selectionId,
            manifestSHA256: manifestResult.sha256
        )
    }

    fileprivate static func validateOriginalLeaseFD(
        _ packFD: Int32,
        displayPath: String,
        identity: ManagedPetPackIdentity
    ) throws {
        let validated = try validateManagedPackFD(
            packFD,
            displayPath: displayPath,
            directoryName: identity.directoryName,
            expectedPackId: identity.packId,
            expectedManifestHash: identity.manifestSHA256,
            expectedDevice: identity.device,
            expectedInode: identity.inode,
            validateTree: true
        )
        guard validated.selectionId == identity.selectionId else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
    }

    private static func validateIndependentPackTree(
        _ dirFD: Int32,
        displayPath: String,
        depth: Int,
        state: inout PackTreeScanState
    ) throws {
        guard depth <= maxManagedPackTreeDepth else {
            throw PetPackDeleteError.invalidTreeEntry("pack directory nesting is too deep")
        }
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let stream = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            throw PetPackDeleteError.invalidTreeEntry("unable to enumerate pack directory")
        }
        defer { closedir(stream) }

        var names: [String] = []
        while let entryPtr = readdir(stream) {
            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name.isEmpty || name == "." || name == ".." {
                continue
            }
            names.append(name)
        }

        for name in names.sorted() {
            let childPath = "\(displayPath)/\(name)"
            var childSt = stat()
            guard fstatat(dirFD, name, &childSt, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw PetPackDeleteError.invalidTreeEntry("unable to inspect \(name)")
            }
            let type = childSt.st_mode & S_IFMT
            if type == S_IFLNK {
                throw PetPackDeleteError.invalidTreeEntry("symlink \(childPath)")
            }
            if type == S_IFDIR {
                guard childSt.st_uid == getuid() else {
                    throw PetPackDeleteError.ownershipMismatch(childPath)
                }
                guard (childSt.st_mode & 0o022) == 0 else {
                    throw PetPackDeleteError.unsafePermissions(childPath)
                }
                guard depth < maxManagedPackTreeDepth else {
                    throw PetPackDeleteError.invalidTreeEntry("pack directory nesting is too deep")
                }
                let childFD = name.withCString { cName in
                    openat(dirFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard childFD >= 0 else {
                    if errno == ELOOP {
                        throw PetPackDeleteError.symlinkRejected(childPath)
                    }
                    throw PetPackDeleteError.invalidTreeEntry("unable to open subdirectory \(name)")
                }
                do {
                    defer { close(childFD) }
                    var openSt = stat()
                    guard fstat(childFD, &openSt) == 0,
                          openSt.st_dev == childSt.st_dev,
                          openSt.st_ino == childSt.st_ino else {
                        throw PetPackDeleteError.identityChanged(childPath)
                    }
                    try validateIndependentPackTree(
                        childFD,
                        displayPath: childPath,
                        depth: depth + 1,
                        state: &state
                    )
                }
            } else if type == S_IFREG {
                guard childSt.st_uid == getuid() else {
                    throw PetPackDeleteError.ownershipMismatch(childPath)
                }
                guard childSt.st_nlink == 1 else {
                    throw PetPackDeleteError.sharedOrHardlinkedEntry(childPath)
                }
                guard (childSt.st_mode & 0o022) == 0 else {
                    throw PetPackDeleteError.unsafePermissions(childPath)
                }
                guard childSt.st_size >= 0,
                      Int64(childSt.st_size) <= maxManagedPackFileBytes else {
                    throw PetPackDeleteError.invalidTreeEntry("file is too large: \(name)")
                }
                state.fileCount += 1
                state.totalBytes += Int64(childSt.st_size)
                guard state.fileCount <= maxManagedPackTreeFiles else {
                    throw PetPackDeleteError.invalidTreeEntry("pack contains too many files")
                }
                guard state.totalBytes <= maxManagedPackTotalBytes else {
                    throw PetPackDeleteError.invalidTreeEntry("pack is too large")
                }
            } else {
                throw PetPackDeleteError.invalidTreeEntry("unsupported entry \(childPath)")
            }
        }
    }

    /// Captures a stable, fully verified identity for a managed user pack (canonical directory,
    /// device/inode, manifest digest/id, and independent non-symlink file tree).
    public static func makeManagedPetPackIdentity(
        pack: LoadedPetPack,
        managedRootURL: URL = defaultManagedPetsDirectory
    ) throws -> ManagedPetPackIdentity {
        let verified = try verifyManagedUserPackForDeletion(
            pack: pack,
            managedRootURL: managedRootURL,
            validateTree: true
        )
        return ManagedPetPackIdentity(
            canonicalRootPath: verified.canonicalRootPath,
            directoryName: verified.directoryName,
            canonicalPath: verified.canonicalPackPath,
            device: verified.device,
            inode: verified.inode,
            packId: verified.packId,
            selectionId: verified.selectionId,
            manifestSHA256: verified.manifestSHA256
        )
    }

    public static func makeManagedPackDeletionPlan(
        row: ManagedPetPackRow,
        managedRootURL: URL = defaultManagedPetsDirectory
    ) throws -> ManagedPetPackDeletionPlan {
        guard row.originKind == .managedUserImported, row.isDeletable else {
            throw PetPackDeleteError.protectedOrigin(row.originKind)
        }
        guard !row.hasAmbiguousBindings else {
            throw PetPackDeleteError.identityChanged("ambiguous pet-pack bindings")
        }
        guard let identity = row.managedIdentity else {
            throw PetPackDeleteError.invalidBundlePath("managed pack identity is missing")
        }
        let root = try openValidatedManagedRoot(managedRootURL)
        defer { close(root.rootFD) }
        guard identity.canonicalRootPath == root.canonicalPath else {
            throw PetPackDeleteError.outsideManagedRoot(identity.canonicalPath)
        }
        guard isSafeSingleSegment(identity.directoryName) else {
            throw PetPackDeleteError.invalidBundlePath("invalid pack directory name")
        }
        let expectedPath = "\(root.canonicalPath)/\(identity.directoryName)"
        guard identity.canonicalPath == expectedPath else {
            throw PetPackDeleteError.outsideManagedRoot(identity.canonicalPath)
        }
        let matchingIds = Set(
            [identity.packId, identity.selectionId, identity.directoryName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let exactBindings = row.bindings.filter {
            !$0.isAmbiguous && $0.resolvedCanonicalPath == identity.canonicalPath
        }
        return ManagedPetPackDeletionPlan(
            identity: identity,
            bindings: exactBindings,
            matchingPackIds: matchingIds
        )
    }

    private struct PrivateStagingDirectory {
        let name: String
        let path: String
        let fd: Int32
        let device: UInt64
        let inode: UInt64
    }

    private static let stagingDirectoryPrefix = ".orca-pet-stage-staging-"
    private static let stagedPackEntryName = "pack"

    private static func errnoText(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    private static func createPrivateStagingDirectory(
        rootFD: Int32,
        canonicalRootPath: String
    ) throws -> PrivateStagingDirectory {
        for _ in 0..<4 {
            let name = stagingDirectoryPrefix + UUID().uuidString.lowercased()
            let mkdirRC = name.withCString { cName in
                mkdirat(rootFD, cName, 0o700)
            }
            if mkdirRC != 0 {
                if errno == EEXIST { continue }
                throw PetPackDeleteError.removalFailed("unable to create private staging directory: \(errnoText(errno))")
            }
            let stagingFD = name.withCString { cName in
                openat(rootFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard stagingFD >= 0 else {
                let err = errno
                _ = name.withCString { cName in unlinkat(rootFD, cName, AT_REMOVEDIR) }
                throw PetPackDeleteError.removalFailed("unable to open private staging directory: \(errnoText(err))")
            }
            var stagingSt = stat()
            guard fstat(stagingFD, &stagingSt) == 0,
                  (stagingSt.st_mode & S_IFMT) == S_IFDIR,
                  stagingSt.st_uid == getuid(),
                  (stagingSt.st_mode & 0o077) == 0 else {
                close(stagingFD)
                _ = name.withCString { cName in unlinkat(rootFD, cName, AT_REMOVEDIR) }
                throw PetPackDeleteError.unsafePermissions("\(canonicalRootPath)/\(name)")
            }
            var entrySt = stat()
            let listed = name.withCString { cName in
                fstatat(rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
            }
            guard listed == 0,
                  (entrySt.st_mode & S_IFMT) == S_IFDIR,
                  entrySt.st_dev == stagingSt.st_dev,
                  entrySt.st_ino == stagingSt.st_ino else {
                close(stagingFD)
                _ = name.withCString { cName in unlinkat(rootFD, cName, AT_REMOVEDIR) }
                throw PetPackDeleteError.identityChanged("\(canonicalRootPath)/\(name)")
            }
            return PrivateStagingDirectory(
                name: name,
                path: "\(canonicalRootPath)/\(name)",
                fd: stagingFD,
                device: UInt64(stagingSt.st_dev),
                inode: UInt64(stagingSt.st_ino)
            )
        }
        throw PetPackDeleteError.removalFailed("unable to allocate a unique private staging directory")
    }

    /// Removes only our empty private staging directory; never recursively removes pack content.
    private static func removeEmptyStagingDirectory(
        rootFD: Int32,
        staging: PrivateStagingDirectory
    ) {
        var entrySt = stat()
        let listed = staging.name.withCString { cName in
            fstatat(rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
        }
        guard listed == 0,
              (entrySt.st_mode & S_IFMT) == S_IFDIR,
              UInt64(entrySt.st_dev) == staging.device,
              UInt64(entrySt.st_ino) == staging.inode else {
            return
        }
        _ = staging.name.withCString { cName in
            unlinkat(rootFD, cName, AT_REMOVEDIR)
        }
    }

    /// Atomic rename that refuses to replace any existing entry, including an empty directory.
    private static func renameExclusive(
        fromDirFD: Int32,
        fromName: String,
        toDirFD: Int32,
        toName: String
    ) -> Int32 {
        fromName.withCString { source in
            toName.withCString { destination in
                renameatx_np(fromDirFD, source, toDirFD, destination, UInt32(RENAME_EXCL))
            }
        }
    }

    private static func restoreStagedEntry(
        staging: PrivateStagingDirectory,
        rootFD: Int32,
        directoryName: String,
        stagedPath: String
    ) throws {
        let renameRC = renameExclusive(
            fromDirFD: staging.fd,
            fromName: stagedPackEntryName,
            toDirFD: rootFD,
            toName: directoryName
        )
        guard renameRC == 0 else {
            let err = errno
            if err == EEXIST || err == ENOTEMPTY {
                throw PetPackDeleteError.stagedPackRecoveryRequired(
                    path: stagedPath,
                    detail: "original location is occupied (including an empty directory)"
                )
            }
            throw PetPackDeleteError.stagedPackRecoveryRequired(
                path: stagedPath,
                detail: "exclusive restore failed: \(errnoText(err))"
            )
        }
    }

    private struct TrashLocation {
        let directoryPath: String
        let entryName: String
        let directoryDevice: UInt64
        let directoryInode: UInt64

        var trashedPath: String {
            "\(directoryPath)/\(entryName)"
        }
    }

    private enum TrashMoveMode {
        case systemDirectory((URL) -> URL?)
        case legacyHook((URL) throws -> URL?)
    }

    /// System-provided Trash directory appropriate for the source volume (macOS 13+ API).
    public static func systemTrashDirectory(for sourceURL: URL) -> URL? {
        if let url = try? FileManager.default.url(
            for: .trashDirectory,
            in: .userDomainMask,
            appropriateFor: sourceURL,
            create: false
        ) {
            return url
        }
        if #available(macOS 13.0, *) {
            return URL.trashDirectory
        }
        return nil
    }

    private static func trimAbsoluteDirectoryPath(_ rawPath: String, errorCase: String) throws -> String {
        guard !rawPath.isEmpty, rawPath.hasPrefix("/"), !rawPath.contains("\0") else {
            throw PetPackDeleteError.removalFailed("\(errorCase) path is not an absolute directory")
        }
        var path = rawPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        guard path != "/" else {
            throw PetPackDeleteError.removalFailed("\(errorCase) root directory is not allowed")
        }
        return path
    }

    private static func trashCandidateName(base: String, attempt: Int) -> String {
        let suffix = attempt <= 1 ? "" : " \(attempt)"
        let maxBytes = Int(NAME_MAX)
        var stem = base.isEmpty ? "pet-pack" : base
        while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > maxBytes {
            stem.removeLast()
        }
        if stem.isEmpty { stem = "pet-pack" }
        return stem + suffix
    }

    private static func stagedEntryExists(staging: PrivateStagingDirectory) -> Bool {
        var entrySt = stat()
        let rc = stagedPackEntryName.withCString { cName in
            fstatat(staging.fd, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
        }
        return rc == 0
    }

    private static func findableStagedPackPath(
        rootFD: Int32,
        staging: PrivateStagingDirectory,
        nominalPath: String
    ) -> String {
        var entrySt = stat()
        let listed = staging.name.withCString { cName in
            fstatat(rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
        }
        if listed == 0,
           (entrySt.st_mode & S_IFMT) == S_IFDIR,
           UInt64(entrySt.st_dev) == staging.device,
           UInt64(entrySt.st_ino) == staging.inode {
            return nominalPath
        }
        // Inode-addressed macOS synthetic path remains findable even if the staging parent
        // directory was renamed/replaced after the descriptor was opened.
        return "/.vol/\(staging.device)/\(staging.inode)/\(stagedPackEntryName)"
    }

    private static func findableTrashDirectoryPath(
        nominalPath: String,
        device: UInt64,
        inode: UInt64
    ) -> String {
        var entrySt = stat()
        if lstat(nominalPath, &entrySt) == 0,
           (entrySt.st_mode & S_IFMT) == S_IFDIR,
           UInt64(entrySt.st_dev) == device,
           UInt64(entrySt.st_ino) == inode {
            return nominalPath
        }
        return "/.vol/\(device)/\(inode)"
    }

    private enum OriginalRecoveryAssessment {
        case inStaging(URL)
        case externalVerified(URL)
        case alreadyAtOriginal(URL)
        case unconfirmed
    }

    private static func sameFilesystemLocation(_ lhs: String, _ rhs: String) -> Bool {
        let left = canonicalFilesystemPath(lhs) ?? lhs
        let right = canonicalFilesystemPath(rhs) ?? rhs
        return left == right
    }

    /// Single recovery decision point: the open original descriptor is authoritative. A staging
    /// entry counts as ours only when its inode is still the held original; externally renamed or
    /// replaced copies are never claimed as original and replacement entries are never moved back.
    private static func assessOriginalRecovery(
        lease: PetPackOriginalLease,
        staging: PrivateStagingDirectory?,
        identity: ManagedPetPackIdentity
    ) -> OriginalRecoveryAssessment {
        guard let verified = lease.verifiedLocation() else {
            return .unconfirmed
        }
        if sameFilesystemLocation(verified.path, identity.canonicalPath) {
            return .alreadyAtOriginal(verified)
        }
        if let staging {
            var entrySt = stat()
            let listed = stagedPackEntryName.withCString { cName in
                fstatat(staging.fd, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
            }
            if listed == 0,
               (entrySt.st_mode & S_IFMT) == S_IFDIR,
               UInt64(entrySt.st_dev) == identity.device,
               UInt64(entrySt.st_ino) == identity.inode {
                return .inStaging(verified)
            }
        }
        return .externalVerified(verified)
    }

    private static func recoveryErrorPreservingOriginal(
        lease: PetPackOriginalLease,
        detail: String
    ) -> PetPackDeleteError {
        if let verified = lease.verifiedLocation() {
            return .stagedPackRecoveryRequired(path: verified.path, detail: detail)
        }
        return .originalLocationUnconfirmed(detail)
    }

    private static func trashFailureRecoveryError(
        lease: PetPackOriginalLease,
        staging: PrivateStagingDirectory,
        rootFD: Int32,
        identity: ManagedPetPackIdentity,
        detail: String,
        underlyingError: Error? = nil
    ) -> PetPackDeleteError {
        switch assessOriginalRecovery(lease: lease, staging: staging, identity: identity) {
        case .unconfirmed:
            return .originalLocationUnconfirmed(detail)

        case .alreadyAtOriginal:
            if let petError = underlyingError as? PetPackDeleteError { return petError }
            return .removalFailed(detail)

        case .externalVerified(let url):
            // The verified original was moved/renamed outside our staging entry. Report its
            // actual verified location; do not blindly move it back by the old path.
            return .stagedPackRecoveryRequired(path: url.path, detail: detail)

        case .inStaging(let verifiedURL):
            do {
                try restoreStagedEntry(
                    staging: staging,
                    rootFD: rootFD,
                    directoryName: identity.directoryName,
                    stagedPath: verifiedURL.path
                )
            } catch {
                let restoreDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if let stillVerified = lease.verifiedLocation() {
                    return .stagedPackRecoveryRequired(
                        path: stillVerified.path,
                        detail: "\(detail); exclusive restore failed: \(restoreDetail)"
                    )
                }
                return .originalLocationUnconfirmed(
                    "\(detail); exclusive restore failed and original is unconfirmed: \(restoreDetail)"
                )
            }
            guard let restoredURL = lease.verifiedLocation() else {
                return .originalLocationUnconfirmed("\(detail); original disappeared after restore attempt")
            }
            guard sameFilesystemLocation(restoredURL.path, identity.canonicalPath) else {
                return .stagedPackRecoveryRequired(
                    path: restoredURL.path,
                    detail: "\(detail); original is preserved at an unexpected location"
                )
            }
            if let petError = underlyingError as? PetPackDeleteError { return petError }
            return .removalFailed(detail)
        }
    }

    private static func restoreVerifiedOriginalFromLease(
        lease: PetPackOriginalLease,
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        afterOriginalAbsentCheckBeforeRestoreRename: (() -> Void)?
    ) throws -> URL {
        let identity = plan.identity
        let root: (canonicalPath: String, rootFD: Int32)
        do {
            root = try openValidatedManagedRoot(managedRootURL)
        } catch {
            throw recoveryErrorPreservingOriginal(lease: lease, detail: "managed root is unavailable: \(error.localizedDescription)")
        }
        defer { close(root.rootFD) }
        guard root.canonicalPath == identity.canonicalRootPath else {
            throw recoveryErrorPreservingOriginal(lease: lease, detail: "managed pets root changed")
        }
        guard isSafeSingleSegment(identity.directoryName) else {
            throw recoveryErrorPreservingOriginal(lease: lease, detail: "invalid pack directory name")
        }
        let originalPath = identity.canonicalPath
        guard let verifiedURL = lease.verifiedLocation() else {
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "config rollback could not verify the held original descriptor"
            )
        }
        if sameFilesystemLocation(verifiedURL.path, originalPath) {
            do {
                try verifyMovedPackEntry(
                    directoryFD: root.rootFD,
                    entryName: identity.directoryName,
                    identity: identity,
                    displayPath: originalPath
                )
                return URL(fileURLWithPath: originalPath, isDirectory: true)
            } catch {
                throw recoveryErrorPreservingOriginal(
                    lease: lease,
                    detail: "original path entry failed verification: \(error.localizedDescription)"
                )
            }
        }

        var destinationSt = stat()
        let destinationListed = identity.directoryName.withCString { cName in
            fstatat(root.rootFD, cName, &destinationSt, AT_SYMLINK_NOFOLLOW)
        }
        if destinationListed == 0 {
            throw PetPackDeleteError.stagedPackRecoveryRequired(
                path: verifiedURL.path,
                detail: "original location is occupied (including an empty directory)"
            )
        } else if errno != ENOENT {
            throw recoveryErrorPreservingOriginal(lease: lease, detail: "unable to inspect original location")
        }

        let sourceEntryName = verifiedURL.lastPathComponent
        guard isSafeSingleSegment(sourceEntryName) else {
            throw recoveryErrorPreservingOriginal(lease: lease, detail: "verified original entry name is invalid")
        }
        let sourceParentPath = verifiedURL.deletingLastPathComponent().path
        let sourceFD = open(sourceParentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else {
            throw recoveryErrorPreservingOriginal(
                lease: lease,
                detail: "unable to open verified original parent descriptor"
            )
        }
        defer { close(sourceFD) }
        do {
            try verifyMovedPackEntry(
                directoryFD: sourceFD,
                entryName: sourceEntryName,
                identity: identity,
                displayPath: verifiedURL.path
            )
        } catch {
            throw recoveryErrorPreservingOriginal(
                lease: lease,
                detail: "verified original source changed before restore: \(error.localizedDescription)"
            )
        }
        guard let recheckURL = lease.verifiedLocation(),
              sameFilesystemLocation(recheckURL.path, verifiedURL.path) else {
            throw recoveryErrorPreservingOriginal(
                lease: lease,
                detail: "verified original moved while preparing restore"
            )
        }

        afterOriginalAbsentCheckBeforeRestoreRename?()

        let renameRC = renameExclusive(
            fromDirFD: sourceFD,
            fromName: sourceEntryName,
            toDirFD: root.rootFD,
            toName: identity.directoryName
        )
        guard renameRC == 0 else {
            let err = errno
            let detail: String
            if err == EEXIST || err == ENOTEMPTY {
                detail = "exclusive restore refused an existing destination (including an empty directory)"
            } else if err == EXDEV || err == ENOTSUP || err == EINVAL {
                detail = "exclusive same-volume restore is unavailable: \(errnoText(err))"
            } else {
                detail = errnoText(err)
            }
            throw recoveryErrorPreservingOriginal(lease: lease, detail: detail)
        }

        do {
            try verifyMovedPackEntry(
                directoryFD: root.rootFD,
                entryName: identity.directoryName,
                identity: identity,
                displayPath: originalPath
            )
            guard let restoredURL = lease.verifiedLocation(),
                  sameFilesystemLocation(restoredURL.path, originalPath) else {
                throw PetPackDeleteError.identityChanged(originalPath)
            }
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // Move an unexpected object back to the verified source slot exclusively.
            _ = renameExclusive(
                fromDirFD: root.rootFD,
                fromName: identity.directoryName,
                toDirFD: sourceFD,
                toName: sourceEntryName
            )
            throw recoveryErrorPreservingOriginal(
                lease: lease,
                detail: "post-restore verification failed: \(detail)"
            )
        }
        return URL(fileURLWithPath: originalPath, isDirectory: true)
    }
    private static func verifyMovedPackEntry(
        directoryFD: Int32,
        entryName: String,
        identity: ManagedPetPackIdentity,
        displayPath: String
    ) throws {
        guard isSafeSingleSegment(entryName) else {
            throw PetPackDeleteError.invalidBundlePath("invalid Trash entry name")
        }
        var entrySt = stat()
        guard entryName.withCString({ cName in
            fstatat(directoryFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
        }) == 0,
              (entrySt.st_mode & S_IFMT) == S_IFDIR,
              UInt64(entrySt.st_dev) == identity.device,
              UInt64(entrySt.st_ino) == identity.inode else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        let entryFD = entryName.withCString { cName in
            openat(directoryFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard entryFD >= 0 else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        defer { close(entryFD) }
        var fdSt = stat()
        guard fstat(entryFD, &fdSt) == 0,
              (fdSt.st_mode & S_IFMT) == S_IFDIR,
              UInt64(fdSt.st_dev) == identity.device,
              UInt64(fdSt.st_ino) == identity.inode else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        let validated = try validateManagedPackFD(
            entryFD,
            displayPath: displayPath,
            directoryName: identity.directoryName,
            expectedPackId: identity.packId,
            expectedManifestHash: identity.manifestSHA256,
            expectedDevice: identity.device,
            expectedInode: identity.inode,
            validateTree: true
        )
        guard validated.selectionId == identity.selectionId else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
        var afterSt = stat()
        guard entryName.withCString({ cName in
            fstatat(directoryFD, cName, &afterSt, AT_SYMLINK_NOFOLLOW)
        }) == 0,
              afterSt.st_dev == entrySt.st_dev,
              afterSt.st_ino == entrySt.st_ino else {
            throw PetPackDeleteError.identityChanged(displayPath)
        }
    }

    private static func verifyReturnedTrashLocation(
        _ returnedURL: URL,
        identity: ManagedPetPackIdentity
    ) throws -> TrashLocation {
        guard returnedURL.isFileURL else {
            throw PetPackDeleteError.invalidBundlePath("Trash hook returned a non-file URL")
        }
        let rawPath = returnedURL.path
        guard rawPath.hasPrefix("/"), !rawPath.contains("\0") else {
            throw PetPackDeleteError.invalidBundlePath("Trash hook returned an invalid path")
        }
        let entryName = returnedURL.lastPathComponent
        guard isSafeSingleSegment(entryName) else {
            throw PetPackDeleteError.invalidBundlePath("Trash hook returned an invalid entry name")
        }
        let dirPath = try trimAbsoluteDirectoryPath(
            returnedURL.deletingLastPathComponent().path,
            errorCase: "Trash directory"
        )
        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw PetPackDeleteError.removalFailed("unable to open Trash directory returned by hook")
        }
        defer { close(dirFD) }
        var dirSt = stat()
        guard fstat(dirFD, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            throw PetPackDeleteError.removalFailed("Trash hook directory is invalid")
        }
        try verifyMovedPackEntry(
            directoryFD: dirFD,
            entryName: entryName,
            identity: identity,
            displayPath: "\(dirPath)/\(entryName)"
        )
        let dirDevice = UInt64(dirSt.st_dev)
        let dirInode = UInt64(dirSt.st_ino)
        return TrashLocation(
            directoryPath: findableTrashDirectoryPath(
                nominalPath: dirPath,
                device: dirDevice,
                inode: dirInode
            ),
            entryName: entryName,
            directoryDevice: dirDevice,
            directoryInode: dirInode
        )
    }

    private static func moveStagedPackToSystemTrash(
        staging: PrivateStagingDirectory,
        rootFD: Int32,
        identity: ManagedPetPackIdentity,
        plan: ManagedPetPackDeletionPlan,
        lease: PetPackOriginalLease,
        originalURL: URL,
        trashDirectoryProvider: (URL) -> URL?
    ) throws -> PetPackDeleteResult {
        guard let trashDirectoryURL = trashDirectoryProvider(originalURL) else {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "system Trash directory is unavailable; pack was not moved"
            )
        }
        let trashPath: String
        do {
            trashPath = try trimAbsoluteDirectoryPath(trashDirectoryURL.path, errorCase: "Trash directory")
        } catch {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "system Trash directory is invalid: \(error.localizedDescription)"
            )
        }
        let trashFD = open(trashPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard trashFD >= 0 else {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "unable to open system Trash directory descriptor: \(errnoText(errno))"
            )
        }
        defer { close(trashFD) }
        var trashSt = stat()
        guard fstat(trashFD, &trashSt) == 0,
              (trashSt.st_mode & S_IFMT) == S_IFDIR else {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "system Trash directory descriptor is invalid"
            )
        }
        guard UInt64(trashSt.st_dev) == identity.device else {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "system Trash directory is on a different volume; pack was not moved"
            )
        }

        var destinationName: String?
        var lastMoveErrno: Int32 = 0
        for attempt in 1...1000 {
            let candidate = trashCandidateName(base: identity.directoryName, attempt: attempt)
            let renameRC = renameExclusive(
                fromDirFD: staging.fd,
                fromName: stagedPackEntryName,
                toDirFD: trashFD,
                toName: candidate
            )
            if renameRC == 0 {
                destinationName = candidate
                break
            }
            lastMoveErrno = errno
            if lastMoveErrno == EEXIST || lastMoveErrno == ENOTEMPTY {
                continue
            }
            break
        }
        guard let destinationName else {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "descriptor-relative move into Trash failed: \(errnoText(lastMoveErrno))"
            )
        }

        let destinationPath = "\(trashPath)/\(destinationName)"
        do {
            if stagedEntryExists(staging: staging) {
                throw PetPackDeleteError.identityChanged(staging.path)
            }
            try verifyMovedPackEntry(
                directoryFD: trashFD,
                entryName: destinationName,
                identity: identity,
                displayPath: destinationPath
            )
        } catch {
            // Preserve the unexpected object where it was (staging if possible, otherwise Trash),
            // then judge recovery strictly from the held original descriptor.
            _ = renameExclusive(
                fromDirFD: trashFD,
                fromName: destinationName,
                toDirFD: staging.fd,
                toName: stagedPackEntryName
            )
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "moved object identity verification failed: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)",
                underlyingError: error
            )
        }

        let locationDirPath = findableTrashDirectoryPath(
            nominalPath: trashPath,
            device: UInt64(trashSt.st_dev),
            inode: UInt64(trashSt.st_ino)
        )
        return PetPackDeleteResult(
            packId: identity.packId,
            selectionId: identity.selectionId,
            directoryName: identity.directoryName,
            deletedPath: identity.canonicalPath,
            trashedPath: "\(locationDirPath)/\(destinationName)",
            matchingPackIds: plan.matchingPackIds,
            trashedDirectoryPath: locationDirPath,
            trashedEntryName: destinationName,
            trashedDirectoryDevice: UInt64(trashSt.st_dev),
            trashedDirectoryInode: UInt64(trashSt.st_ino)
        )
    }

    private static func moveStagedPackViaLegacyHook(
        staging: PrivateStagingDirectory,
        rootFD: Int32,
        identity: ManagedPetPackIdentity,
        plan: ManagedPetPackDeletionPlan,
        lease: PetPackOriginalLease,
        legacyTrashItem: (URL) throws -> URL?
    ) throws -> PetPackDeleteResult {
        // Inode-addressed macOS volfs path: unlike an absolute parent path it does not re-resolve
        // replaceable staging parent entries. Explicit test doubles only; production uses the
        // descriptor-relative system Trash directory move above.
        let legacySourceURL = URL(
            fileURLWithPath: "/.vol/\(staging.device)/\(staging.inode)/\(stagedPackEntryName)",
            isDirectory: true
        )
        let returnedURL: URL?
        do {
            returnedURL = try legacyTrashItem(legacySourceURL)
        } catch {
            throw trashFailureRecoveryError(
                lease: lease,
                staging: staging,
                rootFD: rootFD,
                identity: identity,
                detail: "legacy Trash hook failed: \(error.localizedDescription)",
                underlyingError: error
            )
        }
        let sourceStillStaged = stagedEntryExists(staging: staging)
        var location: TrashLocation?
        var verificationDetail: String?
        var verificationError: Error?
        if let returnedURL {
            do {
                location = try verifyReturnedTrashLocation(returnedURL, identity: identity)
            } catch {
                verificationError = error
                verificationDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        } else {
            verificationDetail = "Trash hook returned no location"
        }

        if let location, !sourceStillStaged {
            return PetPackDeleteResult(
                packId: identity.packId,
                selectionId: identity.selectionId,
                directoryName: identity.directoryName,
                deletedPath: identity.canonicalPath,
                trashedPath: location.trashedPath,
                matchingPackIds: plan.matchingPackIds,
                trashedDirectoryPath: location.directoryPath,
                trashedEntryName: location.entryName,
                trashedDirectoryDevice: location.directoryDevice,
                trashedDirectoryInode: location.directoryInode
            )
        }

        throw trashFailureRecoveryError(
            lease: lease,
            staging: staging,
            rootFD: rootFD,
            identity: identity,
            detail: verificationDetail ?? "Trash hook did not produce a verified original move",
            underlyingError: verificationError
        )
    }

    /// Isolates the verified pack into a unique private staging directory under the trusted root,
    /// re-verifies its inode/manifest/tree, then moves it descriptor-relative into the system
    /// Trash directory (or an explicitly injected hook) only if the moved object still matches
    /// the held identity. Never resolves a replaceable staging parent path for production Trash.
    public static func trashManagedUserPack(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL = defaultManagedPetsDirectory,
        trashDirectoryProvider: @escaping (URL) -> URL?
    ) throws -> PetPackDeleteResult {
        try trashManagedUserPackTransaction(
            plan: plan,
            managedRootURL: managedRootURL,
            trashDirectoryProvider: trashDirectoryProvider
        ).deleteResult
    }

    static func trashManagedUserPack(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        trashDirectoryProvider: @escaping (URL) -> URL?,
        afterFinalVerificationBeforeStaging: (() -> Void)? = nil,
        afterStagedVerificationBeforeTrashMove: (() -> Void)? = nil
    ) throws -> PetPackDeleteResult {
        try trashManagedUserPackTransaction(
            plan: plan,
            managedRootURL: managedRootURL,
            trashDirectoryProvider: trashDirectoryProvider,
            afterFinalVerificationBeforeStaging: afterFinalVerificationBeforeStaging,
            afterStagedVerificationBeforeTrashMove: afterStagedVerificationBeforeTrashMove
        ).deleteResult
    }

    static func trashManagedUserPackTransaction(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        trashDirectoryProvider: @escaping (URL) -> URL?,
        afterFinalVerificationBeforeStaging: (() -> Void)? = nil,
        afterStagedVerificationBeforeTrashMove: (() -> Void)? = nil
    ) throws -> PetPackTrashTransaction {
        try trashManagedUserPackCore(
            plan: plan,
            managedRootURL: managedRootURL,
            moveMode: .systemDirectory(trashDirectoryProvider),
            afterFinalVerificationBeforeStaging: afterFinalVerificationBeforeStaging,
            afterStagedVerificationBeforeTrashMove: afterStagedVerificationBeforeTrashMove
        )
    }

    /// Compatibility entry point for injected path-based test doubles only. Production uses
    /// `trashDirectoryProvider` with descriptor-relative exclusive moves.
    public static func trashManagedUserPack(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL = defaultManagedPetsDirectory,
        trashItem: @escaping (URL) throws -> URL?
    ) throws -> PetPackDeleteResult {
        try trashManagedUserPackTransaction(
            plan: plan,
            managedRootURL: managedRootURL,
            trashItem: trashItem
        ).deleteResult
    }

    static func trashManagedUserPack(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        trashItem: @escaping (URL) throws -> URL?,
        afterFinalVerificationBeforeStaging: (() -> Void)?
    ) throws -> PetPackDeleteResult {
        try trashManagedUserPackTransaction(
            plan: plan,
            managedRootURL: managedRootURL,
            trashItem: trashItem,
            afterFinalVerificationBeforeStaging: afterFinalVerificationBeforeStaging,
            afterStagedVerificationBeforeTrashMove: nil
        ).deleteResult
    }

    static func trashManagedUserPackTransaction(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        trashItem: @escaping (URL) throws -> URL?,
        afterFinalVerificationBeforeStaging: (() -> Void)? = nil,
        afterStagedVerificationBeforeTrashMove: (() -> Void)? = nil
    ) throws -> PetPackTrashTransaction {
        try trashManagedUserPackCore(
            plan: plan,
            managedRootURL: managedRootURL,
            moveMode: .legacyHook(trashItem),
            afterFinalVerificationBeforeStaging: afterFinalVerificationBeforeStaging,
            afterStagedVerificationBeforeTrashMove: afterStagedVerificationBeforeTrashMove
        )
    }

    private static func trashManagedUserPackCore(
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        moveMode: TrashMoveMode,
        afterFinalVerificationBeforeStaging: (() -> Void)?,
        afterStagedVerificationBeforeTrashMove: (() -> Void)?
    ) throws -> PetPackTrashTransaction {
        let identity = plan.identity
        guard isSafeSingleSegment(identity.directoryName) else {
            throw PetPackDeleteError.invalidBundlePath("invalid pack directory name")
        }
        guard beginTrashInFlight(identity.canonicalPath) else {
            throw PetPackDeleteError.busy(identity.canonicalPath)
        }
        defer { endTrashInFlight(identity.canonicalPath) }
        let root = try openValidatedManagedRoot(managedRootURL)
        defer { close(root.rootFD) }
        guard root.canonicalPath == identity.canonicalRootPath else {
            throw PetPackDeleteError.invalidManagedRoot("managed pets root changed")
        }
        let expectedPath = "\(root.canonicalPath)/\(identity.directoryName)"
        guard identity.canonicalPath == expectedPath else {
            throw PetPackDeleteError.outsideManagedRoot(identity.canonicalPath)
        }

        let packFD = identity.directoryName.withCString { cName in
            openat(root.rootFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard packFD >= 0 else {
            let err = errno
            var entrySt = stat()
            let entrySymlink = identity.directoryName.withCString { cName in
                fstatat(root.rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW) == 0
                    && (entrySt.st_mode & S_IFMT) == S_IFLNK
            }
            if err == ELOOP || entrySymlink {
                throw PetPackDeleteError.symlinkRejected(identity.canonicalPath)
            }
            if err == ENOENT {
                throw PetPackDeleteError.invalidBundlePath("pack directory no longer exists")
            }
            throw PetPackDeleteError.notDirectory(identity.canonicalPath)
        }
        let originalLease = PetPackOriginalLease(fd: packFD, identity: identity)

        if flock(packFD, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if err == EWOULDBLOCK || err == EAGAIN {
                throw PetPackDeleteError.busy(identity.canonicalPath)
            }
            throw PetPackDeleteError.removalFailed("unable to lock pack directory")
        }

        func verifyDirectoryEntryMatchesLockedFD() throws {
            var entrySt = stat()
            let rc = identity.directoryName.withCString { cName in
                fstatat(root.rootFD, cName, &entrySt, AT_SYMLINK_NOFOLLOW)
            }
            var fdSt = stat()
            guard rc == 0,
                  fstat(packFD, &fdSt) == 0,
                  (entrySt.st_mode & S_IFMT) == S_IFDIR,
                  entrySt.st_dev == fdSt.st_dev,
                  entrySt.st_ino == fdSt.st_ino,
                  UInt64(fdSt.st_dev) == identity.device,
                  UInt64(fdSt.st_ino) == identity.inode else {
                throw PetPackDeleteError.identityChanged(identity.canonicalPath)
            }
        }

        try verifyDirectoryEntryMatchesLockedFD()
        let validated = try validateManagedPackFD(
            packFD,
            displayPath: identity.canonicalPath,
            directoryName: identity.directoryName,
            expectedPackId: identity.packId,
            expectedManifestHash: identity.manifestSHA256,
            expectedDevice: identity.device,
            expectedInode: identity.inode,
            validateTree: true
        )
        guard validated.selectionId == identity.selectionId else {
            throw PetPackDeleteError.identityChanged(identity.canonicalPath)
        }
        try verifyDirectoryEntryMatchesLockedFD()

        afterFinalVerificationBeforeStaging?()

        let staging = try createPrivateStagingDirectory(
            rootFD: root.rootFD,
            canonicalRootPath: root.canonicalPath
        )
        defer {
            close(staging.fd)
            removeEmptyStagingDirectory(rootFD: root.rootFD, staging: staging)
        }

        let moveToStagingRC = renameExclusive(
            fromDirFD: root.rootFD,
            fromName: identity.directoryName,
            toDirFD: staging.fd,
            toName: stagedPackEntryName
        )
        guard moveToStagingRC == 0 else {
            let err = errno
            let detail: String
            if err == ENOENT {
                detail = "pack directory changed before staging"
            } else {
                detail = "unable to isolate pack into private staging: \(errnoText(err))"
            }
            throw trashFailureRecoveryError(
                lease: originalLease,
                staging: staging,
                rootFD: root.rootFD,
                identity: identity,
                detail: detail,
                underlyingError: err == ENOENT ? PetPackDeleteError.identityChanged(identity.canonicalPath) : nil
            )
        }

        let nominalStagedPath = "\(staging.path)/\(stagedPackEntryName)"
        do {
            if !stagedEntryExists(staging: staging) {
                throw PetPackDeleteError.identityChanged(nominalStagedPath)
            }
            try verifyMovedPackEntry(
                directoryFD: staging.fd,
                entryName: stagedPackEntryName,
                identity: identity,
                displayPath: nominalStagedPath
            )
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw trashFailureRecoveryError(
                lease: originalLease,
                staging: staging,
                rootFD: root.rootFD,
                identity: identity,
                detail: "staged verification failed: \(detail)",
                underlyingError: error
            )
        }

        afterStagedVerificationBeforeTrashMove?()

        let originalURL = URL(fileURLWithPath: identity.canonicalPath, isDirectory: true)
        let result: PetPackDeleteResult
        switch moveMode {
        case .systemDirectory(let provider):
            result = try moveStagedPackToSystemTrash(
                staging: staging,
                rootFD: root.rootFD,
                identity: identity,
                plan: plan,
                lease: originalLease,
                originalURL: originalURL,
                trashDirectoryProvider: provider
            )
        case .legacyHook(let hook):
            result = try moveStagedPackViaLegacyHook(
                staging: staging,
                rootFD: root.rootFD,
                identity: identity,
                plan: plan,
                lease: originalLease,
                legacyTrashItem: hook
            )
        }
        return PetPackTrashTransaction(deleteResult: result, originalLease: originalLease)
    }

    /// Compensating rollback anchored to the Trash parent descriptor: verifies the Trash entry
    /// identity, then restores with `renameatx_np(RENAME_EXCL)`. Any existing destination object
    /// (including an empty directory) is refused without overwrite; the Trash copy remains findable.
    @discardableResult
    public static func restoreTrashedManagedPack(
        _ deleteResult: PetPackDeleteResult,
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL = defaultManagedPetsDirectory
    ) throws -> URL {
        try restoreTrashedManagedPack(
            deleteResult,
            plan: plan,
            managedRootURL: managedRootURL,
            afterOriginalAbsentCheckBeforeRestoreRename: nil
        )
    }

    static func restoreTrashedManagedPack(
        _ deleteResult: PetPackDeleteResult,
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        afterOriginalAbsentCheckBeforeRestoreRename: (() -> Void)?
    ) throws -> URL {
        guard let trashedPath = deleteResult.trashedPath, !trashedPath.isEmpty else {
            throw PetPackDeleteError.trashLocationMissing(plan.identity.canonicalPath)
        }
        let root: (canonicalPath: String, rootFD: Int32)
        do {
            root = try openValidatedManagedRoot(managedRootURL)
        } catch {
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "managed root is unavailable during restore: \(error.localizedDescription)"
            )
        }
        defer { close(root.rootFD) }
        guard root.canonicalPath == plan.identity.canonicalRootPath else {
            throw PetPackDeleteError.originalLocationUnconfirmed("managed pets root changed during restore")
        }
        guard isSafeSingleSegment(plan.identity.directoryName) else {
            throw PetPackDeleteError.originalLocationUnconfirmed("invalid pack directory name during restore")
        }
        let originalPath = "\(root.canonicalPath)/\(plan.identity.directoryName)"
        guard originalPath == plan.identity.canonicalPath else {
            throw PetPackDeleteError.originalLocationUnconfirmed("original path is outside the managed root")
        }

        let location: TrashLocation
        if let dirPath = deleteResult.trashedDirectoryPath,
           let entryName = deleteResult.trashedEntryName,
           let dirDevice = deleteResult.trashedDirectoryDevice,
           let dirInode = deleteResult.trashedDirectoryInode {
            location = TrashLocation(
                directoryPath: dirPath,
                entryName: entryName,
                directoryDevice: dirDevice,
                directoryInode: dirInode
            )
        } else {
            let url = URL(fileURLWithPath: trashedPath, isDirectory: true)
            let entryName = url.lastPathComponent
            let dirPath = url.deletingLastPathComponent().path
            guard isSafeSingleSegment(entryName), dirPath.hasPrefix("/") else {
                throw PetPackDeleteError.originalLocationUnconfirmed("recorded Trash location is invalid")
            }
            location = TrashLocation(
                directoryPath: dirPath,
                entryName: entryName,
                directoryDevice: 0,
                directoryInode: 0
            )
        }

        let trashPath: String
        do {
            trashPath = try trimAbsoluteDirectoryPath(location.directoryPath, errorCase: "Trash directory")
        } catch {
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "recorded Trash directory is invalid: \(error.localizedDescription)"
            )
        }
        let trashFD = open(trashPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard trashFD >= 0 else {
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "unable to open recorded Trash directory descriptor"
            )
        }
        defer { close(trashFD) }
        var trashDirSt = stat()
        guard fstat(trashFD, &trashDirSt) == 0,
              (trashDirSt.st_mode & S_IFMT) == S_IFDIR else {
            throw PetPackDeleteError.originalLocationUnconfirmed("recorded Trash directory descriptor is invalid")
        }
        if location.directoryDevice != 0, location.directoryInode != 0 {
            guard UInt64(trashDirSt.st_dev) == location.directoryDevice,
                  UInt64(trashDirSt.st_ino) == location.directoryInode else {
                throw PetPackDeleteError.originalLocationUnconfirmed("recorded Trash directory identity changed")
            }
        }
        guard UInt64(trashDirSt.st_dev) == plan.identity.device else {
            throw PetPackDeleteError.originalLocationUnconfirmed("recorded Trash directory is on a different volume")
        }
        do {
            try verifyMovedPackEntry(
                directoryFD: trashFD,
                entryName: location.entryName,
                identity: plan.identity,
                displayPath: location.trashedPath
            )
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "recorded Trash entry no longer matches the verified original (\(detail))"
            )
        }

        var originalSt = stat()
        let originalListed = plan.identity.directoryName.withCString { cName in
            fstatat(root.rootFD, cName, &originalSt, AT_SYMLINK_NOFOLLOW)
        }
        if originalListed == 0 {
            throw PetPackDeleteError.stagedPackRecoveryRequired(
                path: location.trashedPath,
                detail: "original location is occupied (including an empty directory)"
            )
        } else if errno != ENOENT {
            throw PetPackDeleteError.stagedPackRecoveryRequired(
                path: location.trashedPath,
                detail: "unable to inspect original location"
            )
        }

        afterOriginalAbsentCheckBeforeRestoreRename?()

        let renameRC = renameExclusive(
            fromDirFD: trashFD,
            fromName: location.entryName,
            toDirFD: root.rootFD,
            toName: plan.identity.directoryName
        )
        guard renameRC == 0 else {
            let err = errno
            let detail: String
            if err == EEXIST || err == ENOTEMPTY {
                detail = "exclusive restore refused an existing destination (including an empty directory)"
            } else if err == EXDEV || err == ENOTSUP || err == EINVAL {
                detail = "exclusive same-volume restore is unavailable: \(errnoText(err))"
            } else {
                detail = errnoText(err)
            }
            if (try? verifyMovedPackEntry(
                directoryFD: trashFD,
                entryName: location.entryName,
                identity: plan.identity,
                displayPath: location.trashedPath
            )) != nil {
                throw PetPackDeleteError.stagedPackRecoveryRequired(path: location.trashedPath, detail: detail)
            }
            throw PetPackDeleteError.originalLocationUnconfirmed(detail)
        }

        do {
            try verifyMovedPackEntry(
                directoryFD: root.rootFD,
                entryName: plan.identity.directoryName,
                identity: plan.identity,
                displayPath: originalPath
            )
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // Move an unexpected object back to Trash exclusively; never report the old path as original.
            var movedBack = false
            for attempt in 1...1000 {
                let candidate = trashCandidateName(base: plan.identity.directoryName, attempt: attempt)
                if renameExclusive(
                    fromDirFD: root.rootFD,
                    fromName: plan.identity.directoryName,
                    toDirFD: trashFD,
                    toName: candidate
                ) == 0 {
                    movedBack = true
                    break
                }
                let err = errno
                if err == EEXIST || err == ENOTEMPTY { continue }
                break
            }
            throw PetPackDeleteError.originalLocationUnconfirmed(
                "post-restore identity verification failed (\(detail)); unexpected object moved back to Trash: \(movedBack)"
            )
        }
        return URL(fileURLWithPath: originalPath, isDirectory: true)
    }

    /// Service rollback path: use the held original pack descriptor across the config write so
    /// rollback can locate and verify the original even if the Trash entry was renamed/replaced.
    static func restoreTrashedManagedPack(
        transaction: PetPackTrashTransaction,
        plan: ManagedPetPackDeletionPlan,
        managedRootURL: URL,
        afterOriginalAbsentCheckBeforeRestoreRename: (() -> Void)? = nil
    ) throws -> URL {
        try restoreVerifiedOriginalFromLease(
            lease: transaction.originalLease,
            plan: plan,
            managedRootURL: managedRootURL,
            afterOriginalAbsentCheckBeforeRestoreRename: afterOriginalAbsentCheckBeforeRestoreRename
        )
    }

    private static func canonicalizeRealPath(_ path: String) -> String? {
        guard let cResolved = realpath(path, nil) else { return nil }
        defer { free(cResolved) }
        return String(cString: cResolved)
    }

    /// Public canonical path helper used by stable-identity binding indexes and UI row caches.
    /// Uses POSIX `realpath` so `/var` and `/private/var` style OS aliases resolve identically.
    public static func canonicalFilesystemPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty else { return nil }
        let expanded = (rawPath as NSString).expandingTildeInPath
        if let resolved = canonicalizeRealPath(expanded) {
            return resolved
        }
        return URL(fileURLWithPath: expanded, isDirectory: true)
            .standardizedFileURL
            .path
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
    private var discoveryVersionCounter: UInt64 = 0
    private var discoveryGenerationCounter: UInt64 = 0
    private var lastPublishedDiscoveryGeneration: UInt64 = 0
    private var explicitUserIndex: [String: (Int, LoadedPetPack)] = [:]
    private var explicitUserPathIndex: [String: (Int, LoadedPetPack)] = [:]
    private var nameMatchIndex: [String: (Int, LoadedPetPack)] = [:]

    public var discovery: PetDiscoveryResult {
        lock.lock()
        defer { lock.unlock() }
        return _discovery
    }

    /// Monotonically increasing token for the currently published discovery snapshot.
    /// UI caches (pack provenance, thumbnails, binding indexes) key off this instead of rescanning.
    public var discoveryVersion: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return discoveryVersionCounter
    }

    public init(discovery: PetDiscoveryResult) {
        self._discovery = discovery
        self.discoveryVersionCounter = 1
        rebuildLookupIndexesLocked()
    }

    /// Starts a discovery scan. The returned generation must be passed to `publishDiscovery`.
    /// Scans that start earlier always carry a smaller generation, so a slow older scan can never
    /// overwrite a newer result that already finished.
    public func beginDiscoveryGeneration() -> UInt64 {
        lock.lock()
        discoveryGenerationCounter &+= 1
        let generation = discoveryGenerationCounter
        lock.unlock()
        return generation
    }

    /// Publishes a scan result only when it is at least as new as the last published generation.
    /// Returns `false` when a newer scan already won; callers must not touch UI/stage state then.
    @discardableResult
    public func publishDiscovery(_ next: PetDiscoveryResult, generation: UInt64) -> Bool {
        lock.lock()
        guard generation >= lastPublishedDiscoveryGeneration else {
            lock.unlock()
            return false
        }
        lastPublishedDiscoveryGeneration = generation
        if discoveryGenerationCounter < generation {
            discoveryGenerationCounter = generation
        }
        _discovery = next
        discoveryVersionCounter &+= 1
        rebuildLookupIndexesLocked()
        explicitPathCache.removeAll()
        failedExplicitPaths.removeAll()
        lock.unlock()
        return true
    }

    public func updateDiscovery(_ next: PetDiscoveryResult) {
        lock.lock()
        discoveryGenerationCounter &+= 1
        lastPublishedDiscoveryGeneration = discoveryGenerationCounter
        _discovery = next
        discoveryVersionCounter &+= 1
        rebuildLookupIndexesLocked()
        explicitPathCache.removeAll()
        failedExplicitPaths.removeAll()
        lock.unlock()
    }

    private func rebuildLookupIndexesLocked() {
        explicitUserIndex.removeAll(keepingCapacity: true)
        explicitUserPathIndex.removeAll(keepingCapacity: true)
        nameMatchIndex.removeAll(keepingCapacity: true)
        for (order, pack) in _discovery.userPacks.enumerated() {
            let idLower = pack.id.lowercased()
            let dirLower = pack.directoryName.lowercased()
            let dirStripped = dirLower.replacingOccurrences(of: ".codex-pet", with: "")
            let dirSuffixStripped = dirLower.hasSuffix(".codex-pet")
                ? String(dirLower.dropLast(".codex-pet".count))
                : dirLower
            for key in Set([idLower, dirLower, dirSuffixStripped]) where !key.isEmpty {
                if let existing = explicitUserIndex[key], existing.0 <= order { continue }
                explicitUserIndex[key] = (order, pack)
            }
            if !pack.bundlePath.isEmpty {
                explicitUserPathIndex[pack.bundlePath] = (order, pack)
            }

            let exactNames = Set([
                idLower,
                dirStripped,
                pack.manifest.displayName.lowercased()
            ])
            let tokens = tokenize(pack.id)
                + tokenize(pack.directoryName)
                + tokenize(pack.manifest.displayName)
            for key in exactNames.union(Set(tokens)) where !key.isEmpty {
                if let existing = nameMatchIndex[key], existing.0 <= order { continue }
                nameMatchIndex[key] = (order, pack)
            }
        }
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
                    accentColorHex: config.selectedOrcaBotColor(for: proxyEntityId),
                    petPackId: config.selectedOrcaBotPet(for: proxyEntityId),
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

    /// Detailed resolution outcome for an Orca named bot (`orca:<slug>`).
    /// Reports missing/unknown explicit selections without overwriting persisted config or cross-wiring another bot's pack.
    public struct OrcaBotPetResolution: @unchecked Sendable {
        public let profile: BotProfile
        public let pack: LoadedPetPack
        public let selectedPetPackId: String?
        public let isSelectedPackMissing: Bool
        public let fallbackReason: String?

        public var assignedPetPackId: String { pack.id }
        public var assignedSelectionId: String { pack.selectionId }
        public var assignedPetName: String { pack.manifest.displayName }
        public var isProcedural: Bool { pack.isProcedural }
    }

    /// Resolves a pet pack for an Orca named bot with strict namespace isolation:
    /// - Explicit selection (`config.selectedOrcaBotPet` or `profile.petPackId`) is checked first.
    ///   - `"__procedural__"` selects the built-in procedural companion cleanly (`isSelectedPackMissing == false`).
    ///   - `"model:<asset-id>"` matches strictly `model-pets/`.
    ///   - `"preinstalled:<harness>"` matches strictly `harness-pets/`.
    ///   - Any other explicit ID matches model / user / preinstalled packs.
    ///   - If an explicit selection is unavailable/unknown, falls back safely to the bot's own procedural companion
    ///     with `isSelectedPackMissing = true` (never silently borrows another bot's user pack).
    /// - When NO explicit selection exists (`nil`), preserves name-match against user packs and
    ///   otherwise falls back to the bot's own procedural companion (never hash-borrows another bot's skin).
    public func resolveOrcaBot(for profile: BotProfile, config: StageConfig) -> OrcaBotPetResolution {
        lock.lock()
        let current = _discovery
        lock.unlock()

        let orcaSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: profile.id)
        let explicit = (orcaSlug.flatMap { config.selectedOrcaBotPet(for: $0) })
            ?? profile.petPackId?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let explicit, !explicit.isEmpty {
            let lowerExplicit = explicit.lowercased()
            if lowerExplicit == Self.proceduralPackToken {
                return OrcaBotPetResolution(
                    profile: profile,
                    pack: proceduralPack(for: profile),
                    selectedPetPackId: explicit,
                    isSelectedPackMissing: false,
                    fallbackReason: nil
                )
            }
            if lowerExplicit.hasPrefix(Self.modelPackPrefix) {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: true) {
                    return OrcaBotPetResolution(
                        profile: profile,
                        pack: modelMatched,
                        selectedPetPackId: explicit,
                        isSelectedPackMissing: false,
                        fallbackReason: nil
                    )
                }
            } else if lowerExplicit.hasPrefix(Self.preinstalledPrefix) {
                if let preMatched = findPreinstalledPack(query: explicit, in: current) {
                    return OrcaBotPetResolution(
                        profile: profile,
                        pack: preMatched,
                        selectedPetPackId: explicit,
                        isSelectedPackMissing: false,
                        fallbackReason: nil
                    )
                }
            } else {
                if let modelMatched = findModelPack(query: explicit, in: current, requirePrefix: false) {
                    return OrcaBotPetResolution(
                        profile: profile,
                        pack: modelMatched,
                        selectedPetPackId: explicit,
                        isSelectedPackMissing: false,
                        fallbackReason: nil
                    )
                }
                if let matched = findExplicitUserOrPathPack(query: explicit, in: current) {
                    return OrcaBotPetResolution(
                        profile: profile,
                        pack: matched,
                        selectedPetPackId: explicit,
                        isSelectedPackMissing: false,
                        fallbackReason: nil
                    )
                }
                if let preMatched = findPreinstalledPack(query: explicit, in: current) {
                    return OrcaBotPetResolution(
                        profile: profile,
                        pack: preMatched,
                        selectedPetPackId: explicit,
                        isSelectedPackMissing: false,
                        fallbackReason: nil
                    )
                }
            }
            // Explicit pack unavailable or unknown: never silently substitute another bot's user pack.
            return OrcaBotPetResolution(
                profile: profile,
                pack: proceduralPack(for: profile),
                selectedPetPackId: explicit,
                isSelectedPackMissing: true,
                fallbackReason: "selected_pack_unavailable"
            )
        }

        let userPacks = current.userPacks
        if let nameMatched = findNameMatchedPack(for: profile, in: userPacks) {
            return OrcaBotPetResolution(
                profile: profile,
                pack: nameMatched,
                selectedPetPackId: nil,
                isSelectedPackMissing: false,
                fallbackReason: nil
            )
        }

        // Unmatched auto bots keep their own procedural companion instead of borrowing another bot's skin.
        return OrcaBotPetResolution(
            profile: profile,
            pack: proceduralPack(for: profile),
            selectedPetPackId: nil,
            isSelectedPackMissing: false,
            fallbackReason: nil
        )
    }

    /// Resolves a pet pack for `profile`.
    /// - Onboarding guide pet always gets its own ephemeral procedural companion.
    /// - First-class harnesses route through `resolveHarness`.
    /// - Orca named bots (`orca:<slug>` or non-harness slugs) route through `resolveOrcaBot`.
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

        return resolveOrcaBot(for: profile, config: config).pack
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
        let explicit = config.selectedOrcaBotPet(for: slug)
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

        lock.lock()
        var candidates: [(Int, LoadedPetPack)] = []
        if let found = explicitUserIndex[lower] { candidates.append(found) }
        if stripped != lower, let found = explicitUserIndex[stripped] { candidates.append(found) }
        if let found = explicitUserPathIndex[query] { candidates.append(found) }
        lock.unlock()
        if let best = candidates.min(by: { $0.0 < $1.0 }) {
            return best.1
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

        // Exact full-name (ignoring `.codex-pet` suffix) or word-boundary token match only
        // (avoids substring leaks like "eta" matching "generic-beta-skin"). The index is built
        // once per discovery generation and preserves the original pack-order tie break.
        lock.lock()
        var candidates: [(Int, LoadedPetPack)] = []
        for needle in needles {
            if let found = nameMatchIndex[needle] {
                candidates.append(found)
            }
        }
        lock.unlock()
        return candidates.min(by: { $0.0 < $1.0 })?.1
    }

    private func tokenize(_ raw: String) -> [String] {
        raw.lowercased()
            .replacingOccurrences(of: ".codex-pet", with: "")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !$0.isEmpty }
    }
}
