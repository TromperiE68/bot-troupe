import CoreGraphics
import Darwin
import Foundation

/// Persisted custom home anchor for a dragged pet.
/// Supports relative-to-Orca coordinates (so pets follow Orca window moves/resizes)
/// while remaining 100% backward-compatible with legacy absolute `anchorX` / `anchorY` entries
/// and preserving unknown per-placement fields across round-trips.
public struct PetPlacement: Codable, Equatable, Sendable {
    public var anchorX: Double
    public var anchorY: Double
    public var roamRadius: Double
    /// `"left"` or `"right"` edge of Orca's window when docked relative to Orca.
    public var relativeEdge: String?
    /// Horizontal offset from `orcaFrame.minX` (`"left"`) or `orcaFrame.maxX - x` (`"right"`).
    public var relativeOffsetX: Double?
    /// Vertical offset from `orcaFrame.minY`.
    public var relativeOffsetY: Double?
    /// When `true`, resolves against the current Orca window frame; when `false`, uses absolute screen coordinates.
    public var isRelativeToOrca: Bool?
    /// Preserved unknown fields inside a placement object.
    public var unknownFields: [String: JSONValue]

    static let knownCodingKeys: Set<String> = [
        "anchorX", "anchorY", "roamRadius",
        "relativeEdge", "relativeOffsetX", "relativeOffsetY", "isRelativeToOrca"
    ]

    enum CodingKeys: String, CodingKey {
        case anchorX
        case anchorY
        case roamRadius
        case relativeEdge
        case relativeOffsetX
        case relativeOffsetY
        case isRelativeToOrca
    }

    public init(
        anchorX: Double,
        anchorY: Double,
        roamRadius: Double = 75.0,
        relativeEdge: String? = nil,
        relativeOffsetX: Double? = nil,
        relativeOffsetY: Double? = nil,
        isRelativeToOrca: Bool? = nil,
        unknownFields: [String: JSONValue] = [:]
    ) {
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.roamRadius = StageConfig.clampRoamRadius(roamRadius)
        self.relativeEdge = relativeEdge
        self.relativeOffsetX = relativeOffsetX
        self.relativeOffsetY = relativeOffsetY
        self.isRelativeToOrca = isRelativeToOrca
        self.unknownFields = unknownFields.filter { !Self.knownCodingKeys.contains($0.key) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let anchorX = try container.decode(Double.self, forKey: .anchorX)
        let anchorY = try container.decode(Double.self, forKey: .anchorY)
        let roamRadius = try container.decodeIfPresent(Double.self, forKey: .roamRadius) ?? 75.0
        let relativeEdge = try container.decodeIfPresent(String.self, forKey: .relativeEdge)
        let relativeOffsetX = try container.decodeIfPresent(Double.self, forKey: .relativeOffsetX)
        let relativeOffsetY = try container.decodeIfPresent(Double.self, forKey: .relativeOffsetY)
        let isRelativeToOrca = try container.decodeIfPresent(Bool.self, forKey: .isRelativeToOrca)

        var extras: [String: JSONValue] = [:]
        let dynamic = try decoder.container(keyedBy: DynamicCodingKey.self)
        for key in dynamic.allKeys where !Self.knownCodingKeys.contains(key.stringValue) {
            if let value = try? dynamic.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }

        self.init(
            anchorX: anchorX,
            anchorY: anchorY,
            roamRadius: roamRadius,
            relativeEdge: relativeEdge,
            relativeOffsetX: relativeOffsetX,
            relativeOffsetY: relativeOffsetY,
            isRelativeToOrca: isRelativeToOrca,
            unknownFields: extras
        )
    }

    public func encode(to encoder: Encoder) throws {
        var dynamic = encoder.container(keyedBy: DynamicCodingKey.self)
        for (key, value) in unknownFields where !Self.knownCodingKeys.contains(key) {
            if let codingKey = DynamicCodingKey(stringValue: key) {
                try dynamic.encode(value, forKey: codingKey)
            }
        }

        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(anchorX, forKey: .anchorX)
        try container.encode(anchorY, forKey: .anchorY)
        try container.encode(roamRadius, forKey: .roamRadius)
        try container.encodeIfPresent(relativeEdge, forKey: .relativeEdge)
        try container.encodeIfPresent(relativeOffsetX, forKey: .relativeOffsetX)
        try container.encodeIfPresent(relativeOffsetY, forKey: .relativeOffsetY)
        try container.encodeIfPresent(isRelativeToOrca, forKey: .isRelativeToOrca)
    }

    /// Creates a placement from a screen drop coordinate, automatically recording relative-to-Orca offsets
    /// when dropped within or immediately adjacent to Orca's window.
    public static func fromDrop(
        screenCenterX: Double,
        screenBottomY: Double,
        orcaFrame: CGRect?,
        roamRadius: Double
    ) -> PetPlacement {
        if let orca = orcaFrame, orca.width >= 320, orca.height >= 200 {
            let expanded = orca.insetBy(dx: -40.0, dy: -40.0)
            if expanded.contains(CGPoint(x: screenCenterX, y: screenBottomY)) {
                let distLeft = screenCenterX - Double(orca.minX)
                let distRight = Double(orca.maxX) - screenCenterX
                let edge = distRight <= distLeft ? "right" : "left"
                let offsetX = edge == "right" ? distRight : distLeft
                let offsetY = screenBottomY - Double(orca.minY)
                return PetPlacement(
                    anchorX: screenCenterX,
                    anchorY: screenBottomY,
                    roamRadius: roamRadius,
                    relativeEdge: edge,
                    relativeOffsetX: offsetX.rounded(),
                    relativeOffsetY: offsetY.rounded(),
                    isRelativeToOrca: true
                )
            }
        }
        return PetPlacement(
            anchorX: screenCenterX,
            anchorY: screenBottomY,
            roamRadius: roamRadius,
            isRelativeToOrca: false
        )
    }

    /// Resolves this placement into global AppKit screen coordinates given the current Orca frame.
    public func resolvedPoint(orcaFrame: CGRect?) -> (x: Double, y: Double, attachedToOrca: Bool) {
        if isRelativeToOrca == true,
           let orca = orcaFrame,
           let edge = relativeEdge,
           let ox = relativeOffsetX,
           let oy = relativeOffsetY {
            let x = (edge == "right") ? (Double(orca.maxX) - ox) : (Double(orca.minX) + ox)
            let y = Double(orca.minY) + oy
            return (x.rounded(), y.rounded(), true)
        }
        return (anchorX.rounded(), anchorY.rounded(), false)
    }

    public func jsonObject() -> [String: Any] {
        var obj: [String: Any] = [
            "anchor_x": (anchorX * 10.0).rounded() / 10.0,
            "anchor_y": (anchorY * 10.0).rounded() / 10.0,
            "roam_radius": (roamRadius * 10.0).rounded() / 10.0
        ]
        if let relativeEdge {
            obj["edge"] = relativeEdge
        }
        if let relativeOffsetX {
            obj["offset_x"] = (relativeOffsetX * 10.0).rounded() / 10.0
        }
        if let relativeOffsetY {
            obj["offset_y"] = (relativeOffsetY * 10.0).rounded() / 10.0
        }
        if let isRelativeToOrca {
            obj["relative_to_orca"] = isRelativeToOrca
        }
        return obj
    }
}

/// Persisted interactive layout state stored in `~/.local/share/orca-pet-stage/state.json`.
public struct PersistedStageState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 2

