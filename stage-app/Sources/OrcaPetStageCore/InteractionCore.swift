import CoreGraphics
import Darwin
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
                title: language == .zh ? "恢复默认位置" : "Reset Position",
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

// MARK: - v0.5.0 Unified Menu Bar & Context Menu Model

public struct MenuKeyShortcut: Equatable, Sendable {
    public let key: String
    public let command: Bool

    public init(key: String, command: Bool = false) {
        self.key = key
        self.command = command
    }

    public static let settings = MenuKeyShortcut(key: ",", command: true)
    public static let quit = MenuKeyShortcut(key: "q", command: true)
}

/// Selectable skin descriptor provided by `PetResolver` (kept decoupled from `PetAssetLoader`).
/// Never infer model names from tool names; use only the resolved pack/skin display title.
public struct MenuSkinChoice: Equatable, Sendable {
    public let id: String?
    public let title: String
    public let isSelected: Bool
    public let isPreinstalled: Bool
    public let isProcedural: Bool

    public init(
        id: String?,
        title: String,
        isSelected: Bool = false,
        isPreinstalled: Bool = false,
        isProcedural: Bool = false
    ) {
        self.id = id
        self.title = title
        self.isSelected = isSelected
        self.isPreinstalled = isPreinstalled
        self.isProcedural = isProcedural
    }
}

public struct MenuBuildOptions: Equatable, Sendable {
    public static let `default` = MenuBuildOptions()

    public var maxSessionsPerSubmenu: Int
    public var pauseDurationSec: Double
    public var skinsByTarget: [PetTarget: [MenuSkinChoice]]
    /// Optional pin state for individual split Orca bots (since `NamedBotSnapshot` omits `pinnedAlwaysVisible`).
    public var pinnedOrcaBots: Set<String>?
    /// Optional override list of detected-but-unconnected tools (defaults to scanning `snapshot.harnesses`).
    public var detectedUnconnectedHarnesses: [HarnessID]?
    /// Optional wall-clock milliseconds used to render remaining pause minutes deterministically.
    public var nowMs: Int64?

    public init(
        maxSessionsPerSubmenu: Int = SessionAggregationPolicy.menuBarMaxVisibleSessions,
        pauseDurationSec: Double = UnifiedMenuModel.defaultPauseDurationSec,
        skinsByTarget: [PetTarget: [MenuSkinChoice]] = [:],
        pinnedOrcaBots: Set<String>? = nil,
        detectedUnconnectedHarnesses: [HarnessID]? = nil,
        nowMs: Int64? = nil
    ) {
        self.maxSessionsPerSubmenu = maxSessionsPerSubmenu
        self.pauseDurationSec = pauseDurationSec
        self.skinsByTarget = skinsByTarget
        self.pinnedOrcaBots = pinnedOrcaBots
        self.detectedUnconnectedHarnesses = detectedUnconnectedHarnesses
        self.nowMs = nowMs
    }
}

public enum UnifiedMenuPresentation: Equatable, Sendable {
    case statusBar
    case contextMenu(target: PetTarget)
}

public indirect enum UnifiedMenuEntry: Equatable, Sendable {
    case header(
        id: String,
        title: String,
        subtitle: String? = nil,
        urgency: UrgencyLevel? = nil,
        isEnabled: Bool = false
    )
    case action(
        id: String,
        title: String,
        action: StageAction,
        shortcut: MenuKeyShortcut? = nil,
        isEnabled: Bool = true,
        isChecked: Bool = false,
        urgency: UrgencyLevel? = nil,
        accessibilityDescription: String? = nil
    )
    case submenu(
        id: String,
        title: String,
        urgency: UrgencyLevel? = nil,
        badgeText: String? = nil,
        accessibilityDescription: String? = nil,
        items: [UnifiedMenuEntry]
    )
    case separator
}

public enum StatusMenuIconState: String, Equatable, Sendable {
    case normal
    case asking
    case paused
}

public struct StatusItemSummary: Equatable, Sendable {
    public let iconState: StatusMenuIconState
    public let isAsking: Bool
    public let isPaused: Bool
    public let askingSessionCount: Int
    public let totalActiveSessions: Int
    public let connectedCount: Int
    public let askingHarnesses: [String]
    public let accessibilityLabel: String
    public let accessibilityValue: String
    public let toolTip: String
    public let badgeText: String?

    public init(
        iconState: StatusMenuIconState,
        isAsking: Bool,
        isPaused: Bool,
        askingSessionCount: Int,
        totalActiveSessions: Int,
        connectedCount: Int,
        askingHarnesses: [String],
        accessibilityLabel: String,
        accessibilityValue: String,
        toolTip: String,
        badgeText: String?
    ) {
        self.iconState = iconState
        self.isAsking = isAsking
        self.isPaused = isPaused
        self.askingSessionCount = askingSessionCount
        self.totalActiveSessions = totalActiveSessions
        self.connectedCount = connectedCount
        self.askingHarnesses = askingHarnesses
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.toolTip = toolTip
        self.badgeText = badgeText
    }
}

/// Shared pure-Core menu model powering both the `NSStatusItem` menu bar menu and pet right-click context menus.
/// Never writes configuration, never launches or guesses host apps, and never infers model names from tool names.
public enum UnifiedMenuModel {
    public static let defaultPauseDurationSec: Double = 3600.0
    public static let proceduralPackId: String = "__procedural__"
    private static let orcaBundleID: String = "com.stablyai.orca"
    private static let maxSanitizedNameLength: Int = 48

    // MARK: - Status Item Summary & Accessibility

    public static func buildStatusItemSummary(
        snapshot: Snapshot,
        nowMs: Int64? = nil
    ) -> StatusItemSummary {
        let lang = snapshot.language
        let isPaused = (snapshot.runtimeState != .running)
        let askingHarnessesOrdered = sortedHarnesses(in: snapshot.harnesses)
            .filter { $0.urgency == .asking }
        let isAsking = snapshot.hasAnyAsking || !askingHarnessesOrdered.isEmpty
        let askingNames = askingHarnessesOrdered.map { sanitizeTitle($0.displayName, fallback: $0.harness.displayName) }

        var rawAskingSessions = 0
        for h in snapshot.harnesses {
            if h.harness.isOrca && !h.namedBots.isEmpty {
                let direct = h.sessions.filter { $0.urgency == .asking }
                let botSessions = h.namedBots.flatMap(\.sessions).filter { $0.urgency == .asking }
                var seen = Set<String>()
                for s in direct + botSessions {
                    if seen.insert(s.key.canonicalKey).inserted {
                        rawAskingSessions += 1
                    }
                }
            } else {
                rawAskingSessions += h.sessions.filter { $0.urgency == .asking }.count
            }
        }
        let askingCount = isAsking ? max(1, rawAskingSessions) : 0

        let iconState: StatusMenuIconState
        if isPaused {
            iconState = .paused
        } else if isAsking {
            iconState = .asking
        } else {
            iconState = .normal
        }

        let appName = "Stage"
        let pauseDetail = pauseRemainingLabel(pausedUntilMs: snapshot.pausedUntilMs, nowMs: nowMs, language: lang)

        let accessibilityLabel: String
        let accessibilityValue: String
        let toolTip: String

        if isPaused {
            let stateWord = snapshot.runtimeState == .disabled
                ? (lang == .zh ? "已停用" : "Disabled")
                : (lang == .zh ? "已暂停" : "Paused")
            let suffix = pauseDetail.map { "（\($0)）" } ?? ""
            let suffixEn = pauseDetail.map { " (\($0))" } ?? ""
            if isAsking {
                if lang == .zh {
                    accessibilityLabel = "\(appName)：\(stateWord)\(suffix)，有 \(askingCount) 个会话等你确认"
                    accessibilityValue = "\(stateWord) · \(askingCount) 个等你确认"
                    toolTip = "\(appName) — \(stateWord)\(suffix) · \(askingCount) 个等你确认"
                } else {
                    accessibilityLabel = "\(appName): \(stateWord)\(suffixEn), \(askingCount) session\(askingCount == 1 ? "" : "s") waiting for you"
                    accessibilityValue = "\(stateWord) · \(askingCount) waiting"
                    toolTip = "\(appName) — \(stateWord)\(suffixEn) · \(askingCount) waiting"
                }
            } else {
                if lang == .zh {
                    accessibilityLabel = "\(appName)：\(stateWord)\(suffix)"
                    accessibilityValue = stateWord
                    toolTip = "\(appName) — \(stateWord)\(suffix)"
                } else {
                    accessibilityLabel = "\(appName): \(stateWord)\(suffixEn)"
                    accessibilityValue = stateWord
                    toolTip = "\(appName) — \(stateWord)\(suffixEn)"
                }
            }
        } else if isAsking {
            let namesText = askingNames.isEmpty ? "" : (lang == .zh ? "（\(askingNames.joined(separator: "、"))）" : " (\(askingNames.joined(separator: ", ")))")
            if lang == .zh {
                accessibilityLabel = "\(appName)：有 \(askingCount) 个会话等你确认\(namesText)"
                accessibilityValue = "需要处理 · \(askingCount) 个会话等你确认"
                toolTip = "\(appName) — ⚠ \(askingCount) 个会话等你确认\(namesText)"
            } else {
                accessibilityLabel = "\(appName): \(askingCount) session\(askingCount == 1 ? "" : "s") waiting for your input\(namesText)"
                accessibilityValue = "Attention needed · \(askingCount) waiting"
                toolTip = "\(appName) — ! \(askingCount) waiting for your input\(namesText)"
            }
        } else if snapshot.totalActiveSessions > 0 {
            let count = snapshot.totalActiveSessions
            if lang == .zh {
                accessibilityLabel = "\(appName)：运行中，\(count) 个活跃会话"
                accessibilityValue = "\(count) 个活跃会话"
                toolTip = "\(appName) — \(count) 个活跃会话"
            } else {
                accessibilityLabel = "\(appName): running, \(count) active session\(count == 1 ? "" : "s")"
                accessibilityValue = "\(count) active session\(count == 1 ? "" : "s")"
                toolTip = "\(appName) — \(count) active session\(count == 1 ? "" : "s")"
            }
        } else {
            let connected = snapshot.connectedHarnessCount
            if lang == .zh {
                accessibilityLabel = connected > 0 ? "\(appName)：空闲，已连接 \(connected) 个工具" : "\(appName)：尚未接入工具"
                accessibilityValue = connected > 0 ? "空闲" : "未接入"
                toolTip = connected > 0 ? "\(appName) — 空闲" : "\(appName) — 点击接入工具"
            } else {
                accessibilityLabel = connected > 0 ? "\(appName): idle, \(connected) connected" : "\(appName): no tools connected"
                accessibilityValue = connected > 0 ? "Idle" : "Not connected"
                toolTip = connected > 0 ? "\(appName) — Idle" : "\(appName) — Connect a tool"
            }
        }

        return StatusItemSummary(
            iconState: iconState,
            isAsking: isAsking,
            isPaused: isPaused,
            askingSessionCount: askingCount,
            totalActiveSessions: snapshot.totalActiveSessions,
            connectedCount: snapshot.connectedHarnessCount,
            askingHarnesses: askingNames,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            toolTip: toolTip,
            badgeText: (iconState == .asking) ? "!" : nil
        )
    }

