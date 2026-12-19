import CoreGraphics
import Foundation

/// Persisted custom home anchor for a dragged pet.
/// Supports relative-to-Orca coordinates (so pets follow Orca window moves/resizes)
/// while remaining 100% backward-compatible with legacy absolute `anchorX` / `anchorY` entries.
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

    public init(
        anchorX: Double,
        anchorY: Double,
        roamRadius: Double = 75.0,
        relativeEdge: String? = nil,
        relativeOffsetX: Double? = nil,
        relativeOffsetY: Double? = nil,
        isRelativeToOrca: Bool? = nil
    ) {
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.roamRadius = StageConfig.clampRoamRadius(roamRadius)
        self.relativeEdge = relativeEdge
        self.relativeOffsetX = relativeOffsetX
        self.relativeOffsetY = relativeOffsetY
        self.isRelativeToOrca = isRelativeToOrca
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
    public var placements: [String: PetPlacement]
    public var hiddenBots: [String]
    public var peekEdges: [String: PeekEdge]

    public static let empty = PersistedStageState(placements: [:], hiddenBots: [], peekEdges: [:])

    enum CodingKeys: String, CodingKey {
        case placements
        case hiddenBots
        case peekEdges
    }

    public init(
        placements: [String: PetPlacement] = [:],
        hiddenBots: [String] = [],
        peekEdges: [String: PeekEdge] = [:]
    ) {
        var cleanPlacements: [String: PetPlacement] = [:]
        for (rawBot, placement) in placements {
            guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
            cleanPlacements[botId] = placement
        }
        self.placements = cleanPlacements
        let cleanHidden = Set(hiddenBots.compactMap { BotIdNormalizer.normalize($0) })
        self.hiddenBots = cleanHidden.sorted()
        var cleanEdges: [String: PeekEdge] = [:]
        for (rawBot, edge) in peekEdges where edge != .none {
            guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
            cleanEdges[botId] = edge
        }
        self.peekEdges = cleanEdges
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let placements = try container.decodeIfPresent([String: PetPlacement].self, forKey: .placements) ?? [:]
        let hiddenBots = try container.decodeIfPresent([String].self, forKey: .hiddenBots) ?? []
        let peekEdges = try container.decodeIfPresent([String: PeekEdge].self, forKey: .peekEdges) ?? [:]
        self.init(placements: placements, hiddenBots: hiddenBots, peekEdges: peekEdges)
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
        FilePermissions.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        FilePermissions.hardenExistingFile(fileURL)
        if let decoded = try? JSONDecoder().decode(PersistedStageState.self, from: data) {
            return PersistedStageState(
                placements: decoded.placements,
                hiddenBots: decoded.hiddenBots,
                peekEdges: decoded.peekEdges
            )
        }
        return .empty
    }

    public func save(_ state: PersistedStageState) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            _ = FilePermissions.writePrivateFile(data, to: fileURL)
        }
    }
}
