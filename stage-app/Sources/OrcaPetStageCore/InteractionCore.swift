import CoreGraphics
import Foundation

// MARK: - Click vs Drag Threshold State Machine

public enum DragOutcome: Equatable, Sendable {
    case click
    case dropped(origin: CGPoint)
    case none
}

public struct DragUpdate: Equatable, Sendable {
    public let isDragging: Bool
    public let origin: CGPoint
    public let distanceMoved: Double

    public init(isDragging: Bool, origin: CGPoint, distanceMoved: Double) {
        self.isDragging = isDragging
        self.origin = origin
        self.distanceMoved = distanceMoved
    }
}

/// Distinguishes a gentle click from a deliberate drag using a configurable threshold (default 5pt).
public struct DragInteractionTracker: Equatable, Sendable {
    public let thresholdPt: Double
    public private(set) var isTracking: Bool = false
    public private(set) var hasExceededThreshold: Bool = false
    public private(set) var startOrigin: CGPoint = .zero
    private var startMouse: CGPoint = .zero
    private var currentOrigin: CGPoint = .zero

    public init(thresholdPt: Double = 5.0) {
        self.thresholdPt = max(1.0, thresholdPt)
    }

    public mutating func begin(mouseLocation: CGPoint, petOrigin: CGPoint) {
        isTracking = true
        hasExceededThreshold = false
        startMouse = mouseLocation
        startOrigin = petOrigin
        currentOrigin = petOrigin
    }

    @discardableResult
    public mutating func move(mouseLocation: CGPoint) -> DragUpdate {
        guard isTracking else {
            return DragUpdate(isDragging: false, origin: currentOrigin, distanceMoved: 0.0)
        }
        let dx = Double(mouseLocation.x - startMouse.x)
        let dy = Double(mouseLocation.y - startMouse.y)
        let dist = hypot(dx, dy)
        if !hasExceededThreshold && dist >= thresholdPt {
            hasExceededThreshold = true
        }
        if hasExceededThreshold {
            currentOrigin = CGPoint(
                x: startOrigin.x + CGFloat(dx),
                y: startOrigin.y + CGFloat(dy)
            )
        }
        return DragUpdate(isDragging: hasExceededThreshold, origin: currentOrigin, distanceMoved: dist)
    }

    public mutating func end(mouseLocation: CGPoint) -> DragOutcome {
        guard isTracking else { return .none }
        let update = move(mouseLocation: mouseLocation)
        isTracking = false
        let wasDragging = update.isDragging
        hasExceededThreshold = false
        if wasDragging {
            return .dropped(origin: update.origin)
        }
        return .click
    }

    @discardableResult
    public mutating func cancel() -> Bool {
        let wasDragging = hasExceededThreshold
        isTracking = false
        hasExceededThreshold = false
        return wasDragging
    }
}

// MARK: - Click Cooldown & Debounce Gate

/// Protects local TTS queues against rapid repeated clicks while keeping visual reactions responsive.
public final class ClickCooldownGate: @unchecked Sendable {
    public var perBotCooldownSec: Double
    public var globalDebounceSec: Double

    private var lastSpeechByBot: [String: Double] = [:]
    private var lastGlobalSpeechAt: Double = -.greatestFiniteMagnitude
    private var lastVisualByBot: [String: Double] = [:]

    public init(perBotCooldownSec: Double = 3.5, globalDebounceSec: Double = 0.6) {
        self.perBotCooldownSec = StageConfig.clampClickCooldown(perBotCooldownSec)
        self.globalDebounceSec = max(0.0, globalDebounceSec)
    }

    public func allowVisualReaction(botId: String, now: Double, minIntervalSec: Double = 0.35) -> Bool {
        if let last = lastVisualByBot[botId], (now - last) < minIntervalSec {
            return false
        }
        lastVisualByBot[botId] = now
        return true
    }

    public func isSpeechCoolingDown(botId: String, now: Double) -> Bool {
        if (now - lastGlobalSpeechAt) < globalDebounceSec {
            return true
        }
        if let last = lastSpeechByBot[botId], (now - last) < perBotCooldownSec {
            return true
        }
        return false
    }