    // MARK: - Unified Menu Entry Point

    public static func buildMenu(
        snapshot: Snapshot,
        presentation: UnifiedMenuPresentation,
        options: MenuBuildOptions = .default
    ) -> [UnifiedMenuEntry] {
        switch presentation {
        case .statusBar:
            return buildStatusBarMenu(snapshot: snapshot, options: options)
        case .contextMenu(let target):
            return buildContextMenu(snapshot: snapshot, target: target, options: options)
        }
    }

    // MARK: - Global Status Bar Menu

    private static func buildStatusBarMenu(
        snapshot: Snapshot,
        options: MenuBuildOptions
    ) -> [UnifiedMenuEntry] {
        let lang = snapshot.language
        let activeOrcaIds = WindowTrackerCore.activeOrcaSessionIds(in: snapshot)
        var entries: [UnifiedMenuEntry] = []

        if snapshot.runtimeState != .running {
            let stateWord = snapshot.runtimeState == .disabled
                ? (lang == .zh ? "已停用" : "Disabled")
                : (lang == .zh ? "已暂停" : "Paused")
            let detail = pauseRemainingLabel(pausedUntilMs: snapshot.pausedUntilMs, nowMs: options.nowMs, language: lang)
            entries.append(.header(
                id: "runtime-paused",
                title: stateWord,
                subtitle: detail,
                urgency: snapshot.hasAnyAsking ? .asking : nil,
                isEnabled: false
            ))
            entries.append(.separator)
        }

        let listedHarnesses = sortedHarnesses(in: snapshot.harnesses)
            .filter { shouldAppearInPrimaryList($0) }

        if listedHarnesses.isEmpty {
            entries.append(.header(
                id: "empty-harnesses",
                title: lang == .zh ? "暂无已接入工具" : "No connected tools yet",
                subtitle: nil,
                urgency: nil,
                isEnabled: false
            ))
        } else {
            for harness in listedHarnesses {
                let title = harnessRowTitle(harness: harness, language: lang)
                let badge = harnessBadgeText(harness: harness)
                let access = harnessAccessibilityDescription(harness: harness, language: lang)
                let children = buildHarnessSubmenuEntries(
                    harness: harness,
                    snapshot: snapshot,
                    activeOrcaIds: activeOrcaIds,
                    options: options,
                    includeTopHeader: true
                )
                entries.append(.submenu(
                    id: "harness:\(harness.harness.rawValue)",
                    title: title,
                    urgency: harness.urgency,
                    badgeText: badge,
                    accessibilityDescription: access,
                    items: children
                ))
            }
        }

        let unconnected = detectedUnconnectedHarnesses(
            in: snapshot,
            override: options.detectedUnconnectedHarnesses
        )
        if !unconnected.isEmpty {
            entries.append(.separator)
            for harnessId in unconnected {
                let label = lang == .zh
                    ? "＋ 接入 \(harnessId.displayName)…"
                    : "+ Connect \(harnessId.displayName)…"
                entries.append(.action(
                    id: "connect:\(harnessId.rawValue)",
                    title: label,
                    action: .connectHarness(harness: harnessId),
                    accessibilityDescription: label
                ))
            }
        }

        entries.append(.separator)
        entries.append(contentsOf: buildGlobalFooterEntries(
            snapshot: snapshot,
            focusHarness: nil,
            options: options
        ))
        return entries
    }

    // MARK: - Pet Right-Click Context Menu (Reuses Same Target Builder & Footer)

    private static func buildContextMenu(
        snapshot: Snapshot,
        target: PetTarget,
        options: MenuBuildOptions
    ) -> [UnifiedMenuEntry] {
        let lang = snapshot.language
        let activeOrcaIds = WindowTrackerCore.activeOrcaSessionIds(in: snapshot)
        var entries: [UnifiedMenuEntry] = []
        let focusHarness: HarnessID?

        switch target {
        case .harness(let harnessId):
            focusHarness = harnessId.isIsolatedExternal ? nil : harnessId
            if let harness = snapshot.harnesses.first(where: { $0.harness == harnessId }) {
                entries.append(contentsOf: buildHarnessSubmenuEntries(
                    harness: harness,
                    snapshot: snapshot,
                    activeOrcaIds: activeOrcaIds,
                    options: options,
                    includeTopHeader: true
                ))
            } else {
                entries.append(.header(
                    id: "missing:\(harnessId.rawValue)",
                    title: harnessId.displayName,
                    subtitle: lang == .zh ? "未接入" : "Not connected",
                    urgency: .idle,
                    isEnabled: false
                ))
                if harnessId.integrationKey != nil {
                    entries.append(.action(
                        id: "connect:\(harnessId.rawValue)",
                        title: lang == .zh ? "接入…" : "Connect…",
                        action: .connectHarness(harness: harnessId)
                    ))
                }
            }

        case .orcaBot(let rawBotId):
            focusHarness = .orca
            let normalizedId = BotIdNormalizer.normalize(rawBotId) ?? rawBotId.lowercased()
            if let orca = snapshot.harnesses.first(where: { $0.harness.isOrca }),
               let bot = orca.namedBots.first(where: {
                   (BotIdNormalizer.normalize($0.botId) ?? $0.botId.lowercased()) == normalizedId
               }) {
                entries.append(contentsOf: buildNamedBotSubmenuEntries(
                    bot: bot,
                    orcaHarness: orca,
                    snapshot: snapshot,
                    activeOrcaIds: activeOrcaIds,
                    options: options,
                    includeTopHeader: true
                ))
            } else if normalizedId == BotRegistry.onboardingGuideProfileId {
                entries.append(.header(
                    id: "guide-header",
                    title: lang == .zh ? "桌宠向导" : "Pet Guide",
                    subtitle: BotRegistry.onboardingGuideMessage(language: lang),
                    urgency: nil,
                    isEnabled: false
                ))
            } else {
                let fallbackTitle = sanitizeTitle(
                    BotIdNormalizer.defaultDisplayName(for: normalizedId),
                    fallback: normalizedId
                )
                entries.append(.header(
                    id: "missing-bot:\(normalizedId)",
                    title: fallbackTitle,
                    subtitle: lang == .zh ? "空闲" : "Idle",
                    urgency: .idle,
                    isEnabled: false
                ))
                entries.append(.action(
                    id: "show:\(target.identifier)",
                    title: lang == .zh ? "显示这只" : "Show",
                    action: .setHidden(target: target, hidden: false)
                ))
            }
        }

        entries.append(.separator)
        entries.append(contentsOf: buildGlobalFooterEntries(
            snapshot: snapshot,
            focusHarness: focusHarness,
            options: options
        ))
        return entries
    }

    // MARK: - Shared Global Footer (Zero One-Way Doors)

    private static func buildGlobalFooterEntries(
        snapshot: Snapshot,
        focusHarness: HarnessID?,
        options: MenuBuildOptions
    ) -> [UnifiedMenuEntry] {
        let lang = snapshot.language
        var items: [UnifiedMenuEntry] = []

        if snapshot.runtimeState != .running {
            let remaining = pauseRemainingLabel(
                pausedUntilMs: snapshot.pausedUntilMs,
                nowMs: options.nowMs,
                language: lang
            )
            let title: String
            if let remaining {
                title = lang == .zh ? "恢复宠物（剩余 \(remaining)）" : "Resume Pets (\(remaining) left)"
            } else {
                title = lang == .zh ? "恢复宠物" : "Resume Pets"
            }
            items.append(.action(
                id: "global:resume",
                title: title,
                action: .resume,
                isEnabled: true
            ))
        } else {
            let duration = options.pauseDurationSec > 0 ? options.pauseDurationSec : defaultPauseDurationSec
            items.append(.action(
                id: "global:pause",
                title: lang == .zh ? "暂停宠物 1 小时" : "Pause for 1 Hour",
                action: .pause(durationSec: duration),
                isEnabled: true
            ))
        }

        let hiddenCount = countHiddenPets(in: snapshot)
        let recallTitle: String
        if hiddenCount > 0 {
            recallTitle = lang == .zh
                ? "叫回全部宠物（含 \(hiddenCount) 只隐藏）"
                : "Recall All Pets (\(hiddenCount) hidden)"
        } else {
            recallTitle = lang == .zh ? "叫回全部宠物" : "Recall All Pets"
        }
        items.append(.action(
            id: "global:recall-all",
            title: recallTitle,
            action: .recallAllPets,
            isEnabled: true
        ))

        // Settings remains enabled even when paused or disabled so users can always configure or recover.
        items.append(.action(
            id: "global:settings",
            title: lang == .zh ? "设置…" : "Settings…",
            action: .openSettings(tab: .pets, focusHarness: focusHarness),
            shortcut: .settings,
            isEnabled: true
        ))

        items.append(.separator)
        items.append(.action(
            id: "global:quit",
            title: lang == .zh ? "退出" : "Quit",
            action: .quit,
            shortcut: .quit,
            isEnabled: true
        ))
        return items
    }

