import Foundation

/// Persisted custom home anchor (global AppKit screen coordinates) for a dragged pet.
public struct PetPlacement: Codable, Equatable, Sendable {
    public var anchorX: Double
    public var anchorY: Double
    public var roamRadius: Double

    public init(anchorX: Double, anchorY: Double, roamRadius: Double = 75.0) {
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.roamRadius = StageConfig.clampRoamRadius(roamRadius)
    }

    public func jsonObject() -> [String: Any] {
        [
            "anchor_x": (anchorX * 10.0).rounded() / 10.0,
            "anchor_y": (anchorY * 10.0).rounded() / 10.0,
            "roam_radius": (roamRadius * 10.0).rounded() / 10.0
        ]
    }
}

/// Persisted interactive layout state stored in `~/.local/share/orca-pet-stage/state.json`.
public struct PersistedStageState: Codable, Equatable, Sendable {
    public var placements: [String: PetPlacement]
    public var hiddenBots: [String]

    public static let empty = PersistedStageState(placements: [:], hiddenBots: [])

    public init(placements: [String: PetPlacement] = [:], hiddenBots: [String] = []) {
        var cleanPlacements: [String: PetPlacement] = [:]
        for (rawBot, placement) in placements {
            guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
            cleanPlacements[botId] = placement
        }
        self.placements = cleanPlacements
        let cleanHidden = Set(hiddenBots.compactMap { BotIdNormalizer.normalize($0) })
        self.hiddenBots = cleanHidden.sorted()
    }
}

public final class PetStateStore: @unchecked Sendable {
    public let fileURL: URL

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
    }

    public func load() -> PersistedStageState {
        guard let data = try? Data(contentsOf: fileURL) else {
            return .empty
        }
        if let decoded = try? JSONDecoder().decode(PersistedStageState.self, from: data) {
            return PersistedStageState(placements: decoded.placements, hiddenBots: decoded.hiddenBots)
        }
        return .empty
    }

    public func save(_ state: PersistedStageState) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
