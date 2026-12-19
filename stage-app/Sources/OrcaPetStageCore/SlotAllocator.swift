import CoreGraphics
import Foundation

public enum ResolvedDockMode: String, Equatable, Sendable {
    case bottomRight = "bottom-right"
    case bottomLeft = "bottom-left"
    case aboveComposer = "above-composer"
}

public enum BubbleHorizontalBias: Equatable, Sendable {
    case centered
    case inwardLeft
    case inwardRight
}

public enum SlotAllocator {
    /// Base logical render size: 48x52 logical pixels * 2 = 96x104pt (exact 1:1 with 192x208 on 2x Retina)
    public static let baseSpriteWidth: Double = 96.0
    public static let baseSpriteHeight: Double = 104.0

    public static let wideWindowThresholdPt: Double = 1280.0
    public static let mediumWindowThresholdPt: Double = 760.0

    public static func spriteSize(scale: Double) -> (width: Double, height: Double) {
        let clamped = StageConfig.clampScale(scale)
        return (
            width: (baseSpriteWidth * clamped).rounded(),
            height: (baseSpriteHeight * clamped).rounded()
        )
    }

    /// Resolves `dockEdge: .auto` into a concrete safe zone based on Orca's window width:
    /// - Wide / fullscreen (`>= 1280pt`): bottom-right margin tray (avoids centered chat column & send button)
    /// - Half-screen / medium (`760..<1280pt`): bottom-left sidebar footer (avoids right-hand chat & composer)
    /// - Narrow (`< 760pt`): above composer (`bottomSafeInset` default 156pt, narrow patrol radius ±28pt)
    public static func resolvedDockMode(dockEdge: DockEdge, stageWidth: Double) -> ResolvedDockMode {
        switch dockEdge {
        case .bottomRight:
            return .bottomRight
        case .bottomLeft:
            return .bottomLeft
        case .aboveComposer:
            return .aboveComposer
        case .auto:
            if stageWidth >= wideWindowThresholdPt {
                return .bottomRight
            } else if stageWidth >= mediumWindowThresholdPt {
                return .bottomLeft
            } else {
                return .aboveComposer
            }
        }
    }

    public static func bubbleBias(for mode: ResolvedDockMode) -> BubbleHorizontalBias {
        switch mode {
        case .bottomRight: return .inwardLeft
        case .bottomLeft: return .inwardRight
        case .aboveComposer: return .centered
        }
    }

    public static func effectiveFreeRoamRadius(configRadius: Double, mode: ResolvedDockMode) -> Double {
        switch mode {
        case .bottomRight, .bottomLeft:
            return min(configRadius, 28.0)
        case .aboveComposer:
            return min(configRadius, 28.0)
        }
    }

    public static func horizontalBounds(stageWidth: Double, spriteWidth: Double) -> (lo: Double, hi: Double) {
        let halfW = spriteWidth * 0.5
        let margin = max(halfW + 8.0, min(52.0, stageWidth * 0.08))
        let lo = margin
        let hi = max(lo, stageWidth - margin)
        return (lo, hi)
    }

    /// Computes the baseline Y (AppKit bottom-left) for unanchored pets in the active dock mode.
    public static func freeRoamBaselineY(
        orcaAppKitFrame: CGRect,
        spriteHeight: Double,
        dockEdge: DockEdge,
        bottomSafeInset: Double
    ) -> Double {
        let mode = resolvedDockMode(dockEdge: dockEdge, stageWidth: Double(orcaAppKitFrame.width))
        switch mode {
        case .bottomRight, .bottomLeft:
            return (Double(orcaAppKitFrame.minY) + 4.0).rounded()
        case .aboveComposer:
            return PetGeometry.defaultFreeRoamBaselineY(
                orcaAppKitFrame: orcaAppKitFrame,
                spriteHeight: spriteHeight,
                bottomSafeInset: bottomSafeInset
            )
        }
    }

