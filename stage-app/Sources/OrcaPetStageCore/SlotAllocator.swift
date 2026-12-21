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
            let step = max(128.0, (spriteWidth * 1.34).rounded())
            let raw = stageWidth - 80.0 - Double(i) * step
            return min(max(raw.rounded(), bounds.lo), bounds.hi)

        case .bottomLeft:
            let step = max(128.0, (spriteWidth * 1.34).rounded())
            let raw = 58.0 + Double(i) * step
            return min(max(raw.rounded(), bounds.lo), bounds.hi)

        case .aboveComposer:
            let step = max(128.0, (spriteWidth * 1.34).rounded())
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
        let minSeparation = max(126.0, (spriteWidth * 1.32).rounded())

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

    /// Maps simplified v0.5.0 `DisplayMode` to an effective dock edge so `.aboveComposer`
    /// (an Orca-only layout zone) never floats pets mid-screen in `.desktop` mode.
    public static func effectiveDockEdge(for displayMode: DisplayMode, configured: DockEdge) -> DockEdge {
        switch displayMode {
        case .desktop:
            return (configured == .aboveComposer) ? .auto : configured
        case .follow:
            return configured
        }
    }

    /// Computes desktop baseline Y (AppKit bottom-left) neatly above the visible screen bottom / Dock.
    public static func desktopBaselineY(visibleFrame: CGRect, inset: Double = 4.0) -> Double {
        (Double(visibleFrame.minY) + max(0.0, inset)).rounded()
    }

    /// Preserves existing non-overlapping slots across Snapshot updates and assigns fresh slots
    /// deterministically for newly entering entities.
    public static func stableSlotMap(
        entityIds: [String],
        existingSlots: [String: Double],
        stageWidth: Double,
        spriteWidth: Double,
        dockEdge: DockEdge = .auto
    ) -> [String: Double] {
        let bounds = horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
        let minSeparation = max(72.0, spriteWidth * 0.82)
        let mode = resolvedDockMode(dockEdge: dockEdge, stageWidth: stageWidth)

        let uniqueIds = Array(Set(entityIds)).sorted()
        var result: [String: Double] = [:]

        // First retain valid existing slots in deterministic order, resolving collisions only if needed.
        let orderedExisting = uniqueIds.filter { existingSlots[$0] != nil }.sorted { lhs, rhs in
            let lx = existingSlots[lhs] ?? 0.0
            let rx = existingSlots[rhs] ?? 0.0
            if mode == .bottomRight {
                if lx != rx { return lx > rx }
            } else {
                if lx != rx { return lx < rx }
            }
            return lhs < rhs
        }

        for id in orderedExisting {
            guard let raw = existingSlots[id] else { continue }
            let clamped = min(max(raw.rounded(), bounds.lo), bounds.hi)
            let overlaps = result.values.contains { abs($0 - clamped) < minSeparation }
            if !overlaps || bounds.hi <= bounds.lo {
                result[id] = clamped
            } else {
                result[id] = allocateSlot(
                    for: id,
                    occupied: result,
                    stageWidth: stageWidth,
                    spriteWidth: spriteWidth,
                    dockEdge: dockEdge
                )
            }
        }

        // Allocate fresh slots for new entities without shifting already-seated pets.
        for id in uniqueIds where result[id] == nil {
            result[id] = allocateSlot(
                for: id,
                occupied: result,
                stageWidth: stageWidth,
                spriteWidth: spriteWidth,
                dockEdge: dockEdge
            )
        }
        return result
    }

    /// Computes non-overlapping collaboration pair targets within `bounds` while keeping pair distance
    /// between `minSpacing` and `maxSpacing`.
    public static func interactionPairTargets(
        fromX: Double,
        toX: Double,
        bounds: (lo: Double, hi: Double),
        spriteWidth: Double,
        maxSpacing: Double
    ) -> (fromX: Double, toX: Double) {
        let minSep = max(108.0, spriteWidth * 1.15)
        let maxSep = max(minSep, maxSpacing)
        let availableWidth = max(0.0, bounds.hi - bounds.lo)
        let effectiveMaxSep = min(maxSep, availableWidth)
        let effectiveMinSep = min(minSep, availableWidth)
        let dist = abs(fromX - toX)

        if dist <= effectiveMaxSep && dist >= effectiveMinSep {
            return (
                fromX: min(max(fromX, bounds.lo), bounds.hi).rounded(),
                toX: min(max(toX, bounds.lo), bounds.hi).rounded()
            )
        }

        let targetSep = min(max(dist, effectiveMinSep), effectiveMaxSep)
        let rawMid = (fromX + toX) * 0.5
        let midLo = bounds.lo + targetSep * 0.5
        let midHi = max(midLo, bounds.hi - targetSep * 0.5)
        let mid = min(max(rawMid, midLo), midHi)
        let fromOnLeft = (fromX <= toX)
        let newFromX = min(max(fromOnLeft ? (mid - targetSep * 0.5) : (mid + targetSep * 0.5), bounds.lo), bounds.hi).rounded()
        let newToX = min(max(fromOnLeft ? (mid + targetSep * 0.5) : (mid - targetSep * 0.5), bounds.lo), bounds.hi).rounded()
        return (fromX: newFromX, toX: newToX)
    }

    public static func offscreenEntryX(targetX: Double, stageWidth: Double, spriteWidth: Double) -> Double {
        let offscreenMargin = spriteWidth * 0.5 + 36.0
        let distLeft = targetX
        let distRight = stageWidth - targetX
        return (distLeft <= distRight) ? -offscreenMargin : (stageWidth + offscreenMargin)
    }

    public static func offscreenExitX(currentX: Double, stageWidth: Double, spriteWidth: Double) -> Double {
        let offscreenMargin = spriteWidth * 0.5 + 16.0
        let distLeft = currentX
        let distRight = stageWidth - currentX
        return (distLeft <= distRight) ? -offscreenMargin : (stageWidth + offscreenMargin)
    }

    public struct ScreenPlacementCandidate: Equatable, Sendable {
        public let botId: String
        public let position: CGPoint
        public let isDragging: Bool
        public let isPeeking: Bool
        public let priorityRank: Int

        public init(
            botId: String,
            position: CGPoint,
            isDragging: Bool = false,
            isPeeking: Bool = false,
            priorityRank: Int = 0
        ) {
            self.botId = botId
            self.position = position
            self.isDragging = isDragging
            self.isPeeking = isPeeking
            self.priorityRank = priorityRank
        }
    }

    /// Preserves each pet's screen position as-is (runtime bot-to-bot collision avoidance is disabled).
    public static func resolveNonOverlappingScreenPositions(
        candidates: [ScreenPlacementCandidate],
        windowWidth: CGFloat,
        windowHeight: CGFloat,
        minHorizontalGap: CGFloat = 6.0,
        screenFrames: [CGRect]
    ) -> [String: CGPoint] {
        var result: [String: CGPoint] = [:]
        result.reserveCapacity(candidates.count)
        for item in candidates {
            result[item.botId] = item.position
        }
        return result
    }

    /// Clamps a newly dropped pet's position within the target screen (or `boundingRect`) bounds
    /// without nudging it away from stationary pets (runtime bot-to-bot avoidance is disabled).
    public static func resolveDropPosition(
        droppedPosition: CGPoint,
        stationaryPositions: [CGPoint],
        windowWidth: CGFloat,
        windowHeight: CGFloat,
        minHorizontalGap: CGFloat = 6.0,
        screenFrames: [CGRect],
        boundingRect: CGRect? = nil
    ) -> CGPoint {
        let targetScreen = boundingRect ?? PetGeometry.bestScreenFrame(
            for: droppedPosition,
            frames: screenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : screenFrames
        )
        let safeWidth = max(1.0, windowWidth)
        let halfW = safeWidth * 0.5
        let loX = targetScreen.minX + halfW + 4.0
        let hiX = max(loX, targetScreen.maxX - halfW - 4.0)
        let clampedX = min(max(droppedPosition.x, loX), hiX)
        return CGPoint(x: clampedX, y: droppedPosition.y)
    }
}