    // MARK: - Shared Target Submenu Builders

    private static func buildHarnessSubmenuEntries(
        harness: HarnessSnapshot,
        snapshot: Snapshot,
        activeOrcaIds: Set<String>,
        options: MenuBuildOptions,
        includeTopHeader: Bool
    ) -> [UnifiedMenuEntry] {
        let lang = snapshot.language
        let target = PetTarget.harness(harness.harness)
        let safeDisplayName = sanitizeTitle(harness.displayName, fallback: harness.harness.displayName)
        var items: [UnifiedMenuEntry] = []

        if includeTopHeader {
            let statusLine = statusAndCountText(
                urgency: harness.urgency,
                activity: harness.activity,
                activeSessionCount: harness.activeSessionCount,
                connection: harness.connection,
                hidden: harness.hidden,
                winningBasename: nil,
                language: lang
            )
            items.append(.header(
                id: "header:\(target.identifier)",
                title: safeDisplayName,
                subtitle: statusLine,
                urgency: harness.urgency,
                isEnabled: false
            ))
            items.append(.separator)
        }

        let parentOrcaBinding = harness.harness.isOrca ? verifiedOrcaParentBinding(harness.hostBinding) : nil
        let sessionEntries = buildSessionEntries(
            sessions: harness.sessions,
            activeSessionCount: harness.activeSessionCount,
            focusHarness: harness.harness.isIsolatedExternal ? nil : harness.harness,
            parentOrcaBinding: parentOrcaBinding,
            activeOrcaIds: activeOrcaIds,
            maxVisible: clampedMaxSessions(options.maxSessionsPerSubmenu),
            idPrefix: target.identifier,
            language: lang
        )
        if !sessionEntries.isEmpty {
            items.append(contentsOf: sessionEntries)
            items.append(.separator)
        }

        // Orca-specific multi-bot expansion stays strictly inside Orca's own submenu.
        if harness.harness.isOrca && snapshot.orcaSplitNamedBots && !harness.namedBots.isEmpty {
            let sortedBots = sortedNamedBots(in: harness.namedBots)
            for bot in sortedBots {
                let botTitle = namedBotRowTitle(bot: bot, language: lang)
                let botChildren = buildNamedBotSubmenuEntries(
                    bot: bot,
                    orcaHarness: harness,
                    snapshot: snapshot,
                    activeOrcaIds: activeOrcaIds,
                    options: options,
                    includeTopHeader: true
                )
                items.append(.submenu(
                    id: "orca-bot:\(bot.botId)",
                    title: botTitle,
                    urgency: bot.urgency,
                    badgeText: bot.badgeCount >= 2 ? "×\(bot.badgeCount)" : nil,
                    accessibilityDescription: botTitle,
                    items: botChildren
                ))
            }
            items.append(.separator)
        }

        // Skin switcher (Auto displays actual resolved skin name; never guesses models from tool names).
        items.append(buildSkinSubmenu(
            target: target,
            selectedPackId: harness.selectedPetPackId,
            assignedPetName: harness.assignedPetName,
            choices: options.skinsByTarget[target] ?? [],
            language: lang
        ))

        if harness.peekEdge != .none {
            items.append(.action(
                id: "unpeek:\(target.identifier)",
                title: lang == .zh ? "取消贴边" : "Unpeek",
                action: .unpeek(target: target)
            ))
        }
        if harness.anchored {
            items.append(.action(
                id: "free-roam:\(target.identifier)",
                title: lang == .zh ? "恢复默认位置" : "Reset Position",
                action: .freeRoam(target: target)
            ))
        }

        // Pin / unpin (always visible).
        items.append(.action(
            id: "pin:\(target.identifier)",
            title: harness.pinnedAlwaysVisible
                ? (lang == .zh ? "取消常驻桌面" : "Stop Staying Always")
                : (lang == .zh ? "空闲时常驻桌面" : "Always Stay on Desktop"),
            action: .setPinnedAlwaysVisible(target: target, pinned: !harness.pinnedAlwaysVisible),
            isChecked: harness.pinnedAlwaysVisible
        ))

        // Hide / Show reversible pair.
        items.append(.action(
            id: "hide:\(target.identifier)",
            title: harness.hidden
                ? (lang == .zh ? "显示这只" : "Show")
                : (lang == .zh ? "隐藏这只" : "Hide"),
            action: .setHidden(target: target, hidden: !harness.hidden)
        ))

        // Jump to App — uses winning session binding only, never falls back to Orca.
        let winningBinding = resolveWinningHostBinding(
            for: harness,
            activeOrcaIds: activeOrcaIds
        )
        items.append(buildJumpToAppEntry(
            target: target,
            binding: winningBinding,
            language: lang
        ))

        if harness.harness.isOrca && !harness.namedBots.isEmpty {
            let nextSplit = !snapshot.orcaSplitNamedBots
            items.append(.action(
                id: "orca:toggle-split",
                title: nextSplit
                    ? (lang == .zh ? "分开显示 Orca Bot" : "Split Orca Bots")
                    : (lang == .zh ? "合并显示 Orca Bot" : "Merge Orca Bots"),
                action: .setOrcaSplitNamedBots(split: nextSplit)
            ))
        }

        // Connect / Disconnect strictly for the seven hook-managed tools (`integrationKey != nil`).
        if harness.harness.integrationKey != nil {
            items.append(.separator)
            if hasManageableConnection(harness.connection) {
                items.append(.action(
                    id: "disconnect:\(harness.harness.rawValue)",
                    title: lang == .zh ? "断开接入…" : "Disconnect…",
                    action: .disconnectHarness(harness: harness.harness)
                ))
            } else {
                items.append(.action(
                    id: "connect:\(harness.harness.rawValue)",
                    title: lang == .zh ? "接入…" : "Connect…",
                    action: .connectHarness(harness: harness.harness)
                ))
            }
        }

        return items
    }

    private static func buildNamedBotSubmenuEntries(
        bot: NamedBotSnapshot,
        orcaHarness: HarnessSnapshot,
        snapshot: Snapshot,
        activeOrcaIds: Set<String>,
        options: MenuBuildOptions,
        includeTopHeader: Bool
    ) -> [UnifiedMenuEntry] {
        let lang = snapshot.language
        let target = PetTarget.orcaBot(botId: bot.botId)
        let safeDisplayName = sanitizeTitle(bot.displayName, fallback: bot.botId)
        var items: [UnifiedMenuEntry] = []

        if includeTopHeader {
            let activeCount = max(bot.sessions.filter { $0.urgency.isActive }.count, bot.badgeCount)
            let statusLine = statusAndCountText(
                urgency: bot.urgency,
                activity: bot.activity,
                activeSessionCount: activeCount,
                connection: orcaHarness.connection,
                hidden: bot.hidden,
                winningBasename: nil,
                language: lang
            )
            items.append(.header(
                id: "header:\(target.identifier)",
                title: safeDisplayName,
                subtitle: statusLine,
                urgency: bot.urgency,
                isEnabled: false
            ))
            items.append(.separator)
        }

        let parentOrcaBinding = verifiedOrcaParentBinding(orcaHarness.hostBinding)
        let activeCount = max(bot.sessions.filter { $0.urgency.isActive }.count, bot.badgeCount)
        let sessionEntries = buildSessionEntries(
            sessions: bot.sessions,
            activeSessionCount: activeCount,
            focusHarness: .orca,
            parentOrcaBinding: parentOrcaBinding,
            activeOrcaIds: activeOrcaIds,
            maxVisible: clampedMaxSessions(options.maxSessionsPerSubmenu),
            idPrefix: target.identifier,
            language: lang
        )
        if !sessionEntries.isEmpty {
            items.append(contentsOf: sessionEntries)
            items.append(.separator)
        }

        items.append(buildSkinSubmenu(
            target: target,
            selectedPackId: nil,
            assignedPetName: bot.assignedPetName,
            choices: options.skinsByTarget[target] ?? [],
            language: lang
        ))

        if bot.peekEdge != .none {
            items.append(.action(
                id: "unpeek:\(target.identifier)",
                title: lang == .zh ? "取消贴边" : "Unpeek",
                action: .unpeek(target: target)
            ))
        }
        if bot.anchored {
            items.append(.action(
                id: "free-roam:\(target.identifier)",
                title: lang == .zh ? "恢复默认位置" : "Reset Position",
                action: .freeRoam(target: target)
            ))
        }

        if let pinnedSet = options.pinnedOrcaBots {
            let isPinned = pinnedSet.contains(bot.botId) || pinnedSet.contains(target.identifier)
            items.append(.action(
                id: "pin:\(target.identifier)",
                title: isPinned
                    ? (lang == .zh ? "取消常驻桌面" : "Stop Staying Always")
                    : (lang == .zh ? "空闲时常驻桌面" : "Always Stay on Desktop"),
                action: .setPinnedAlwaysVisible(target: target, pinned: !isPinned),
                isChecked: isPinned
            ))
        }

        items.append(.action(
            id: "hide:\(target.identifier)",
            title: bot.hidden
                ? (lang == .zh ? "显示这只" : "Show")
                : (lang == .zh ? "隐藏这只" : "Hide"),
            action: .setHidden(target: target, hidden: !bot.hidden)
        ))

        let winningBinding = resolveWinningHostBinding(
            for: bot,
            parentOrcaBinding: parentOrcaBinding,
            activeOrcaIds: activeOrcaIds
        )
        items.append(buildJumpToAppEntry(
            target: target,
            binding: winningBinding,
            language: lang
        ))

        return items
    }