    public var schemaVersion: Int
    public var placements: [String: PetPlacement]
    public var hiddenBots: [String]
    public var peekEdges: [String: PeekEdge]
    /// Preserved unknown top-level JSON keys so future/custom state fields survive migrations and saves.
    public var unknownFields: [String: JSONValue]

    public static let empty = PersistedStageState(
        schemaVersion: PersistedStageState.currentSchemaVersion,
        placements: [:],
        hiddenBots: [],
        peekEdges: [:],
        unknownFields: [:]
    )

    static let knownCodingKeys: Set<String> = [
        "schemaVersion", "schema_version", "placements", "hiddenBots", "peekEdges"
    ]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case placements
        case hiddenBots
        case peekEdges
    }

    public init(
        schemaVersion: Int = PersistedStageState.currentSchemaVersion,
        placements: [String: PetPlacement] = [:],
        hiddenBots: [String] = [],
        peekEdges: [String: PeekEdge] = [:],
        unknownFields: [String: JSONValue] = [:]
    ) {
        self.schemaVersion = max(1, schemaVersion)
        var cleanPlacements: [String: PetPlacement] = [:]
        for (rawBot, placement) in placements {
            guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
            cleanPlacements[botId] = placement
        }
        self.placements = cleanPlacements
        let cleanHidden = Set(hiddenBots.compactMap { PersistedEntityKey.normalize($0) })
        self.hiddenBots = cleanHidden.sorted()
        var cleanEdges: [String: PeekEdge] = [:]
        for (rawBot, edge) in peekEdges where edge != .none {
            guard let botId = PersistedEntityKey.normalize(rawBot) else { continue }
            cleanEdges[botId] = edge
        }
        self.peekEdges = cleanEdges
        self.unknownFields = unknownFields.filter { !Self.knownCodingKeys.contains($0.key) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchema = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let placements = try container.decodeIfPresent([String: PetPlacement].self, forKey: .placements) ?? [:]
        let hiddenBots = try container.decodeIfPresent([String].self, forKey: .hiddenBots) ?? []
        let peekEdges = try container.decodeIfPresent([String: PeekEdge].self, forKey: .peekEdges) ?? [:]

        var extras: [String: JSONValue] = [:]
        let dynamic = try decoder.container(keyedBy: DynamicCodingKey.self)
        for key in dynamic.allKeys where !Self.knownCodingKeys.contains(key.stringValue) {
            if let value = try? dynamic.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }

        self.init(
            schemaVersion: decodedSchema < 2 ? Self.currentSchemaVersion : decodedSchema,
            placements: placements,
            hiddenBots: hiddenBots,
            peekEdges: peekEdges,
            unknownFields: extras
        )
    }

    public func encode(to encoder: Encoder) throws {
        var dynamic = encoder.container(keyedBy: DynamicCodingKey.self)
        for (key, value) in unknownFields where !Self.knownCodingKeys.contains(key) {
            if let codingKey = DynamicCodingKey(stringValue: key) {
                try dynamic.encode(value, forKey: codingKey)
            }
        }

        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(placements, forKey: .placements)
        try container.encode(hiddenBots, forKey: .hiddenBots)
        try container.encode(peekEdges, forKey: .peekEdges)
    }
}