    public func allowSpeech(botId: String, now: Double) -> Bool {
        if isSpeechCoolingDown(botId: botId, now: now) {
            return false
        }
        lastSpeechByBot[botId] = now
        lastGlobalSpeechAt = now
        return true
    }

    public func reset() {
        lastSpeechByBot.removeAll()
        lastVisualByBot.removeAll()
        lastGlobalSpeechAt = -.greatestFiniteMagnitude
    }
}

// MARK: - Generic Neutral Click Phrase Bank

/// Selects concise, natural, non-repetitive click phrases.
/// Source code contains only short neutral fallbacks; users may customize per-bot phrases in local `config.json`.
public final class ClickPhraseBank: @unchecked Sendable {
    public static let defaultZhPhrases: [String] = [
        "在呢。",
        "怎么啦？",
        "嗯，我在。",
        "有事叫我。",
        "听着呢。",
        "随时待命。",
        "戳我干嘛呀？",
        "要帮忙吗？",
        "我在这儿看着呢。",
        "嗯哼？"
    ]

    public static let defaultEnPhrases: [String] = [
        "Here.",
        "Need a hand?",
        "I'm here.",
        "What's up?",
        "Listening.",
        "Standing by.",
        "Hey there!",
        "Ready when you are.",
        "Keeping watch.",
        "All ears."
    ]

    private var lastIndexByBot: [String: Int] = [:]

    public init() {}

    public func nextPhrase(for botId: String, config: StageConfig) -> String {
        let pool: [String]
        if let botSpecific = config.botClickPhrases[botId], !botSpecific.isEmpty {
            pool = botSpecific
        } else if let customDefault = config.clickPhrases, !customDefault.isEmpty {
            pool = customDefault
        } else {
            pool = (config.language == .zh) ? Self.defaultZhPhrases : Self.defaultEnPhrases
        }

        guard pool.count > 1 else {
            return pool.first ?? (config.language == .zh ? "在呢。" : "Here.")
        }

        let nextIdx: Int
        if let prev = lastIndexByBot[botId] {
            nextIdx = (prev + 1) % pool.count
        } else {
            nextIdx = Int(StableHash.fnv1a64(botId) % UInt64(pool.count))
        }
        lastIndexByBot[botId] = nextIdx
        return pool[nextIdx]
    }
}

// MARK: - Concise Right-Click Context Menu Model

public enum PetContextMenuAction: Equatable, Sendable {
    case freeRoam(botId: String)
    case unpeek(botId: String)
    case hideBot(botId: String)
    case resetPositions
    case closeStage
}

public enum PetContextMenuItem: Equatable, Sendable {
    case action(title: String, action: PetContextMenuAction)
    case separator
}

public enum PetContextMenuModel {
    /// Builds the minimal, natural-wording context menu for a pet.
    public static func buildItems(
        botId: String,
        isAnchored: Bool,
        language: StageLanguage,
        isPeeked: Bool = false
    ) -> [PetContextMenuItem] {
        var items: [PetContextMenuItem] = []
        if isPeeked {
            items.append(.action(
                title: language == .zh ? "取消贴边" : "Unpeek",
                action: .unpeek(botId: botId)
            ))
        }
        if isAnchored {
            items.append(.action(
                title: language == .zh ? "自由走动" : "Free Roam",
                action: .freeRoam(botId: botId)
            ))
        }
        items.append(.action(
            title: language == .zh ? "隐藏这只" : "Hide",
            action: .hideBot(botId: botId)
        ))
        items.append(.action(
            title: language == .zh ? "重置位置" : "Reset Positions",
            action: .resetPositions
        ))
        items.append(.separator)
        items.append(.action(
            title: language == .zh ? "关闭" : "Close",
            action: .closeStage
        ))
        return items
    }
}

// MARK: - Option-Key Temporary Click-Through Gate

/// Latching state machine for temporary `⌥ Option` click-through.
/// Holds `true` once entered while Option alone stays pressed so hovering near panel edges does not flicker.
public enum OptionPassthroughGate {
    public static func nextState(
        yielding: Bool,
        over: Bool,
        optionOnly: Bool,
        dragging: Bool
    ) -> Bool {
        if dragging || !optionOnly {
            return false
        }
        return yielding || over
    }
}