    private static func buildSessionEntries(
        sessions: [SessionSnapshot],
        activeSessionCount: Int,
        focusHarness: HarnessID?,
        parentOrcaBinding: HostBinding?,
        activeOrcaIds: Set<String>,
        maxVisible: Int,
        idPrefix: String,
        language: StageLanguage
    ) -> [UnifiedMenuEntry] {
        guard !sessions.isEmpty else { return [] }
        let ordered = sortedSessions(in: sessions, excludingOrcaParents: [])
        let visibleSlice = Array(ordered.prefix(maxVisible))
        var items: [UnifiedMenuEntry] = []
        items.reserveCapacity(visibleSlice.count + 1)

        for (index, session) in visibleSlice.enumerated() {
            let isNested = WindowTrackerCore.isNestedUnderOrca(
                session: session,
                activeOrcaSessionIds: activeOrcaIds
            )
            let effectiveBinding: HostBinding? = {
                if let explicit = session.hostBinding {
                    return explicit
                }
                return session.key.harness.isOrca ? parentOrcaBinding : nil
            }()
            let canJump = !isNested && (effectiveBinding?.canSafelyFocus == true)

            let symbol = urgencySymbol(session.urgency)
            let labelName: String
            if let safeDir = BubbleTextSanitizer.sanitizeBasename(
                session.cwdBasename,
                maxLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
            ) {
                labelName = safeDir
            } else if session.isAnonymous {
                labelName = language == .zh ? "当前会话" : "Current session"
            } else {
                labelName = language == .zh ? "会话 \(index + 1)" : "Session \(index + 1)"
            }

            let stateText = urgencyActivityLabel(
                urgency: session.urgency,
                activity: session.activity,
                language: language
            )
            var title = "\(symbol) \(labelName) · \(stateText)"
            if isNested {
                let note = language == .zh ? "由 Orca 管理" : "Managed by Orca"
                title += " (\(note))"
            } else if !canJump {
                let hint = WindowTrackerCore.unrecognizedTerminalHint(language: language)
                title += " (\(hint))"
            }

            items.append(.action(
                id: "session:\(idPrefix):\(index):\(session.key.canonicalKey)",
                title: title,
                action: .focusSession(key: session.key),
                isEnabled: canJump,
                urgency: session.urgency,
                accessibilityDescription: title
            ))
        }

        let totalKnown = max(ordered.count, activeSessionCount)
        let remaining = totalKnown - visibleSlice.count
        if remaining > 0 {
            let moreTitle = language == .zh
                ? "还有 \(remaining) 个会话 — 在设置中查看…"
                : "\(remaining) more session\(remaining == 1 ? "" : "s") — View in Settings…"
            items.append(.action(
                id: "more-sessions:\(idPrefix)",
                title: moreTitle,
                action: .openSettings(tab: .pets, focusHarness: focusHarness),
                isEnabled: true,
                accessibilityDescription: moreTitle
            ))
        }

        return items
    }

    private static func buildSkinSubmenu(
        target: PetTarget,
        selectedPackId: String?,
        assignedPetName: String,
        choices: [MenuSkinChoice],
        language: StageLanguage
    ) -> UnifiedMenuEntry {
        let safeAssigned = sanitizeTitle(
            assignedPetName,
            fallback: language == .zh ? "内置像素" : "Built-in Pixel"
        )
        let autoTitle = language == .zh ? "自动（\(safeAssigned)）" : "Auto (\(safeAssigned))"
        let hasExplicitSelectionInChoices = choices.contains { $0.isSelected }
        let autoSelected = (selectedPackId == nil) && !hasExplicitSelectionInChoices

        var skinItems: [UnifiedMenuEntry] = [
            .action(
                id: "skin:\(target.identifier):auto",
                title: autoTitle,
                action: .selectSkin(target: target, packId: nil),
                isChecked: autoSelected
            )
        ]

        var seenIds = Set<String>()
        var includedProcedural = false
        for choice in choices {
            guard let id = choice.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                continue
            }
            let lower = id.lowercased()
            guard seenIds.insert(lower).inserted else { continue }
            if lower == proceduralPackId {
                includedProcedural = true
            }
            let title = sanitizeTitle(choice.title, fallback: id)
            let isChecked = choice.isSelected || (selectedPackId?.lowercased() == lower)
            skinItems.append(.action(
                id: "skin:\(target.identifier):\(lower)",
                title: title,
                action: .selectSkin(target: target, packId: id),
                isChecked: isChecked
            ))
        }

        if !includedProcedural {
            let procSelected = (selectedPackId == proceduralPackId)
            skinItems.append(.action(
                id: "skin:\(target.identifier):\(proceduralPackId)",
                title: language == .zh ? "内置像素" : "Built-in Pixel",
                action: .selectSkin(target: target, packId: proceduralPackId),
                isChecked: procSelected
            ))
        }

