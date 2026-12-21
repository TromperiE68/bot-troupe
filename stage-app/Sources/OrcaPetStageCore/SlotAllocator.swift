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
        let offscreenMargin = spriteWidth * 0.5 + 14.0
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

    /// Non-destructively separates visible stationary pet windows whose rendered screen rects would overlap
    /// (for example when neighboring saved anchors or transitioning pets collide on the same baseline),
    /// preserving each bot's persisted anchor in `state.json` while preventing click-target stealing.
    /// Actively dragged pets (`isDragging == true`) are excluded so dragging never displaces stationary pets.
    public static func resolveNonOverlappingScreenPositions(
        candidates: [ScreenPlacementCandidate],
        windowWidth: CGFloat,
        windowHeight: CGFloat,
        minHorizontalGap: CGFloat = 6.0,
        screenFrames: [CGRect]
    ) -> [String: CGPoint] {
        var result: [String: CGPoint] = [:]
        var stationaryCandidates: [ScreenPlacementCandidate] = []
        stationaryCandidates.reserveCapacity(candidates.count)

        for item in candidates {
            if item.isDragging {
                result[item.botId] = item.position
            } else {
                stationaryCandidates.append(item)
            }
        }

        guard stationaryCandidates.count > 1 else {
            for item in stationaryCandidates {
                result[item.botId] = item.position
            }
            return result
        }

        let safeWidth = max(1.0, windowWidth)
        let safeHeight = max(1.0, windowHeight)
        let minCenterDistance = safeWidth + max(0.0, minHorizontalGap)
        let verticalOverlapThreshold = safeHeight * 0.85

        // Stable deterministic priority: peeking first, then higher priorityRank, then canonical botId.
        let ordered = stationaryCandidates.sorted { lhs, rhs in
            if lhs.isPeeking != rhs.isPeeking { return lhs.isPeeking }
            if lhs.priorityRank != rhs.priorityRank { return lhs.priorityRank > rhs.priorityRank }
            return lhs.botId < rhs.botId
        }

        var placed: [(botId: String, pos: CGPoint)] = []
        placed.reserveCapacity(ordered.count)

        func collides(_ candidatePos: CGPoint) -> Bool {
            for existing in placed {
                if abs(existing.pos.y - candidatePos.y) < verticalOverlapThreshold
                    && abs(existing.pos.x - candidatePos.x) < minCenterDistance {
                    return true
                }
            }
            return false
        }

        for item in ordered {
            if item.isPeeking || !collides(item.position) {
                placed.append((item.botId, item.position))
                continue
            }

            let targetScreen = PetGeometry.bestScreenFrame(
                for: item.position,
                frames: screenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : screenFrames
            )
            let halfW = safeWidth * 0.5
            let loX = targetScreen.minX + halfW + 4.0
            let hiX = max(loX, targetScreen.maxX - halfW - 4.0)
            let originX = min(max(item.position.x, loX), hiX)

            var chosenX: CGFloat? = nil
            var bestDistance = CGFloat.greatestFiniteMagnitude
            let maxSteps = max(4, Int(ceil((hiX - loX) / max(1.0, minCenterDistance))) + 2)
            for step in 1...maxSteps {
                let offset = CGFloat(step) * minCenterDistance
                for sign in [CGFloat(1.0), CGFloat(-1.0)] {
                    let candX = min(max((originX + sign * offset).rounded(), loX), hiX)
                    let candPos = CGPoint(x: candX, y: item.position.y)
                    if !collides(candPos) {
                        let dist = abs(candX - originX)
                        if dist < bestDistance {
                            bestDistance = dist
                            chosenX = candX
                        }
                    }
                }
                if chosenX != nil {
                    break
                }
            }

            // Fallback scan if dense edge clamping prevented exact step placement: pick position maximizing min clearance.
            if chosenX == nil {
                var bestFallbackX = originX
                var bestMinClearance: CGFloat = -1.0
                for idx in 0...48 {
                    let frac = CGFloat(idx) / 48.0
                    let candX = (loX + (hiX - loX) * frac).rounded()
                    let minClear = placed
                        .filter { abs($0.pos.y - item.position.y) < verticalOverlapThreshold }
                        .map { abs($0.pos.x - candX) }
                        .min() ?? CGFloat.greatestFiniteMagnitude
                    if minClear > bestMinClearance {
                        bestMinClearance = minClear
                        bestFallbackX = candX
                    }
                }
                chosenX = bestFallbackX
            }

            placed.append((item.botId, CGPoint(x: chosenX ?? originX, y: item.position.y)))
        }

        for entry in placed {
            result[entry.botId] = entry.pos
        }
        return result
    }

    /// Resolves a newly dropped pet's position against fixed stationary pets.
    /// Stationary pets are never moved; if the drop position collides, only the dropped pet is
    /// nudged to the nearest non-overlapping point within the target screen bounds.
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
        let safeHeight = max(1.0, windowHeight)
        let minCenterDistance = safeWidth + max(0.0, minHorizontalGap)
        let verticalOverlapThreshold = safeHeight * 0.85
        let halfW = safeWidth * 0.5
        let loX = targetScreen.minX + halfW + 4.0
        let hiX = max(loX, targetScreen.maxX - halfW - 4.0)
        let clampedX = min(max(droppedPosition.x, loX), hiX)
        let clampedDrop = CGPoint(x: clampedX, y: droppedPosition.y)

        func collides(_ pos: CGPoint) -> Bool {
            for existing in stationaryPositions {
                if abs(existing.y - pos.y) < verticalOverlapThreshold
                    && abs(existing.x - pos.x) < minCenterDistance {
                    return true
                }
            }
            return false
        }

        if !collides(clampedDrop) {
            return clampedDrop
        }

        let originX = clampedX.rounded()
        let maxOffset = Int(ceil(hiX - loX))
        if maxOffset >= 1 {
            for step in 1...maxOffset {
                let offset = CGFloat(step)
                let rightX = originX + offset
                let leftX = originX - offset
                let rightValid = rightX <= hiX && !collides(CGPoint(x: rightX, y: droppedPosition.y))
                let leftValid = leftX >= loX && !collides(CGPoint(x: leftX, y: droppedPosition.y))
                if rightValid && leftValid {
                    // Deterministic tie-breaker: prefer side closer to screen horizontal center
                    let screenMidX = targetScreen.midX
                    let chosenX = abs(rightX - screenMidX) <= abs(leftX - screenMidX) ? rightX : leftX
                    return CGPoint(x: chosenX, y: droppedPosition.y)
                }
                if rightValid {
                    return CGPoint(x: rightX, y: droppedPosition.y)
                }
                if leftValid {
                    return CGPoint(x: leftX, y: droppedPosition.y)
                }
            }
        }

        // Crowded edge fallback: pick in-bounds X maximizing clearance from same-band stationary pets.
        var bestFallbackX = originX
        var bestMinClearance: CGFloat = -1.0
        var bestDistFromOrigin = CGFloat.greatestFiniteMagnitude
        for idx in 0...64 {
            let frac = CGFloat(idx) / 64.0
            let candX = (loX + (hiX - loX) * frac).rounded()
            let minClear = stationaryPositions
                .filter { abs($0.y - droppedPosition.y) < verticalOverlapThreshold }
                .map { abs($0.x - candX) }
                .min() ?? CGFloat.greatestFiniteMagnitude
            let dist = abs(candX - originX)
            if minClear > bestMinClearance + 0.5
                || (abs(minClear - bestMinClearance) <= 0.5 && dist < bestDistFromOrigin) {
                bestMinClearance = minClear
                bestDistFromOrigin = dist
                bestFallbackX = candX
            }
        }
        return CGPoint(x: bestFallbackX, y: droppedPosition.y)
    }
}