    /// Computes the N-th safe dock slot X (0-indexed) within `stageWidth` for the given dock mode.
    public static func dockSlotX(
        index: Int,
        mode: ResolvedDockMode,
        stageWidth: Double,
        spriteWidth: Double
    ) -> Double {
        let bounds = horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
        let i = max(0, index)
        switch mode {
        case .bottomRight:
            let step = max(108.0, (spriteWidth * 1.12).rounded())
            let raw = stageWidth - 80.0 - Double(i) * step
            return min(max(raw.rounded(), bounds.lo), bounds.hi)

        case .bottomLeft:
            let step = max(92.0, (spriteWidth * 0.96).rounded())
            let raw = 58.0 + Double(i) * step
            return min(max(raw.rounded(), bounds.lo), bounds.hi)

        case .aboveComposer:
            let step = max(96.0, (spriteWidth * 1.05).rounded())
            let raw = stageWidth - 76.0 - Double(i) * step
            return min(max(raw.rounded(), bounds.lo), bounds.hi)
        }
    }

    /// Allocates a non-overlapping safe dock X coordinate for `botId` without throwing it into the composer center.
    public static func allocateSlot(
        for botId: String,
        occupied: [String: Double],
        stageWidth: Double,
        spriteWidth: Double,
        dockEdge: DockEdge = .auto
    ) -> Double {
        let bounds = horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
        if let existing = occupied[botId] {
            return min(max(existing, bounds.lo), bounds.hi)
        }
        guard bounds.hi > bounds.lo else {
            return (stageWidth * 0.5).rounded()
        }

        let mode = resolvedDockMode(dockEdge: dockEdge, stageWidth: stageWidth)
        let others = Array(occupied.values)
        let minSeparation = max(72.0, spriteWidth * 0.82)

        // Pick the first unoccupied dock tray slot (0, 1, 2, ...) with safe spacing
        for idx in 0..<12 {
            let candidate = dockSlotX(index: idx, mode: mode, stageWidth: stageWidth, spriteWidth: spriteWidth)
            let tooClose = others.contains { abs($0 - candidate) < minSeparation }
            if !tooClose {
                return candidate
            }
        }

        // Fallback if stage is very crowded: pick the slot maximizing distance from others
        var bestX = dockSlotX(index: others.count, mode: mode, stageWidth: stageWidth, spriteWidth: spriteWidth)
        var bestMinDist = -1.0
        for step in 0...32 {
            let x = (bounds.lo + (bounds.hi - bounds.lo) * (Double(step) / 32.0)).rounded()
            let minDist = others.map { abs($0 - x) }.min() ?? Double.greatestFiniteMagnitude
            if minDist > bestMinDist {
                bestMinDist = minDist
                bestX = x
            }
        }
        return min(max(bestX, bounds.lo), bounds.hi)
    }

    /// Re-lays out unanchored slots cleanly when Orca resizes or dock mode changes, preserving relative slot order.
    public static func relayoutSlots(
        botIds: [String],
        existingX: [String: Double],
        stageWidth: Double,
        spriteWidth: Double,
        dockEdge: DockEdge
    ) -> [String: Double] {
        let mode = resolvedDockMode(dockEdge: dockEdge, stageWidth: stageWidth)
        let ordered = botIds.sorted { lhs, rhs in
            let lx = existingX[lhs] ?? 0
            let rx = existingX[rhs] ?? 0
            if mode == .bottomRight {
                if lx != rx { return lx > rx }
            } else {
                if lx != rx { return lx < rx }
            }
            return lhs < rhs
        }
        var result: [String: Double] = [:]
        for (idx, botId) in ordered.enumerated() {
            result[botId] = dockSlotX(index: idx, mode: mode, stageWidth: stageWidth, spriteWidth: spriteWidth)
        }
        return result
    }

    /// Computes horizontal X offset so an edge-peeked pet hides half its body off-edge until revealed.
    public static func peekOffsetX(
        edge: PeekEdge,
        spriteWidth: Double,
        revealed: Bool
    ) -> Double {
        guard edge != .none, !revealed else { return 0.0 }
        let tuck = (spriteWidth * 0.44).rounded()
        return edge == .left ? -tuck : tuck
    }

    /// Re-clamps occupied slots after minor Orca window resize without reshuffling everyone.
    public static func reclampSlots(
        occupied: [String: Double],
        stageWidth: Double,
        spriteWidth: Double
    ) -> [String: Double] {
        let bounds = horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
        var result: [String: Double] = [:]
        for (botId, x) in occupied {
            result[botId] = min(max(x, bounds.lo), bounds.hi)
        }
        return result
    }
}