        return .submenu(
            id: "skins:\(target.identifier)",
            title: language == .zh ? "换装" : "Switch Skin",
            items: skinItems
        )
    }

    private static func buildJumpToAppEntry(
        target: PetTarget,
        binding: HostBinding?,
        language: StageLanguage
    ) -> UnifiedMenuEntry {
        let canFocus = (binding?.canSafelyFocus == true)
        let title: String
        if canFocus {
            title = language == .zh ? "跳到应用" : "Jump to App"
        } else {
            let hint = WindowTrackerCore.unrecognizedTerminalHint(language: language)
            title = language == .zh ? "跳到应用（\(hint)）" : "Jump to App (\(hint))"
        }
        return .action(
            id: "focus-host:\(target.identifier)",
            title: title,
            action: .focusHost(target: target, binding: canFocus ? binding : nil),
            isEnabled: canFocus,
            accessibilityDescription: title
        )
    }

    // MARK: - Sorting & Filtering Helpers

    public static func sortedHarnesses(in harnesses: [HarnessSnapshot]) -> [HarnessSnapshot] {
        harnesses.sorted { lhs, rhs in
            if lhs.urgency != rhs.urgency {
                return lhs.urgency > rhs.urgency
            }
            let lhsTime = newestSessionTimeMs(in: lhs)
            let rhsTime = newestSessionTimeMs(in: rhs)
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            if lhs.activeSessionCount != rhs.activeSessionCount {
                return lhs.activeSessionCount > rhs.activeSessionCount
            }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName < rhs.displayName
            }
            return lhs.harness.rawValue < rhs.harness.rawValue
        }
    }

    public static func sortedNamedBots(in bots: [NamedBotSnapshot]) -> [NamedBotSnapshot] {
        bots.sorted { lhs, rhs in
            if lhs.urgency != rhs.urgency {
                return lhs.urgency > rhs.urgency
            }
            let lhsTime = lhs.sessions.map(\.occurredAtMs).max() ?? 0
            let rhsTime = rhs.sessions.map(\.occurredAtMs).max() ?? 0
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            let lhsActive = lhs.sessions.filter { $0.urgency.isActive }.count
            let rhsActive = rhs.sessions.filter { $0.urgency.isActive }.count
            if lhsActive != rhsActive {
                return lhsActive > rhsActive
            }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName < rhs.displayName
            }
            return lhs.botId < rhs.botId
        }
    }

    public static func sortedSessions(
        in sessions: [SessionSnapshot],
        excludingOrcaParents: Set<String>
    ) -> [SessionSnapshot] {
        let filtered: [SessionSnapshot]
        if excludingOrcaParents.isEmpty {
            filtered = sessions
        } else {
            filtered = sessions.filter {
                !WindowTrackerCore.isNestedUnderOrca(session: $0, activeOrcaSessionIds: excludingOrcaParents)
            }
        }
        return filtered.sorted { lhs, rhs in
            let lKey = SessionAggregationPolicy.ArbitrationKey(
                urgency: lhs.urgency,
                occurredAtMs: lhs.occurredAtMs,
                eventId: lhs.lastEventId,
                sessionKey: lhs.key
            )
            let rKey = SessionAggregationPolicy.ArbitrationKey(
                urgency: rhs.urgency,
                occurredAtMs: rhs.occurredAtMs,
                eventId: rhs.lastEventId,
                sessionKey: rhs.key
            )
            return SessionAggregationPolicy.isHigherPriority(lKey, than: rKey)
        }
    }

    public static func detectedUnconnectedHarnesses(
        in snapshot: Snapshot,
        override: [HarnessID]? = nil
    ) -> [HarnessID] {
        if let override {
            var seen = Set<HarnessID>()
            return override.filter {
                $0.integrationKey != nil && seen.insert($0).inserted
            }
        }
        return snapshot.harnesses
            .filter { h in
                h.harness.integrationKey != nil
                    && h.detected
                    && !hasManageableConnection(h.connection)
                    && h.activeSessionCount == 0
                    && h.urgency == .idle
                    && !h.hidden
                    && !h.pinnedAlwaysVisible
            }
            .map(\.harness)
    }

    // MARK: - Private Formatting & Binding Helpers

    private static func shouldAppearInPrimaryList(_ harness: HarnessSnapshot) -> Bool {
        if harness.urgency != .idle || harness.activeSessionCount > 0 {
            return true
        }
        if harness.hidden || harness.pinnedAlwaysVisible {
            return true
        }
        if hasManageableConnection(harness.connection) {
            return true
        }
        if harness.harness.isOrca && (!harness.namedBots.isEmpty || harness.detected) {
            return true
        }
        return false
    }

    private static func hasManageableConnection(_ connection: HarnessConnectionSnapshot) -> Bool {
        switch connection.state {
        case .connected, .pendingHandshake, .error:
            return true
        case .notConnected:
            return false
        }
    }

    private static func newestSessionTimeMs(in harness: HarnessSnapshot) -> Int64 {
        let directMax = harness.sessions.map(\.occurredAtMs).max() ?? 0
        if harness.harness.isOrca {
            let nestedMax = harness.namedBots.flatMap(\.sessions).map(\.occurredAtMs).max() ?? 0
            return max(directMax, nestedMax)
        }
        return directMax
    }

    private static func countHiddenPets(in snapshot: Snapshot) -> Int {
        var count = 0
        for h in snapshot.harnesses {
            if h.harness.isOrca && snapshot.orcaSplitNamedBots && !h.namedBots.isEmpty {
                count += h.namedBots.filter(\.hidden).count
                if h.hidden { count += 1 }
            } else if h.hidden {
                count += 1
            }
        }
        return count
    }

    private static func clampedMaxSessions(_ requested: Int) -> Int {
        max(1, min(requested, SessionAggregationPolicy.menuBarMaxVisibleSessions))
    }

    private static func verifiedOrcaParentBinding(_ binding: HostBinding?) -> HostBinding? {
        guard let binding,
              binding.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == orcaBundleID,
              binding.canSafelyFocus else {
            return nil
        }
        return binding
    }

    private static func resolveWinningHostBinding(
        for harness: HarnessSnapshot,
        activeOrcaIds: Set<String>
    ) -> HostBinding? {
        let parentOrca = harness.harness.isOrca ? verifiedOrcaParentBinding(harness.hostBinding) : nil
        let allSessions: [SessionSnapshot]
        if harness.harness.isOrca {
            var seen = Set<String>()
            var combined: [SessionSnapshot] = []
            for s in harness.sessions + harness.namedBots.flatMap(\.sessions) {
                if seen.insert(s.key.canonicalKey).inserted {
                    combined.append(s)
                }
            }
            allSessions = combined
        } else {
            allSessions = harness.sessions
        }
        if !allSessions.isEmpty {
            let winner = WindowTrackerCore.winningSession(
                in: allSessions,
                excludingOrcaParents: activeOrcaIds,
                activeOnly: true
            ) ?? WindowTrackerCore.winningSession(
                in: allSessions,
                excludingOrcaParents: activeOrcaIds,
                activeOnly: false
            )
            if let winner {
                if let explicit = winner.hostBinding {
                    return explicit
                }
                return winner.key.harness.isOrca ? parentOrca : nil
            }
            return nil
        }
        return harness.hostBinding
    }

    private static func resolveWinningHostBinding(
        for bot: NamedBotSnapshot,
        parentOrcaBinding: HostBinding?,
        activeOrcaIds: Set<String>
    ) -> HostBinding? {
        if !bot.sessions.isEmpty {
            let winner = WindowTrackerCore.winningSession(
                in: bot.sessions,
                excludingOrcaParents: activeOrcaIds,
                activeOnly: true
            ) ?? WindowTrackerCore.winningSession(
                in: bot.sessions,
                excludingOrcaParents: activeOrcaIds,
                activeOnly: false
            )
            if let winner {
                return winner.hostBinding ?? (winner.key.harness.isOrca ? parentOrcaBinding : nil)
            }
            return nil
        }
        return parentOrcaBinding
    }

    private static func harnessRowTitle(harness: HarnessSnapshot, language: StageLanguage) -> String {
        let symbol = leadingSymbol(urgency: harness.urgency, connection: harness.connection, hidden: harness.hidden)
        let name = sanitizeTitle(harness.displayName, fallback: harness.harness.displayName)
        let basename = BubbleTextSanitizer.pickWinningBasename(from: harness)
        let statusText = statusAndCountText(
            urgency: harness.urgency,
            activity: harness.activity,
            activeSessionCount: harness.activeSessionCount,
            connection: harness.connection,
            hidden: harness.hidden,
            winningBasename: basename,
            language: language
        )
        return "\(symbol) \(name) — \(statusText)"
    }

    private static func harnessBadgeText(harness: HarnessSnapshot) -> String? {
        guard harness.shouldShowBadge else { return nil }
        return SessionBadgeSpec.label(for: harness.badgeCount)
    }

    private static func harnessAccessibilityDescription(harness: HarnessSnapshot, language: StageLanguage) -> String {
        let name = sanitizeTitle(harness.displayName, fallback: harness.harness.displayName)
        let statusText = statusAndCountText(
            urgency: harness.urgency,
            activity: harness.activity,
            activeSessionCount: harness.activeSessionCount,
            connection: harness.connection,
            hidden: harness.hidden,
            winningBasename: BubbleTextSanitizer.pickWinningBasename(from: harness),
            language: language
        )
        return "\(name), \(statusText)"
    }

    private static func namedBotRowTitle(bot: NamedBotSnapshot, language: StageLanguage) -> String {
        let symbol = bot.hidden ? "○" : urgencySymbol(bot.urgency)
        let name = sanitizeTitle(bot.displayName, fallback: bot.botId)
        let activeCount = max(bot.sessions.filter { $0.urgency.isActive }.count, bot.badgeCount)
        let stateText: String
        if bot.hidden {
            stateText = language == .zh ? "已隐藏" : "Hidden"
        } else {
            stateText = urgencyActivityLabel(urgency: bot.urgency, activity: bot.activity, language: language)
        }
        if activeCount > 0 {
            let countLabel = language == .zh
                ? "\(activeCount) 个会话"
                : "\(activeCount) session\(activeCount == 1 ? "" : "s")"
            return "\(symbol) \(name) — \(stateText) · \(countLabel)"
        }
        return "\(symbol) \(name) — \(stateText)"
    }

    private static func statusAndCountText(
        urgency: UrgencyLevel,
        activity: BotActivityKind?,
        activeSessionCount: Int,
        connection: HarnessConnectionSnapshot,
        hidden: Bool,
        winningBasename: String?,
        language: StageLanguage
    ) -> String {
        let baseStatus: String
        if urgency != .idle {
            baseStatus = urgencyActivityLabel(urgency: urgency, activity: activity, language: language)
        } else if hidden {
            baseStatus = language == .zh ? "已隐藏" : "Hidden"
        } else {
            switch connection.state {
            case .connected:
                // Never claim connected unless a real post-install handshake event was verified.
                if connection.isHandshakeVerified {
                    baseStatus = language == .zh ? "空闲" : "Idle"
                } else {
                    baseStatus = language == .zh ? "等待首个事件" : "Awaiting event"
                }
            case .pendingHandshake:
                baseStatus = language == .zh ? "等待首个事件" : "Awaiting event"
            case .error:
                baseStatus = language == .zh ? "连接异常" : "Error"
            case .notConnected:
                baseStatus = language == .zh ? "未接入" : "Not connected"
            }
        }

        if activeSessionCount >= 2 {
            let countText = language == .zh
                ? "\(activeSessionCount) 个会话"
                : "\(activeSessionCount) sessions"
            if let winningBasename, urgency == .asking {
                return "\(baseStatus) · \(winningBasename) · \(countText)"
            }
            return "\(baseStatus) · \(countText)"
        }
        if activeSessionCount == 1 {
            let countText = language == .zh ? "1 个会话" : "1 session"
            if let winningBasename {
                return "\(baseStatus) · \(winningBasename) · \(countText)"
            }
            return "\(baseStatus) · \(countText)"
        }
        return baseStatus
    }

    private static func leadingSymbol(
        urgency: UrgencyLevel,
        connection: HarnessConnectionSnapshot,
        hidden: Bool
    ) -> String {
        if urgency != .idle {
            return urgencySymbol(urgency)
        }
        if hidden {
            return "○"
        }
        switch connection.state {
        case .connected:
            return connection.isHandshakeVerified ? "○" : "◌"
        case .pendingHandshake:
            return "◌"
        case .error:
            return "!"
        case .notConnected:
            return "○"
        }
    }

    private static func urgencySymbol(_ urgency: UrgencyLevel) -> String {
        switch urgency {
        case .asking: return "⚠"
        case .failed: return "×"
        case .working: return "●"
        case .done: return "✓"
        case .idle: return "○"
        }
    }

    private static func urgencyActivityLabel(
        urgency: UrgencyLevel,
        activity: BotActivityKind?,
        language: StageLanguage
    ) -> String {
        switch urgency {
        case .asking:
            return language == .zh ? "等你确认" : "Waiting on you"
        case .failed:
            return language == .zh ? "出错" : "Failed"
        case .done:
            return language == .zh ? "刚完成" : "Done"
        case .idle:
            return language == .zh ? "空闲" : "Idle"
        case .working:
            switch activity {
            case .thinking: return language == .zh ? "思考中" : "Thinking"
            case .reading: return language == .zh ? "阅读中" : "Reading"
            case .coding: return language == .zh ? "编码中" : "Coding"
            case .running: return language == .zh ? "运行中" : "Running"
            case .running_cmd: return language == .zh ? "执行命令" : "Running cmd"
            case .searching: return language == .zh ? "搜索中" : "Searching"
            case .compacting: return language == .zh ? "整理上下文" : "Compacting"
            case .asking: return language == .zh ? "等你确认" : "Waiting on you"
            case .proud: return language == .zh ? "刚完成" : "Done"
            case nil: return language == .zh ? "进行中" : "Working"
            }
        }
    }

    private static func pauseRemainingLabel(
        pausedUntilMs: Int64?,
        nowMs: Int64?,
        language: StageLanguage
    ) -> String? {
        guard let pausedUntilMs, let nowMs, pausedUntilMs > nowMs else {
            return nil
        }
        let remainingSec = Double(pausedUntilMs - nowMs) / 1000.0
        let minutes = max(1, Int((remainingSec / 60.0).rounded(.up)))
        return language == .zh ? "\(minutes) 分钟" : "\(minutes)m"
    }

    private static func sanitizeTitle(_ raw: String, fallback: String) -> String {
        let cleaned = BubbleTextSanitizer.sanitizeDisplayText(
            raw,
            maxLength: maxSanitizedNameLength,
            preserveNewlines: false
        )
        return cleaned.isEmpty ? fallback : cleaned
    }
}