// MARK: - Screen & Anchor Geometry Helpers

public enum PetGeometry {
    /// Computes the horizontal roam interval `[lo, hi]` around a dropped anchor, clamped to `boundingFrame`.
    public static func anchoredHorizontalRange(
        anchorX: Double,
        roamRadius: Double,
        spriteWidth: Double,
        visibleFrame: CGRect
    ) -> (lo: Double, hi: Double) {
        let halfW = spriteWidth * 0.5
        let screenLo = Double(visibleFrame.minX) + halfW + 4.0
        let screenHi = max(screenLo, Double(visibleFrame.maxX) - halfW - 4.0)
        let clampedAnchor = min(max(anchorX, screenLo), screenHi)
        let lo = max(screenLo, clampedAnchor - roamRadius)
        let hi = min(screenHi, clampedAnchor + roamRadius)
        return (lo, max(lo, hi))
    }

    /// Clamps a pet anchor `(centerX, bottomY)` so the full sprite remains visible inside the best matching screen frame.
    public static func clampAnchor(
        centerX: Double,
        bottomY: Double,
        spriteWidth: Double,
        spriteHeight: Double,
        screenFrames: [CGRect]
    ) -> (x: Double, y: Double) {
        guard !screenFrames.isEmpty else {
            return (centerX.rounded(), bottomY.rounded())
        }
        let targetFrame = bestScreenFrame(for: CGPoint(x: centerX, y: bottomY), frames: screenFrames)
        let halfW = spriteWidth * 0.5
        let minX = Double(targetFrame.minX) + halfW + 4.0
        let maxX = max(minX, Double(targetFrame.maxX) - halfW - 4.0)
        let minY = Double(targetFrame.minY) + 4.0
        let maxY = max(minY, Double(targetFrame.maxY) - spriteHeight - 4.0)
        return (
            x: min(max(centerX, minX), maxX).rounded(),
            y: min(max(bottomY, minY), maxY).rounded()
        )
    }

    /// Clamps a pet anchor inside Orca's window frame when attached to Orca (so half a pet never hangs off-edge).
    public static func clampInsideRect(
        centerX: Double,
        bottomY: Double,
        spriteWidth: Double,
        spriteHeight: Double,
        rect: CGRect
    ) -> (x: Double, y: Double) {
        let halfW = spriteWidth * 0.5
        let minX = Double(rect.minX) + halfW + 4.0
        let maxX = max(minX, Double(rect.maxX) - halfW - 4.0)
        let minY = Double(rect.minY) + 4.0
        let maxY = max(minY, Double(rect.maxY) - spriteHeight - 4.0)
        return (
            x: min(max(centerX, minX), maxX).rounded(),
            y: min(max(bottomY, minY), maxY).rounded()
        )
    }

    /// Computes the default baseline Y (AppKit bottom-left) for `above-composer` pets,
    /// staying above Orca's bottom chat input area by `bottomSafeInset`.
    public static func defaultFreeRoamBaselineY(
        orcaAppKitFrame: CGRect,
        spriteHeight: Double,
        bottomSafeInset: Double
    ) -> Double {
        let maxSafe = max(4.0, Double(orcaAppKitFrame.height) - spriteHeight - 28.0)
        let effectiveInset = min(StageConfig.clampBottomSafeInset(bottomSafeInset), maxSafe)
        return (Double(orcaAppKitFrame.minY) + effectiveInset).rounded()
    }

    public static func bestScreenFrame(for point: CGPoint, frames: [CGRect]) -> CGRect {
        if let containing = frames.first(where: { $0.contains(point) }) {
            return containing
        }
        var best = frames[0]
        var bestDist = Double.greatestFiniteMagnitude
        for frame in frames {
            let cx = min(max(point.x, frame.minX), frame.maxX)
            let cy = min(max(point.y, frame.minY), frame.maxY)
            let d = hypot(Double(point.x - cx), Double(point.y - cy))
            if d < bestDist {
                bestDist = d
                best = frame
            }
        }
        return best
    }
}
