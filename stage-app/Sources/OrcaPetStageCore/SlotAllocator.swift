import Foundation

public enum SlotAllocator {
    /// Base logical render size: 48x52 logical pixels * 2 = 96x104pt (exact 1:1 with 192x208 on 2x Retina)
    public static let baseSpriteWidth: Double = 96.0
    public static let baseSpriteHeight: Double = 104.0

    public static func spriteSize(scale: Double) -> (width: Double, height: Double) {
        let clamped = StageConfig.clampScale(scale)
        return (
            width: (baseSpriteWidth * clamped).rounded(),
            height: (baseSpriteHeight * clamped).rounded()
        )
    }

    public static func horizontalBounds(stageWidth: Double, spriteWidth: Double) -> (lo: Double, hi: Double) {
        let preferredMargin = max(84.0, spriteWidth * 0.90)
        let maxFeasibleMargin = max(20.0, stageWidth * 0.22)
        let margin = min(preferredMargin, maxFeasibleMargin)
        let lo = margin
        let hi = max(lo, stageWidth - margin)
        return (lo, hi)
    }

    /// Allocates a non-overlapping X coordinate for `botId` without moving already-seated bots.
    public static func allocateSlot(
        for botId: String,
        occupied: [String: Double],
        stageWidth: Double,
        spriteWidth: Double
    ) -> Double {
        let bounds = horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
        if let existing = occupied[botId] {
            return min(max(existing, bounds.lo), bounds.hi)
        }
        guard bounds.hi > bounds.lo else {
            return stageWidth * 0.5
        }

        let others = occupied.values.sorted()
        let span = bounds.hi - bounds.lo

        // First bot on stage: pick a pleasant balanced position (deterministically varied by botId, avoiding extreme edges).
        if others.isEmpty {
            let bucket = Double(StableHash.fnv1a64(botId) % 9) / 8.0
            let frac = 0.34 + bucket * 0.32
            return (bounds.lo + span * frac).rounded()
        }

        // Build candidate positions: evenly sampled grid + exact gap midpoints + boundary anchors.
        var candidates: [Double] = []
        let gridSteps = 48
        candidates.reserveCapacity(gridSteps + others.count + 4)
        for i in 0...gridSteps {
            candidates.append(bounds.lo + span * (Double(i) / Double(gridSteps)))
        }
        candidates.append((bounds.lo + others[0]) * 0.5)
        candidates.append((others[others.count - 1] + bounds.hi) * 0.5)
        for i in 0..<(others.count - 1) {
            candidates.append((others[i] + others[i + 1]) * 0.5)
        }

        let center = (bounds.lo + bounds.hi) * 0.5
        let preferredSpacing = spriteWidth * 1.65

        var bestX = center
        var bestScore = -Double.greatestFiniteMagnitude

        for x in candidates {
            var minDist = Double.greatestFiniteMagnitude
            for ox in others {
                let d = abs(x - ox)
                if d < minDist { minDist = d }
            }
            // Primary objective: guarantee generous non-overlapping spacing up to preferredSpacing,
            // then favor harmonious interior placement rather than slamming into extreme corners.
            let cappedGap = min(minDist, preferredSpacing)
            let centerBias = 1.0 - (abs(x - center) / max(1.0, span * 0.5))
            let edgeClearance = min(x - bounds.lo, bounds.hi - x)
            let score = cappedGap * 100.0 + min(minDist, preferredSpacing * 1.45) * 8.0 + centerBias * 38.0 + min(edgeClearance, 72.0) * 0.45
            if score > bestScore {
                bestScore = score
                bestX = x
            }
        }

        return min(max(bestX.rounded(), bounds.lo), bounds.hi)
    }

    /// Re-clamps occupied slots after Orca window resize without reshuffling everyone.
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