// MARK: - Persistent Menu Bar Pixel Avatar Renderer (Pure CoreGraphics)

/// Renders the compact 16×16 (`32×32` px at 2×) geometric status bar pixel icon with zero external assets.
/// - `.normal`: monochrome mask suitable for `NSImage.isTemplate = true`.
/// - `.paused`: monochrome mask with bottom-right pause bars.
/// - `.asking`: amber pixel icon with top-right high-contrast `!` exclamation badge (`isTemplate = false`).
public enum StatusMenuIconRenderer {
    public static let logicalSize: Int = 16
    public static let pixelScale: Int = 2
    public static let imageSize: Int = logicalSize * pixelScale // 32x32 px
    public static let defaultPointSize: CGFloat = 18.0

    private struct RGBA {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ hex: UInt32, alpha: CGFloat = 1.0) {
            self.r = CGFloat((hex >> 16) & 0xFF) / 255.0
            self.g = CGFloat((hex >> 8) & 0xFF) / 255.0
            self.b = CGFloat(hex & 0xFF) / 255.0
            self.a = alpha
        }

        static let clear = RGBA(0x000000, alpha: 0.0)

        var cgColor: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    public static func renderCGImage(
        state: StatusMenuIconState,
        isDark: Bool
    ) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: imageSize,
            height: imageSize,
            bitsPerComponent: 8,
            bytesPerRow: imageSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: imageSize, height: imageSize))
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        func setPixel(_ x: Int, _ yFromTop: Int, _ color: RGBA) {
            guard x >= 0, x < logicalSize, yFromTop >= 0, yFromTop < logicalSize else { return }
            let rect = CGRect(
                x: x * pixelScale,
                y: (logicalSize - 1 - yFromTop) * pixelScale,
                width: pixelScale,
                height: pixelScale
            )
            ctx.clear(rect)
            if color.a > 0.0 {
                ctx.setFillColor(color.cgColor)
                ctx.fill(rect)
            }
        }

        func fillRect(_ x: Int, _ yFromTop: Int, _ w: Int, _ h: Int, _ color: RGBA) {
            for dy in 0..<h {
                for dx in 0..<w {
                    setPixel(x + dx, yFromTop + dy, color)
                }
            }
        }

        let bodyColor: RGBA
        let eyeColor: RGBA
        switch state {
        case .normal, .paused:
            bodyColor = RGBA(0x000000)
            eyeColor = .clear
        case .asking:
            bodyColor = isDark ? RGBA(0xF59E0B) : RGBA(0xB45309)
            eyeColor = .clear
        }

        // Minimal symmetric pixel companion silhouette (generic UI glyph, not character art).
        fillRect(3, 1, 2, 1, bodyColor)   // left ear tip
        fillRect(11, 1, 2, 1, bodyColor)  // right ear tip
        fillRect(2, 2, 4, 1, bodyColor)   // left ear base
        fillRect(10, 2, 4, 1, bodyColor)  // right ear base
        fillRect(2, 3, 12, 1, bodyColor)  // forehead
        fillRect(1, 4, 14, 6, bodyColor)  // head body
        fillRect(2, 10, 12, 1, bodyColor) // lower face
        fillRect(3, 11, 10, 1, bodyColor) // chin
        fillRect(4, 12, 8, 1, bodyColor)  // base
        fillRect(4, 13, 3, 1, bodyColor)  // left foot
        fillRect(9, 13, 3, 1, bodyColor)  // right foot

        // Eye cutouts (symmetric around center 7.5).
        fillRect(4, 6, 2, 3, eyeColor)
        fillRect(10, 6, 2, 3, eyeColor)

        switch state {
        case .normal:
            break

        case .paused:
            // Clear cutout corner and draw two crisp monochrome pause bars.
            fillRect(9, 8, 7, 8, .clear)
            fillRect(10, 9, 2, 6, bodyColor)
            fillRect(13, 9, 2, 6, bodyColor)

        case .asking:
            // High-contrast amber pill badge + dark exclamation mark `!` in top-right quadrant.
            let pillFill = RGBA(0xF59E0B)
            let pillBorder = isDark ? RGBA(0xFCD34D) : RGBA(0x78350F)
            let bangInk = RGBA(0x1C0D00)

            // 1px transparent cutout around the badge so `!` reads sharply at 18x18 pt.
            fillRect(9, 0, 7, 10, .clear)
            // Rounded badge border (6x9 at x=10..15, y=0..8).
            fillRect(11, 0, 4, 1, pillBorder)
            fillRect(11, 8, 4, 1, pillBorder)
            fillRect(10, 1, 1, 7, pillBorder)
            fillRect(15, 1, 1, 7, pillBorder)
            // Badge interior.
            fillRect(11, 1, 4, 7, pillFill)
            // Bold exclamation mark `!` (2px wide bar + 2x2 dot).
            fillRect(12, 1, 2, 4, bangInk)
            fillRect(12, 6, 2, 2, bangInk)
        }

        return ctx.makeImage()
    }
}

// MARK: - Single-Instance Lock (Non-Unlinking Cooperative POSIX flock)

/// Holds an exclusive non-blocking `flock(LOCK_EX | LOCK_NB)` file descriptor for the app process lifetime.
/// Never unlinks the lock file on release to avoid split-inode races.
public final class SingleInstanceLock {
    public enum AcquireResult: Equatable, Sendable {
        case acquired
        case alreadyRunning(existingPID: Int32?)
        case failed(errnoCode: Int32)
    }

    public let lockURL: URL
    private let lock = NSLock()
    private var fd: Int32 = -1

    public init(lockURL: URL = SingleInstanceLock.defaultLockURL()) {
        self.lockURL = lockURL.standardizedFileURL
    }

    deinit {
        release()
    }

    public var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    public static func defaultLockURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL? = nil
    ) -> URL {
        if let rawOverride = environment["ORCA_PET_STAGE_LOCK_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            let expanded = (rawOverride as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: false).standardizedFileURL
        }
        let baseHome: URL
        if let homeDirectory {
            baseHome = homeDirectory
        } else if let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  envHome.hasPrefix("/") {
            baseHome = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            baseHome = FileManager.default.homeDirectoryForCurrentUser
        }
        return baseHome
            .appendingPathComponent(".local/share/orca-pet-stage/instance.lock", isDirectory: false)
            .standardizedFileURL
    }

    @discardableResult
    public func acquire() -> AcquireResult {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 {
            return .acquired
        }

        let fileName = lockURL.lastPathComponent
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.contains("/"),
              !fileName.utf8.contains(0) else {
            return .failed(errnoCode: EINVAL)
        }

        let dirFD: Int32
        switch openOrCreatePrivateParentDirectory(lockURL.deletingLastPathComponent()) {
        case .success(let opened):
            dirFD = opened
        case .failure(let code):
            return .failed(errnoCode: code)
        }
        defer { _ = Darwin.close(dirFD) }

        let fileFD = fileName.withCString { cName in
            Darwin.openat(dirFD, cName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fileFD >= 0 else {
            return .failed(errnoCode: errno)
        }

        var st = stat()
        guard Darwin.fstat(fileFD, &st) == 0 else {
            let code = errno
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: code)
        }

        let expectedUID = Darwin.getuid()
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: EFTYPE)
        }
        guard st.st_nlink == 1 else {
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: EMLINK)
        }
        guard st.st_uid == expectedUID else {
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: EPERM)
        }
        if (st.st_mode & 0o022) != 0 {
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: EPERM)
        }
        if (st.st_mode & 0o777) != 0o600 {
            _ = Darwin.fchmod(fileFD, 0o600)
        }

        var retries = 0
        while true {
            if flock(fileFD, LOCK_EX | LOCK_NB) == 0 {
                break
            }
            let code = errno
            if code == EINTR && retries < 1024 {
                retries += 1
                continue
            }
            if code == EWOULDBLOCK || code == EAGAIN {
                let pid = Self.readPIDLocked(from: fileFD)
                _ = Darwin.close(fileFD)
                return .alreadyRunning(existingPID: pid)
            }
            _ = Darwin.close(fileFD)
            return .failed(errnoCode: code)
        }

        Self.writePIDLocked(pid: Darwin.getpid(), to: fileFD)
        self.fd = fileFD
        return .acquired
    }

    public func readPID() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return nil }
        return Self.readPIDLocked(from: fd)
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        _ = Darwin.close(fd)
        fd = -1
    }

    private enum OpenDirResult {
        case success(Int32)
        case failure(Int32)
    }

    private func openOrCreatePrivateParentDirectory(_ dirURL: URL) -> OpenDirResult {
        let expectedUID = Darwin.getuid()
        var current = dirURL.standardizedFileURL
        var missingComponents: [String] = []

        while true {
            let probeFD = current.path.withCString { cPath in
                Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if probeFD >= 0 {
                var st = stat()
                guard Darwin.fstat(probeFD, &st) == 0 else {
                    let code = errno
                    _ = Darwin.close(probeFD)
                    return .failure(code)
                }
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    _ = Darwin.close(probeFD)
                    return .failure(ENOTDIR)
                }
                if missingComponents.isEmpty {
                    // Direct lock parent must be owned by current user and not group/world-writable.
                    guard st.st_uid == expectedUID, (st.st_mode & 0o022) == 0 else {
                        _ = Darwin.close(probeFD)
                        return .failure(EPERM)
                    }
                    return .success(probeFD)
                }

                var walkFD = probeFD
                for component in missingComponents.reversed() {
                    guard !component.isEmpty, component != ".", component != "..", !component.contains("/") else {
                        _ = Darwin.close(walkFD)
                        return .failure(EINVAL)
                    }
                    let mkResult = component.withCString { Darwin.mkdirat(walkFD, $0, 0o700) }
                    if mkResult != 0 && errno != EEXIST {
                        let code = errno
                        _ = Darwin.close(walkFD)
                        return .failure(code)
                    }
                    let nextFD = component.withCString {
                        Darwin.openat(walkFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    _ = Darwin.close(walkFD)
                    guard nextFD >= 0 else {
                        return .failure(errno)
                    }
                    var nextStat = stat()
                    guard Darwin.fstat(nextFD, &nextStat) == 0 else {
                        let code = errno
                        _ = Darwin.close(nextFD)
                        return .failure(code)
                    }
                    guard (nextStat.st_mode & S_IFMT) == S_IFDIR,
                          nextStat.st_uid == expectedUID,
                          (nextStat.st_mode & 0o022) == 0 else {
                        _ = Darwin.close(nextFD)
                        return .failure(EPERM)
                    }
                    walkFD = nextFD
                }
                return .success(walkFD)
            }

            let code = errno
            if code != ENOENT {
                return .failure(code)
            }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else {
                return .failure(ENOENT)
            }
            missingComponents.append(current.lastPathComponent)
            current = parent
        }
    }

    private static func writePIDLocked(pid: Int32, to fd: Int32) {
        let text = "\(pid)\n"
        _ = Darwin.ftruncate(fd, 0)
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        text.withCString { ptr in
            var remaining = text.utf8.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, ptr.advanced(by: offset), remaining)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    break
                }
                remaining -= written
                offset += written
            }
        }
    }

    private static func readPIDLocked(from fd: Int32) -> Int32? {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base, 32)
        }
        guard count > 0 else { return nil }
        let text = String(decoding: buffer.prefix(count), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int32(text), parsed > 0 else { return nil }
        return parsed
    }
}