public final class PetStateStore: @unchecked Sendable {
    public let fileURL: URL
    private let expectedUID: uid_t

    private let serialQueue = DispatchQueue(label: "com.orca-pet-stage.state-store.serial")
    private var lastValidState: PersistedStageState = .empty
    private var lastRevision: FileRevision?
    private var lastStatus: ConfigStoreStatus = .missing
    private var lastSelfWrittenRevision: FileRevision?
    private var watcher: DirectoryFileWatcher?

    public static var defaultFileURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["ORCA_PET_STAGE_STATE_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/orca-pet-stage/state.json")
    }

    public init(fileURL: URL = PetStateStore.defaultFileURL) {
        self.fileURL = fileURL
        self.expectedUID = getuid()
    }

    init(fileURL: URL, expectedUID: uid_t) {
        self.fileURL = fileURL
        self.expectedUID = expectedUID
    }

    deinit {
        watcher?.stop()
    }

    public var currentLastValidState: PersistedStageState {
        serialQueue.sync { lastValidState }
    }

    public var currentRevision: FileRevision? {
        serialQueue.sync { lastRevision }
    }

    public var currentStatus: ConfigStoreStatus {
        serialQueue.sync { lastStatus }
    }

    public var isWatching: Bool {
        serialQueue.sync { watcher?.isActive ?? false }
    }

    /// Backward-compatible read API. Never mutates disk and falls back to `lastValidState` on corrupt/future/insecure files.
    public func load() -> PersistedStageState {
        loadResult().state
    }

    /// Backward-compatible save API. Preserves unknown fields when updating an existing valid state file,
    /// writes `0600` atomically, backs up v1 raw bytes before upgrading, and refuses to overwrite corrupt/future/insecure files.
    public func save(_ state: PersistedStageState) {
        _ = try? write(state, expectation: .any)
    }

    public func loadResult() -> StateLoadResult {
        serialQueue.sync {
            readLocked(hardenPermissions: true)
        }
    }

    /// Explicit idempotent startup migration for `state.json` (v1 -> v2) with raw-bytes backup (`0600`).
    public func loadAndMigrateIfNeeded() -> StateMigrationResult {
        serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent

            let dirFDOpt: Int32?
            do {
                dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                    dirURL,
                    createIfMissing: false,
                    hardenTo0700: true,
                    expectedUID: expectedUID
                )
            } catch let err as ConfigStoreError {
                lastStatus = .insecure(error: err)
                return StateMigrationResult(
                    outcome: .refusedInsecure(error: err),
                    state: lastValidState,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            } catch {
                let err = ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: errno)
                lastStatus = .insecure(error: err)
                return StateMigrationResult(
                    outcome: .failed(error: err),
                    state: lastValidState,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            }

            guard let dirFD = dirFDOpt else {
                lastStatus = .missing
                lastRevision = nil
                return StateMigrationResult(
                    outcome: .missing,
                    state: lastValidState,
                    revision: nil,
                    status: .missing,
                    permissionsHardened: false
                )
            }
            defer { close(dirFD) }

            do {
                return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
                    let readOutcomeOpt: SecureConfigFileIO.ReadOutcome?
                do {
                    readOutcomeOpt = try SecureConfigFileIO.readSecureFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        maxBytes: SecureConfigFileIO.maxStateBytes,
                        hardenModeTo0600: true,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    lastStatus = .insecure(error: err)
                    return StateMigrationResult(
                        outcome: .refusedInsecure(error: err),
                        state: lastValidState,
                        revision: lastRevision,
                        status: lastStatus,
                        permissionsHardened: false
                    )
                } catch {
                    let err = ConfigStoreError.ioFailure(operation: "read", errnoCode: errno)
                    lastStatus = .insecure(error: err)
                    return StateMigrationResult(
                        outcome: .failed(error: err),
                        state: lastValidState,
                        revision: lastRevision,
                        status: lastStatus,
                        permissionsHardened: false
                    )
                }

                guard let readOutcome = readOutcomeOpt else {
                    lastStatus = .missing
                    lastRevision = nil
                    return StateMigrationResult(
                        outcome: .missing,
                        state: lastValidState,
                        revision: nil,
                        status: .missing,
                        permissionsHardened: false
                    )
                }

                let obj: [String: Any]
                let foundVersion: Int
                do {
                    obj = try SecureConfigFileIO.parseStrictJSONObject(readOutcome.data)
                    foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                } catch let err as ConfigStoreError {
                    lastStatus = .corrupt(error: err, revision: readOutcome.revision)
                    lastRevision = readOutcome.revision
                    return StateMigrationResult(
                        outcome: .refusedCorrupt(error: err),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
                    lastStatus = .corrupt(error: err, revision: readOutcome.revision)
                    lastRevision = readOutcome.revision
                    return StateMigrationResult(
                        outcome: .refusedCorrupt(error: err),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                if foundVersion > PersistedStageState.currentSchemaVersion {
                    lastStatus = .futureVersion(
                        foundVersion: foundVersion,
                        supportedVersion: PersistedStageState.currentSchemaVersion,
                        revision: readOutcome.revision
                    )
                    lastRevision = readOutcome.revision
                    return StateMigrationResult(
                        outcome: .refusedFutureVersion(
                            foundVersion: foundVersion,
                            supportedVersion: PersistedStageState.currentSchemaVersion
                        ),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let decoded: PersistedStageState
                do {
                    decoded = try decodeState(from: readOutcome.data)
                } catch {
                    let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
                    lastStatus = .corrupt(error: err, revision: readOutcome.revision)
                    lastRevision = readOutcome.revision
                    return StateMigrationResult(
                        outcome: .refusedCorrupt(error: err),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                if foundVersion == PersistedStageState.currentSchemaVersion {
                    lastValidState = decoded
                    lastRevision = readOutcome.revision
                    lastStatus = .valid(version: foundVersion, revision: readOutcome.revision)
                    return StateMigrationResult(
                        outcome: .upToDate,
                        state: decoded,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let serialized: Data
                do {
                    serialized = try serialize(decoded)
                } catch {
                    return StateMigrationResult(
                        outcome: .failed(error: .serializationFailed),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let backupURL: URL
                do {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: foundVersion,
                        rawData: readOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    return StateMigrationResult(
                        outcome: .failed(error: err),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    return StateMigrationResult(
                        outcome: .failed(error: .backupFailed(detail: error.localizedDescription)),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let newRevision: FileRevision
                do {
                    newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        data: serialized,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    return StateMigrationResult(
                        outcome: .failed(error: err),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                } catch {
                    return StateMigrationResult(
                        outcome: .failed(error: .ioFailure(operation: "write_migration", errnoCode: errno)),
                        state: lastValidState,
                        revision: readOutcome.revision,
                        status: lastStatus,
                        permissionsHardened: readOutcome.permissionsHardened
                    )
                }

                let actions = ["stateSchema:v\(foundVersion)->v\(PersistedStageState.currentSchemaVersion)"]
                recordSelfWriteLocked(revision: newRevision)
                lastValidState = decoded
                lastRevision = newRevision
                lastStatus = .migrated(
                    fromVersion: foundVersion,
                    toVersion: PersistedStageState.currentSchemaVersion,
                    backupURL: backupURL,
                    actions: actions,
                    revision: newRevision
                )
                return StateMigrationResult(
                    outcome: .migrated(
                        fromVersion: foundVersion,
                        toVersion: PersistedStageState.currentSchemaVersion,
                        backupURL: backupURL,
                        actions: actions
                    ),
                    state: decoded,
                    revision: newRevision,
                    status: lastStatus,
                    permissionsHardened: readOutcome.permissionsHardened
                )
                }
            } catch let err as ConfigStoreError {
                return StateMigrationResult(
                    outcome: .failed(error: err),
                    state: lastValidState,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            } catch {
                let err = ConfigStoreError.ioFailure(operation: "flock", errnoCode: errno)
                return StateMigrationResult(
                    outcome: .failed(error: err),
                    state: lastValidState,
                    revision: lastRevision,
                    status: lastStatus,
                    permissionsHardened: false
                )
            }
        }
    }

    public func write(
        _ state: PersistedStageState,
        expectation: RevisionExpectation = .any,
        forceOverwriteCorrupt: Bool = false
    ) throws -> StateWriteResult {
        try serialQueue.sync {
            try writeLocked(state, expectation: expectation, forceOverwriteCorrupt: forceOverwriteCorrupt)
        }
    }

    public func update(
        expectation: RevisionExpectation = .any,
        _ transform: (inout PersistedStageState) -> Void
    ) throws -> StateWriteResult {
        try serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent
            let createDirIfMissing: Bool
            switch expectation {
            case .any, .missing:
                createDirIfMissing = true
            case .matches:
                createDirIfMissing = false
            }

            let dirFDOpt: Int32?
            do {
                dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                    dirURL,
                    createIfMissing: createDirIfMissing,
                    hardenTo0700: true,
                    expectedUID: expectedUID
                )
            } catch let err as ConfigStoreError {
                lastStatus = .insecure(error: err)
                throw err
            }

            guard let dirFD = dirFDOpt else {
                lastStatus = .missing
                lastRevision = nil
                try checkExpectation(expectation, actual: nil)
                throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
            }
            defer { close(dirFD) }

            // Hold flock across the entire read -> validate -> transform -> backup -> atomic rename cycle.
            return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
                let currentOutcome: SecureConfigFileIO.ReadOutcome?
                do {
                    currentOutcome = try SecureConfigFileIO.readSecureFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        maxBytes: SecureConfigFileIO.maxStateBytes,
                        hardenModeTo0600: true,
                        expectedUID: expectedUID
                    )
                } catch let err as ConfigStoreError {
                    lastStatus = .insecure(error: err)
                    throw err
                }

                let baseState: PersistedStageState
                var sourceVersionToBackup: Int? = nil
                var rawDataToBackup: Data? = nil

                if let currentOutcome {
                    let obj: [String: Any]
                    let foundVersion: Int
                    do {
                        obj = try SecureConfigFileIO.parseStrictJSONObject(currentOutcome.data)
                        foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                    } catch let err as ConfigStoreError {
                        lastStatus = .corrupt(error: err, revision: currentOutcome.revision)
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteCorrupt(detail: "\(err)")
                    }

                    if foundVersion > PersistedStageState.currentSchemaVersion {
                        lastStatus = .futureVersion(
                            foundVersion: foundVersion,
                            supportedVersion: PersistedStageState.currentSchemaVersion,
                            revision: currentOutcome.revision
                        )
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteFutureVersion(
                            found: foundVersion,
                            supported: PersistedStageState.currentSchemaVersion
                        )
                    }

                    try checkExpectation(expectation, actual: currentOutcome.revision)

                    do {
                        baseState = try decodeState(from: currentOutcome.data)
                    } catch {
                        let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
                        lastStatus = .corrupt(error: err, revision: currentOutcome.revision)
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteCorrupt(detail: "\(err)")
                    }

                    if foundVersion < PersistedStageState.currentSchemaVersion {
                        sourceVersionToBackup = foundVersion
                        rawDataToBackup = currentOutcome.data
                    }
                } else {
                    try checkExpectation(expectation, actual: nil)
                    baseState = .empty
                }

                var next = baseState
                transform(&next)
                next.schemaVersion = PersistedStageState.currentSchemaVersion
                let serialized = try serialize(next)

                var backupURL: URL? = nil
                if let sourceVersion = sourceVersionToBackup, let rawData = rawDataToBackup {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: sourceVersion,
                        rawData: rawData,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                }

                let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                    dirFD: dirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    data: serialized,
                    expectedUID: expectedUID
                )
                recordSelfWriteLocked(revision: newRevision)
                lastValidState = next
                lastRevision = newRevision
                lastStatus = .valid(version: PersistedStageState.currentSchemaVersion, revision: newRevision)
                return StateWriteResult(state: next, revision: newRevision, backupURL: backupURL, status: lastStatus)
            }
        }
    }

    public func listBackups() -> [URL] {
        serialQueue.sync {
            SecureConfigFileIO.listBackupURLs(
                dirURL: fileURL.deletingLastPathComponent(),
                baseFileName: fileURL.lastPathComponent,
                expectedUID: expectedUID
            )
        }
    }

    public func restoreBackup(
        from backupURL: URL? = nil,
        expectation: RevisionExpectation = .any
    ) throws -> StateRestoreResult {
        try serialQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let fileName = fileURL.lastPathComponent

            let resolvedBackup: URL
            if let backupURL {
                resolvedBackup = backupURL
            } else if let latest = SecureConfigFileIO.listBackupURLs(
                dirURL: dirURL,
                baseFileName: fileName,
                expectedUID: expectedUID
            ).first {
                resolvedBackup = latest
            } else {
                throw ConfigStoreError.backupNotFound
            }

            let backupDirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                resolvedBackup.deletingLastPathComponent(),
                createIfMissing: false,
                hardenTo0700: false,
                expectedUID: expectedUID
            )
            guard let backupDirFD = backupDirFDOpt else {
                throw ConfigStoreError.backupNotFound
            }
            defer { close(backupDirFD) }

            guard let backupOutcome = try SecureConfigFileIO.readSecureFile(
                dirFD: backupDirFD,
                fileName: resolvedBackup.lastPathComponent,
                displayPath: resolvedBackup.path,
                maxBytes: SecureConfigFileIO.maxStateBytes,
                hardenModeTo0600: true,
                expectedUID: expectedUID
            ) else {
                throw ConfigStoreError.backupNotFound
            }

            let targetDirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                dirURL,
                createIfMissing: true,
                hardenTo0700: true,
                expectedUID: expectedUID
            )
            guard let targetDirFD = targetDirFDOpt else {
                throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
            }
            defer { close(targetDirFD) }

            return try SecureConfigFileIO.withDirectoryLock(dirFD: targetDirFD) {
                let currentOutcome = try SecureConfigFileIO.readSecureFile(
                    dirFD: targetDirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    maxBytes: SecureConfigFileIO.maxStateBytes,
                    hardenModeTo0600: false,
                    expectedUID: expectedUID
                )
                try checkExpectation(expectation, actual: currentOutcome?.revision)

                let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                    dirFD: targetDirFD,
                    fileName: fileName,
                    displayPath: fileURL.path,
                    data: backupOutcome.data,
                    expectedUID: expectedUID
                )
                recordSelfWriteLocked(revision: newRevision)

                let reloaded = readLocked(hardenPermissions: true)
                return StateRestoreResult(
                    state: reloaded.state,
                    restoredFrom: resolvedBackup,
                    revision: newRevision,
                    status: reloaded.status
                )
            }
        }
    }

    @discardableResult
    public func startWatching(
        debounceInterval: TimeInterval = 0.15,
        queue: DispatchQueue = .main,
        onChange: @escaping @Sendable (StateChangeEvent) -> Void
    ) -> Result<Void, ConfigStoreError> {
        // Detach any prior watcher under serialQueue and stop it outside to prevent lock inversion.
        let previous: DirectoryFileWatcher? = serialQueue.sync {
            let old = watcher
            watcher = nil
            _ = readLocked(hardenPermissions: false)
            return old
        }
        previous?.stop()

        let newWatcher = DirectoryFileWatcher(
            fileURL: fileURL,
            debounceInterval: debounceInterval,
            callbackQueue: queue,
            expectedUID: expectedUID
        ) { [weak self] in
            self?.handleDebouncedWatchEvent(onChange: onChange)
        }
        let result = newWatcher.start()
        if case .success = result {
            serialQueue.sync {
                watcher = newWatcher
            }
        }
        return result
    }

    public func stopWatching() {
        let old: DirectoryFileWatcher? = serialQueue.sync {
            let current = watcher
            watcher = nil
            return current
        }
        old?.stop()
    }

    // MARK: - Internal Implementation

    private func handleDebouncedWatchEvent(onChange: @escaping @Sendable (StateChangeEvent) -> Void) {
        let eventOpt: (StateChangeEvent, DirectoryFileWatcher)? = serialQueue.sync {
            guard let activeWatcher = watcher, activeWatcher.isActive else { return nil }
            let previousState = lastValidState
            let previousRevision = lastRevision
            let previousStatus = lastStatus

            let result = readLocked(hardenPermissions: true)
            let now = Date().timeIntervalSince1970

            if let selfRev = lastSelfWrittenRevision,
               let rev = result.revision,
               rev.inode == selfRev.inode,
               rev.sha256 == selfRev.sha256,
               rev.mode == selfRev.mode {
                return nil
            }

            let reason: ConfigChangeReason
            switch result.status {
            case .missing:
                if case .missing = previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalDelete
            case .insecure:
                if result.status == previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalPermissionChange
            case .corrupt, .futureVersion:
                if result.revision == previousRevision && result.status == previousStatus { return nil }
                lastSelfWrittenRevision = nil
                reason = .externalError
            case .valid, .migrated:
                if result.revision == previousRevision { return nil }
                if let prev = previousRevision,
                   let curr = result.revision,
                   prev.sha256 == curr.sha256,
                   prev.mode == curr.mode {
                    return nil
                }
                lastSelfWrittenRevision = nil
                reason = .externalModify
            }

            let event = StateChangeEvent(
                loadResult: result,
                previousState: previousState,
                reason: reason,
                occurredAt: now
            )
            return (event, activeWatcher)
        }

        if let (event, activeWatcher) = eventOpt {
            activeWatcher.dispatchCallback {
                onChange(event)
            }
        }
    }

    private func readLocked(hardenPermissions: Bool) -> StateLoadResult {
        let dirURL = fileURL.deletingLastPathComponent()
        let fileName = fileURL.lastPathComponent

        let dirFDOpt: Int32?
        do {
            dirFDOpt = try SecureConfigFileIO.openSecureParentDirectory(
                dirURL,
                createIfMissing: false,
                hardenTo0700: hardenPermissions,
                expectedUID: expectedUID
            )
        } catch let err as ConfigStoreError {
            lastStatus = .insecure(error: err)
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: errno)
            lastStatus = .insecure(error: err)
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        }

        guard let dirFD = dirFDOpt else {
            lastStatus = .missing
            lastRevision = nil
            return StateLoadResult(
                state: lastValidState,
                status: .missing,
                revision: nil,
                error: nil,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: false
            )
        }
        defer { close(dirFD) }

        let readOutcomeOpt: SecureConfigFileIO.ReadOutcome?
        do {
            readOutcomeOpt = try SecureConfigFileIO.readSecureFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                maxBytes: SecureConfigFileIO.maxStateBytes,
                hardenModeTo0600: hardenPermissions,
                expectedUID: expectedUID
            )
        } catch let err as ConfigStoreError {
            lastStatus = .insecure(error: err)
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.ioFailure(operation: "read", errnoCode: errno)
            lastStatus = .insecure(error: err)
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: lastRevision,
                error: err,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: true
            )
        }

        guard let readOutcome = readOutcomeOpt else {
            lastStatus = .missing
            lastRevision = nil
            return StateLoadResult(
                state: lastValidState,
                status: .missing,
                revision: nil,
                error: nil,
                migrationActions: [],
                permissionsHardened: false,
                usedLastValidFallback: false
            )
        }

        let obj: [String: Any]
        let foundVersion: Int
        do {
            obj = try SecureConfigFileIO.parseStrictJSONObject(readOutcome.data)
            foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
        } catch let err as ConfigStoreError {
            lastStatus = .corrupt(error: err, revision: readOutcome.revision)
            lastRevision = readOutcome.revision
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        } catch {
            let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
            lastStatus = .corrupt(error: err, revision: readOutcome.revision)
            lastRevision = readOutcome.revision
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        }

        if foundVersion > PersistedStageState.currentSchemaVersion {
            let err = ConfigStoreError.futureSchemaVersion(
                found: foundVersion,
                supported: PersistedStageState.currentSchemaVersion
            )
            lastStatus = .futureVersion(
                foundVersion: foundVersion,
                supportedVersion: PersistedStageState.currentSchemaVersion,
                revision: readOutcome.revision
            )
            lastRevision = readOutcome.revision
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        }

        let decoded: PersistedStageState
        do {
            decoded = try decodeState(from: readOutcome.data)
        } catch {
            let err = ConfigStoreError.invalidJSON(detail: error.localizedDescription)
            lastStatus = .corrupt(error: err, revision: readOutcome.revision)
            lastRevision = readOutcome.revision
            return StateLoadResult(
                state: lastValidState,
                status: lastStatus,
                revision: readOutcome.revision,
                error: err,
                migrationActions: [],
                permissionsHardened: readOutcome.permissionsHardened,
                usedLastValidFallback: true
            )
        }

        lastValidState = decoded
        lastRevision = readOutcome.revision
        lastStatus = .valid(version: foundVersion, revision: readOutcome.revision)
        let actions = foundVersion < PersistedStageState.currentSchemaVersion
            ? ["stateSchema:v\(foundVersion)->v\(PersistedStageState.currentSchemaVersion)"]
            : []
        return StateLoadResult(
            state: decoded,
            status: lastStatus,
            revision: readOutcome.revision,
            error: nil,
            migrationActions: actions,
            permissionsHardened: readOutcome.permissionsHardened,
            usedLastValidFallback: false
        )
    }

    private func writeLocked(
        _ state: PersistedStageState,
        expectation: RevisionExpectation,
        forceOverwriteCorrupt: Bool
    ) throws -> StateWriteResult {
        var normalized = state
        normalized.schemaVersion = PersistedStageState.currentSchemaVersion

        let dirURL = fileURL.deletingLastPathComponent()
        let fileName = fileURL.lastPathComponent
        guard let dirFD = try SecureConfigFileIO.openSecureParentDirectory(
            dirURL,
            createIfMissing: true,
            hardenTo0700: true,
            expectedUID: expectedUID
        ) else {
            throw ConfigStoreError.ioFailure(operation: "open_dir", errnoCode: ENOENT)
        }
        defer { close(dirFD) }

        return try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
            let currentOutcome = try SecureConfigFileIO.readSecureFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                maxBytes: SecureConfigFileIO.maxStateBytes,
                hardenModeTo0600: false,
                expectedUID: expectedUID
            )

            var backupURL: URL? = nil
            if let currentOutcome {
                let obj: [String: Any]
                let foundVersion: Int
                do {
                    obj = try SecureConfigFileIO.parseStrictJSONObject(currentOutcome.data)
                    foundVersion = try SecureConfigFileIO.extractSchemaVersion(from: obj)
                } catch let err as ConfigStoreError {
                    if !forceOverwriteCorrupt {
                        lastStatus = .corrupt(error: err, revision: currentOutcome.revision)
                        lastRevision = currentOutcome.revision
                        throw ConfigStoreError.refusedOverwriteCorrupt(detail: "\(err)")
                    }
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: 0,
                        rawData: currentOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                    try checkExpectation(expectation, actual: currentOutcome.revision)
                    let data = try serialize(normalized)
                    let newRev = try SecureConfigFileIO.atomicWritePrivateFile(
                        dirFD: dirFD,
                        fileName: fileName,
                        displayPath: fileURL.path,
                        data: data,
                        expectedUID: expectedUID
                    )
                    recordSelfWriteLocked(revision: newRev)
                    lastValidState = normalized
                    lastRevision = newRev
                    lastStatus = .valid(version: PersistedStageState.currentSchemaVersion, revision: newRev)
                    return StateWriteResult(state: normalized, revision: newRev, backupURL: backupURL, status: lastStatus)
                }

                if foundVersion > PersistedStageState.currentSchemaVersion {
                    lastStatus = .futureVersion(
                        foundVersion: foundVersion,
                        supportedVersion: PersistedStageState.currentSchemaVersion,
                        revision: currentOutcome.revision
                    )
                    lastRevision = currentOutcome.revision
                    throw ConfigStoreError.refusedOverwriteFutureVersion(
                        found: foundVersion,
                        supported: PersistedStageState.currentSchemaVersion
                    )
                }

                try checkExpectation(expectation, actual: currentOutcome.revision)

                // Preserve unknown top-level keys from disk if the caller passed a fresh PersistedStageState without them.
                if normalized.unknownFields.isEmpty {
                    var preserved: [String: JSONValue] = [:]
                    for (key, value) in obj where !PersistedStageState.knownCodingKeys.contains(key) {
                        if let converted = JSONValue(any: value) {
                            preserved[key] = converted
                        }
                    }
                    normalized.unknownFields = preserved
                }

                if foundVersion < PersistedStageState.currentSchemaVersion {
                    backupURL = try SecureConfigFileIO.writeRawBackup(
                        dirFD: dirFD,
                        baseFileName: fileName,
                        sourceVersion: foundVersion,
                        rawData: currentOutcome.data,
                        dirURL: dirURL,
                        expectedUID: expectedUID
                    )
                }
            } else {
                try checkExpectation(expectation, actual: nil)
            }

            let serialized = try serialize(normalized)
            let newRevision = try SecureConfigFileIO.atomicWritePrivateFile(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                data: serialized,
                expectedUID: expectedUID
            )
            recordSelfWriteLocked(revision: newRevision)
            lastValidState = normalized
            lastRevision = newRevision
            lastStatus = .valid(version: PersistedStageState.currentSchemaVersion, revision: newRevision)
            return StateWriteResult(state: normalized, revision: newRevision, backupURL: backupURL, status: lastStatus)
        }
    }

    private func decodeState(from data: Data) throws -> PersistedStageState {
        let decoded = try JSONDecoder().decode(PersistedStageState.self, from: data)
        return PersistedStageState(
            schemaVersion: decoded.schemaVersion,
            placements: decoded.placements,
            hiddenBots: decoded.hiddenBots,
            peekEdges: decoded.peekEdges,
            unknownFields: decoded.unknownFields
        )
    }

    private func serialize(_ state: PersistedStageState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(state)
        } catch {
            throw ConfigStoreError.serializationFailed
        }
    }

    private func checkExpectation(_ expectation: RevisionExpectation, actual: FileRevision?) throws {
        switch expectation {
        case .any:
            return
        case .missing:
            if actual != nil {
                throw ConfigStoreError.versionConflict(expected: expectation, actual: actual)
            }
        case .matches(let expected):
            if actual != expected {
                throw ConfigStoreError.versionConflict(expected: expectation, actual: actual)
            }
        }
    }

    private func recordSelfWriteLocked(revision: FileRevision) {
        lastSelfWrittenRevision = revision
    }
}