// MARK: - Reopen Signal & Strict Settings URL Parsing

public enum AppReopenSignal {
    public static let openSettingsFlag = "--open-settings"
    public static let explicitUserInfoKey = "explicit"
    public static let tabUserInfoKey = "tab"

    public struct ReopenIntent: Equatable, Sendable {
        public let shouldSignalRunningInstance: Bool
        public let isExplicit: Bool
        public let tab: SettingsTab?

        public init(shouldSignalRunningInstance: Bool, isExplicit: Bool, tab: SettingsTab? = nil) {
            self.shouldSignalRunningInstance = shouldSignalRunningInstance
            self.isExplicit = isExplicit
            self.tab = tab
        }
    }

    public static func notificationName(bundleIdentifier: String?, uid: uid_t = Darwin.getuid()) -> String {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = trimmed.isEmpty ? "com.local.orca-pet-stage" : trimmed
        let safe = raw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            if (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x2D || v == 0x5F {
                return Character(scalar)
            }
            return "_"
        }
        return "\(String(safe)).reopen-settings.\(uid)"
    }

    /// Extracts an explicit Settings open intent from CLI arguments (`--open-settings` or strict `orcapet://settings`).
    public static func explicitSettingsIntent(arguments: [String]) -> (explicit: Bool, tab: SettingsTab?) {
        var foundExplicit = false
        var resolvedTab: SettingsTab? = nil
        for arg in arguments.dropFirst() {
            if arg == openSettingsFlag {
                foundExplicit = true
                continue
            }
            if arg.lowercased().hasPrefix("orcapet://"),
               let url = URL(string: arg),
               let tab = parseSettingsURL(url) {
                foundExplicit = true
                if resolvedTab == nil {
                    resolvedTab = tab
                }
            }
        }
        return (foundExplicit, resolvedTab)
    }

    /// Signals the running instance only for interactive launches (absent/empty/`"0"`/`"application.*"` `XPC_SERVICE_NAME`)
    /// or explicit open-settings intents (`--open-settings` or strict `orcapet://settings`).
    /// Background/launchd secondary launches silently exit without popping open Settings.
    public static func resolveReopenIntent(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ReopenIntent {
        let explicit = explicitSettingsIntent(arguments: arguments)
        if explicit.explicit {
            return ReopenIntent(shouldSignalRunningInstance: true, isExplicit: true, tab: explicit.tab)
        }
        if environment["ORCA_PET_STAGE_LAUNCH_AGENT"] == "1" {
            return ReopenIntent(shouldSignalRunningInstance: false, isExplicit: false, tab: nil)
        }
        let xpc = environment["XPC_SERVICE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isInteractive = xpc.isEmpty || xpc == "0" || xpc.hasPrefix("application.")
        return ReopenIntent(shouldSignalRunningInstance: isInteractive, isExplicit: false, tab: nil)
    }

    public static func shouldPostReopenSignal(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        resolveReopenIntent(arguments: arguments, environment: environment).shouldSignalRunningInstance
    }

    /// Accepts only strict `orcapet://settings` URLs with optional allowlisted `?tab=pets|behavior|advanced`.
    public static func parseSettingsURL(_ url: URL) -> SettingsTab? {
        guard let scheme = url.scheme?.lowercased(), scheme == "orcapet",
              let host = url.host?.lowercased(), host == "settings" else {
            return nil
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let path = components?.path, !path.isEmpty && path != "/" {
            return nil
        }
        if let queryItems = components?.queryItems, !queryItems.isEmpty {
            let tabItems = queryItems.filter { $0.name == "tab" }
            if tabItems.count != queryItems.count || tabItems.count > 1 {
                return nil
            }
            if let tabRaw = tabItems.first?.value?.lowercased() {
                return SettingsTab(rawValue: tabRaw)
            }
            return nil
        }
        return .pets
    }
}

// MARK: - App Lifecycle Coordinator (Close Hides Window, Reopen Focuses, Paused Still Configurable)

/// Pure-Core lifecycle state machine coordinating settings window visibility, reopen, and clean exit.
public final class AppLifecycleCoordinator {
    public static let defaultStartupGracePeriodSec: TimeInterval = 5.0

    public private(set) var runtimeState: StageRuntimeState
    public private(set) var isSettingsWindowVisible: Bool = false
    public private(set) var lastSettingsTab: SettingsTab = .pets
    public private(set) var isQuitting: Bool = false
    public let startupGracePeriodSec: TimeInterval

    private let launchTimeSec: TimeInterval
    private let now: () -> TimeInterval
    private let onShowSettings: (SettingsTab, HarnessID?) -> Void
    private let onHideSettings: () -> Void
    private let onActivateApp: () -> Void

    public init(
        runtimeState: StageRuntimeState = .running,
        startupGracePeriodSec: TimeInterval = AppLifecycleCoordinator.defaultStartupGracePeriodSec,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onShowSettings: @escaping (SettingsTab, HarnessID?) -> Void,
        onHideSettings: @escaping () -> Void,
        onActivateApp: @escaping () -> Void
    ) {
        self.runtimeState = runtimeState
        self.startupGracePeriodSec = max(0.0, startupGracePeriodSec)
        self.now = now
        self.launchTimeSec = now()
        self.onShowSettings = onShowSettings
        self.onHideSettings = onHideSettings
        self.onActivateApp = onActivateApp
    }

    public var isWithinStartupGracePeriod: Bool {
        startupGracePeriodSec > 0 && (now() - launchTimeSec) < startupGracePeriodSec
    }

    public func handleRuntimeStateChanged(_ newState: StageRuntimeState) {
        // Transitioning to `.paused` or `.disabled` never hides or locks the Settings window.
        self.runtimeState = newState
    }

    public func handleOpenSettings(tab: SettingsTab = .pets, focusHarness: HarnessID? = nil) {
        guard !isQuitting else { return }
        lastSettingsTab = tab
        onActivateApp()
        onShowSettings(tab, focusHarness)
        isSettingsWindowVisible = true
    }

    @discardableResult
    public func handleOpenURL(_ url: URL) -> Bool {
        guard !isQuitting, let tab = AppReopenSignal.parseSettingsURL(url) else {
            return false
        }
        handleOpenSettings(tab: tab, focusHarness: nil)
        return true
    }

    /// Always returns `false` unless quitting so closing the Settings window only hides it.
    @discardableResult
    public func handleSettingsWindowShouldClose() -> Bool {
        if isQuitting {
            return true
        }
        onHideSettings()
        isSettingsWindowVisible = false
        return false
    }

    /// Suppresses non-explicit reopens during the short startup grace period to avoid popping Settings on login races.
    @discardableResult
    public func handleReopen(hasVisibleWindows: Bool, isInteractiveReopen: Bool = false) -> Bool {
        _ = hasVisibleWindows
        guard !isQuitting else { return false }
        if !isInteractiveReopen && isWithinStartupGracePeriod {
            return false
        }
        handleOpenSettings(tab: lastSettingsTab, focusHarness: nil)
        return true
    }

    /// Suppresses non-explicit duplicate-launch notifications during startup grace period; explicit intents always focus Settings.
    @discardableResult
    public func handleSecondInstanceNotification(isExplicit: Bool = false, tab: SettingsTab? = nil) -> Bool {
        guard !isQuitting else { return false }
        if isExplicit {
            handleOpenSettings(tab: tab ?? lastSettingsTab, focusHarness: nil)
            return true
        }
        return handleReopen(hasVisibleWindows: isSettingsWindowVisible, isInteractiveReopen: false)
    }

    public func shouldTerminateAfterLastWindowClosed() -> Bool {
        false
    }

    public func prepareForQuit() {
        isQuitting = true
    }
}

// MARK: - Launch-at-Login Core State Machine (SMAppService.mainApp Abstraction)

public enum LoginItemStatus: String, Codable, Equatable, Sendable {
    case notRegistered = "not_registered"
    case enabled = "enabled"
    case requiresApproval = "requires_approval"
    case notFound = "not_found"
    case unknown = "unknown"
}

public enum LoginItemError: Equatable, Sendable {
    case requiresAppBundle
    case notFound
    case requiresApproval
    case managedByLaunchAgent
    case permissionDenied(detail: String)
    case operationFailed(detail: String)

    public func localizedMessage(language: StageLanguage) -> String {
        switch self {
        case .requiresAppBundle:
            return language == .zh
                ? "仅正式打包的应用（.app）支持设置登录时启动。"
                : "Launch at login is only available in the packaged .app bundle."
        case .notFound:
            return language == .zh
                ? "系统无法找到当前应用的登录项服务。"
                : "macOS could not locate the login item service for this app."
        case .requiresApproval:
            return language == .zh
                ? "请在系统设置 → 通用 → 登录项中允许。"
                : "Approve this app in System Settings → General → Login Items."
        case .managedByLaunchAgent:
            return language == .zh
                ? "当前已由系统后台服务（LaunchAgent）管理启动，无需重复开启登录项。"
                : "Already managed by a LaunchAgent; skipping duplicate login item registration."
        case .permissionDenied(let detail):
            return language == .zh
                ? "系统权限拒绝了登录项变更（\(detail)）。"
                : "Permission denied for login item change (\(detail))."
        case .operationFailed(let detail):
            return language == .zh
                ? "无法更新登录时启动（\(detail)）。"
                : "Could not update launch at login (\(detail))."
        }
    }
}

public struct LoginItemSnapshot: Equatable, Sendable {
    public let status: LoginItemStatus
    public let isEnabled: Bool
    public let needsUserApproval: Bool
    public let canToggle: Bool
    public let isManagedByLaunchAgent: Bool
    public let lastError: LoginItemError?

    public init(
        status: LoginItemStatus,
        canToggle: Bool,
        isManagedByLaunchAgent: Bool,
        lastError: LoginItemError? = nil
    ) {
        self.status = status
        // Only the verified OS `.enabled` status counts as enabled (never `.requiresApproval` or cached prefs).
        self.isEnabled = (status == .enabled)
        self.needsUserApproval = (status == .requiresApproval)
        self.canToggle = canToggle
        self.isManagedByLaunchAgent = isManagedByLaunchAgent
        self.lastError = lastError
    }

    public func localizedStatusText(language: StageLanguage) -> String {
        if let lastError {
            return lastError.localizedMessage(language: language)
        }
        switch status {
        case .enabled:
            return language == .zh ? "已开启" : "Enabled"
        case .notRegistered:
            return language == .zh ? "未开启" : "Off"
        case .requiresApproval:
            return LoginItemError.requiresApproval.localizedMessage(language: language)
        case .notFound:
            return LoginItemError.notFound.localizedMessage(language: language)
        case .unknown:
            return language == .zh ? "状态未知" : "Status unknown"
        }
    }
}

public struct LoginItemChangeResult: Equatable, Sendable {
    public let succeeded: Bool
    public let snapshot: LoginItemSnapshot

    public init(succeeded: Bool, snapshot: LoginItemSnapshot) {
        self.succeeded = succeeded
        self.snapshot = snapshot
    }
}

public protocol LoginServiceProviding: AnyObject {
    var currentStatus: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

public enum LoginItemEnvironment {
    /// Detects login-managed LaunchAgent execution so callers can avoid double-starting via both LaunchAgent and SMAppService.
    /// Respects `ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD` (`"0"` = one-shot kickstart, `"1"` = login-managed),
    /// and ignores normal Finder-launched `application.*` XPC services.
    public static func isManagedByLaunchAgent(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["ORCA_PET_STAGE_LAUNCH_AGENT"] == "1" {
            return true
        }
        if let runAtLoad = environment["ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !runAtLoad.isEmpty {
            if runAtLoad == "0" {
                return false
            }
            if runAtLoad == "1" {
                return true
            }
        }
        if let xpc = environment["XPC_SERVICE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xpc.isEmpty,
           !xpc.hasPrefix("application."),
           xpc != "0",
           xpc.hasPrefix("com.local.orca-pet-stage") {
            return true
        }
        return false
    }
}

/// Pure-Core state machine for `SMAppService.mainApp` login item management.
/// Strictly reflects real OS status, enforces main-thread access, and never registers/unregisters on quit.
public final class LoginControllerCore {
    public var onChange: ((LoginItemSnapshot) -> Void)?

    private let service: LoginServiceProviding
    private let isAppBundle: Bool
    private let isManagedByLaunchAgent: Bool
    private let assertMainThread: () -> Void
    private var lastError: LoginItemError?

    public init(
        service: LoginServiceProviding,
        isAppBundle: Bool,
        isManagedByLaunchAgent: Bool = false,
        assertMainThread: @escaping () -> Void = {}
    ) {
        self.service = service
        self.isAppBundle = isAppBundle
        self.isManagedByLaunchAgent = isManagedByLaunchAgent
        self.assertMainThread = assertMainThread
    }

    public var snapshot: LoginItemSnapshot {
        assertMainThread()
        return buildSnapshot(liveStatus: service.currentStatus, error: lastError)
    }

    @discardableResult
    public func refresh() -> LoginItemSnapshot {
        assertMainThread()
        let live = service.currentStatus
        if live == .enabled || live == .notRegistered {
            lastError = nil
        } else if live == .requiresApproval {
            lastError = .requiresApproval
        } else if live == .notFound {
            lastError = isAppBundle ? .notFound : .requiresAppBundle
        }
        let snap = buildSnapshot(liveStatus: live, error: lastError)
        onChange?(snap)
        return snap
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> LoginItemChangeResult {
        assertMainThread()

        let before = service.currentStatus
        if enabled {
            guard isAppBundle else {
                lastError = .requiresAppBundle
                let snap = buildSnapshot(liveStatus: before, error: lastError)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            }
            if isManagedByLaunchAgent {
                lastError = .managedByLaunchAgent
                let snap = buildSnapshot(liveStatus: before, error: lastError)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            }
            if before == .enabled {
                lastError = nil
                let snap = buildSnapshot(liveStatus: before, error: nil)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: true, snapshot: snap)
            }
            if before == .notFound {
                lastError = .notFound
                let snap = buildSnapshot(liveStatus: before, error: lastError)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            }

            do {
                try service.register()
                let after = service.currentStatus
                switch after {
                case .enabled:
                    lastError = nil
                    let snap = buildSnapshot(liveStatus: after, error: nil)
                    onChange?(snap)
                    return LoginItemChangeResult(succeeded: true, snapshot: snap)
                case .requiresApproval:
                    lastError = .requiresApproval
                    let snap = buildSnapshot(liveStatus: after, error: lastError)
                    onChange?(snap)
                    return LoginItemChangeResult(succeeded: false, snapshot: snap)
                case .notFound:
                    lastError = .notFound
                    let snap = buildSnapshot(liveStatus: after, error: lastError)
                    onChange?(snap)
                    return LoginItemChangeResult(succeeded: false, snapshot: snap)
                case .notRegistered, .unknown:
                    lastError = .operationFailed(detail: after.rawValue)
                    let snap = buildSnapshot(liveStatus: after, error: lastError)
                    onChange?(snap)
                    return LoginItemChangeResult(succeeded: false, snapshot: snap)
                }
            } catch {
                let after = service.currentStatus
                let mapped = mapServiceError(error, resultingStatus: after)
                lastError = mapped
                let snap = buildSnapshot(liveStatus: after, error: mapped)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            }
        } else {
            // Unregistering is idempotent when already absent.
            if before == .notRegistered || before == .notFound {
                lastError = nil
                let snap = buildSnapshot(liveStatus: before, error: nil)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: true, snapshot: snap)
            }
            do {
                try service.unregister()
                let after = service.currentStatus
                if after == .notRegistered || after == .notFound {
                    lastError = nil
                    let snap = buildSnapshot(liveStatus: after, error: nil)
                    onChange?(snap)
                    return LoginItemChangeResult(succeeded: true, snapshot: snap)
                }
                lastError = (after == .requiresApproval)
                    ? .requiresApproval
                    : .operationFailed(detail: after.rawValue)
                let snap = buildSnapshot(liveStatus: after, error: lastError)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            } catch {
                let after = service.currentStatus
                let mapped = mapServiceError(error, resultingStatus: after)
                lastError = mapped
                let snap = buildSnapshot(liveStatus: after, error: mapped)
                onChange?(snap)
                return LoginItemChangeResult(succeeded: false, snapshot: snap)
            }
        }
    }

    public func openSystemSettingsLoginItems() {
        assertMainThread()
        service.openSystemSettingsLoginItems()
    }

    /// Quitting the app must NEVER register, unregister, or schedule a respawn.
    public func prepareForQuit() {
        assertMainThread()
    }

    private func buildSnapshot(liveStatus: LoginItemStatus, error: LoginItemError?) -> LoginItemSnapshot {
        // Allowing unregister when already `.enabled` lets users remove a duplicate login item under LaunchAgent management.
        let canToggle = isAppBundle && liveStatus != .notFound && (!isManagedByLaunchAgent || liveStatus == .enabled)
        return LoginItemSnapshot(
            status: liveStatus,
            canToggle: canToggle,
            isManagedByLaunchAgent: isManagedByLaunchAgent,
            lastError: error
        )
    }

    private func mapServiceError(_ error: Error, resultingStatus: LoginItemStatus) -> LoginItemError {
        if resultingStatus == .requiresApproval {
            return .requiresApproval
        }
        if resultingStatus == .notFound {
            return isAppBundle ? .notFound : .requiresAppBundle
        }
        let nsError = error as NSError
        let code = nsError.code
        let detail = "\(nsError.domain)(\(code))"
        if nsError.domain == NSPOSIXErrorDomain && (code == Int(EPERM) || code == Int(EACCES)) {
            return .permissionDenied(detail: detail)
        }
        if nsError.localizedDescription.lowercased().contains("not permitted")
            || nsError.localizedDescription.lowercased().contains("denied") {
            return .permissionDenied(detail: detail)
        }
        return .operationFailed(detail: detail)
    }
}
