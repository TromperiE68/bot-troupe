import CoreGraphics
import Foundation

public enum AgentEventState: String, Codable, Sendable {
    case working
    case waiting
    case blocked
    case failed
    case done
    case idle

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working", "running", "active": self = .working
        case "waiting", "needs-you", "needs_you": self = .waiting
        case "blocked": self = .blocked
        case "failed", "failure", "error": self = .failed
        case "done", "completed", "success", "review": self = .done
        case "idle", "stopped", "clear": self = .idle
        default: return nil
        }
    }
}

public enum BubbleKind: String, Codable, Sendable {
    case tts
    case done
    case waiting
    case failed
    case chat
}

public struct PetBubble: Equatable, Sendable {
    public var text: String
    public var kind: BubbleKind
    public var isFromTTS: Bool
    public var source: String?
    public var ttsDedupKey: String?
    public var createdAt: Double
    public var expiresAt: Double?
    /// Immutable hard deadline (watchdog) after which this bubble MUST be cleared even if TTS keeps polling the same item.
    public var hardExpiresAt: Double
    public var alpha: Double

    public init(
        text: String,
        kind: BubbleKind,
        isFromTTS: Bool,
        source: String? = nil,
        ttsDedupKey: String? = nil,
        createdAt: Double,
        expiresAt: Double? = nil,
        hardExpiresAt: Double? = nil,
        alpha: Double = 1.0
    ) {
        self.text = text
        self.kind = kind
        self.isFromTTS = isFromTTS
        self.source = source
        self.ttsDedupKey = ttsDedupKey
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        let fallbackHard = createdAt + StageStateMachine.maxBubbleHardTTLSec
        self.hardExpiresAt = hardExpiresAt ?? max(expiresAt ?? fallbackHard, createdAt + 1.0)
        self.alpha = alpha
    }

    public var effectiveExpiresAt: Double? {
        if kind == .waiting && !isFromTTS && expiresAt == nil {
            return nil
        }
        if let exp = expiresAt {
            return min(exp, hardExpiresAt)
        }
        return hardExpiresAt
    }
}

public enum SteadyPhase: String, Equatable, Sendable {
    case working
    case waiting
    case failed
    case reviewing
    case duty
    case roaming
}

public enum BotStagePhase: Equatable, Sendable {
    case entering(next: SteadyPhase)
    case working
    case waiting
    case failed
    case reviewing
    case leaving
    case duty
    case roaming

    public var label: String {
        switch self {
        case .entering(let next): return "entering(\(next.rawValue))"
        case .working: return "working"
        case .waiting: return "waiting"
        case .failed: return "failed"
        case .reviewing: return "reviewing"
        case .leaving: return "leaving"
        case .duty: return "duty"
        case .roaming: return "roaming"
        }
    }

    public var steadyEquivalent: SteadyPhase? {
        switch self {
        case .entering(let next): return next
        case .working: return .working
        case .waiting: return .waiting
        case .failed: return .failed
        case .reviewing: return .reviewing
        case .duty: return .duty
        case .roaming: return .roaming
        case .leaving: return nil
        }
    }
}

public struct StageBotState: Equatable, Sendable {
    public let botId: String
    public var displayName: String
    public var accentColorHex: String
    public var phase: BotStagePhase
    /// Relative horizontal center X within the Orca stage width (used when not anchored).
    public var x: Double
    public var targetX: Double
    /// Home slot X when free-roaming so multiple resident pets spread comfortably.
    public var freeHomeX: Double
    /// Persisted user drag placement (global AppKit coordinates). When non-nil, pet roams locally around it.
    public var placement: PetPlacement?
    /// Current global AppKit center X / bottom Y when anchored or dragging.
    public var anchoredX: Double
    public var anchoredTargetX: Double
    public var anchoredY: Double
    public var isDragging: Bool
    public var dragStartedAt: Double?
    public var clickReactionStartedAt: Double?
    public var clickReactionEndsAt: Double?
    public var animation: PetAnimationName
    public var frameIndex: Int
    public var frameElapsed: Double
    public var bubble: PetBubble?
    public var taskStartedAt: Double?
    public var admittedAt: Double
    public var phaseEnteredAt: Double
    public var nextStrollAt: Double
    public var nextDutyWaveAt: Double?
    public var dutyWaveEndsAt: Double?
    public var activeTTSUtterance: TTSUtterance?
    public var pendingMessage: String?
    public var isSimulated: Bool
    public var isResident: Bool
    public var pendingLeaveAfterInteraction: Bool = false

    public var isAnchored: Bool {
        placement != nil
    }

    public func jsonObject(petPackId: String? = nil, screenPosition: CGPoint? = nil) -> [String: Any] {
        var obj: [String: Any] = [
            "bot": botId,
            "display_name": displayName,
            "displayName": displayName,
            "accent_color": accentColorHex,
            "accentColor": accentColorHex,
            "pet_pack_id": petPackId as Any? ?? NSNull(),
            "phase": phase.label,
            "x": (x * 10.0).rounded() / 10.0,
            "target_x": (targetX * 10.0).rounded() / 10.0,
            "anchored": isAnchored,
            "dragging": isDragging,
            "resident": isResident,
            "animation": animation.rawValue,
            "frame_index": frameIndex,
            "bubble_text": bubble?.text as Any? ?? NSNull(),
            "bubble_kind": bubble?.kind.rawValue as Any? ?? NSNull(),
            "bubble_from_tts": bubble?.isFromTTS ?? false,
            "bubble_source": bubble?.source as Any? ?? NSNull(),
            "bubble_alpha": bubble.map { ($0.alpha * 100.0).rounded() / 100.0 } as Any? ?? NSNull()
        ]
        if let placement {
            obj["anchor_x"] = (placement.anchorX * 10.0).rounded() / 10.0
            obj["anchor_y"] = (placement.anchorY * 10.0).rounded() / 10.0
            obj["roam_radius"] = (placement.roamRadius * 10.0).rounded() / 10.0
        } else {
            obj["anchor_x"] = NSNull()
            obj["anchor_y"] = NSNull()
            obj["roam_radius"] = NSNull()
        }
        if let screenPosition {
            obj["screen_x"] = (Double(screenPosition.x) * 10.0).rounded() / 10.0
            obj["screen_y"] = (Double(screenPosition.y) * 10.0).rounded() / 10.0
        }
        return obj
    }
}

public struct PetClickResult: Equatable, Sendable {
    public let botId: String
    public let phrase: String
    public let visualTriggered: Bool
    public let shouldSpeak: Bool
    public let language: StageLanguage
    public let emotion: String
}

public final class StageStateMachine: @unchecked Sendable {
    public static let enterSpeedPtPerSec: Double = 185.0
    public static let leaveSpeedPtPerSec: Double = 195.0
    public static let strollSpeedPtPerSec: Double = 58.0
    public static let bubbleFadeOutSec: Double = 0.6
    public static let failedHoldSec: Double = 5.0
    public static let ttsPostPlayHoldSec: Double = 2.5
    public static let maxReviewHoldSec: Double = 14.0
    public static let maxBubbleHardTTLSec: Double = 14.0
    public static let lateTTSUpgradeWindowSec: Double = 6.0
    public static let clickBubbleDurationSec: Double = 4.2
    public static let clickReactionDurationSec: Double = 1.15
    public static let clickHopDurationSec: Double = 0.42

    public private(set) var config: StageConfig
    public private(set) var stageWidth: Double
    public private(set) var screenFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    public private(set) var bots: [String: StageBotState] = [:]
    public private(set) var placements: [String: PetPlacement] = [:]
    public private(set) var hiddenBots: Set<String> = []
    public let registry: BotRegistry
    public let ttsMatcher: TTSMatcher
    public let clickCooldownGate: ClickCooldownGate
    public let clickPhraseBank: ClickPhraseBank
    public private(set) var focusedBot: String?
    public private(set) var engagedAtByBot: [String: Double] = [:]
    private var hasScopeContext: Bool = false

    private let stateStore: PetStateStore?
    private var frameDurationsProvider: (String, PetAnimationName) -> [Double]
    private var strollCounter: UInt64 = 0

    public init(
        config: StageConfig = .default,
        stageWidth: Double = 960.0,
        registry: BotRegistry = BotRegistry(scanImmediately: false),
        ttsMatcher: TTSMatcher = TTSMatcher(),
        stateStore: PetStateStore? = nil,
        frameDurationsProvider: @escaping (String, PetAnimationName) -> [Double] = { _, anim in
            StageStateMachine.defaultDurations(for: anim)
        }
    ) {
        self.config = config
        self.stageWidth = max(320.0, stageWidth)
        self.registry = registry
        self.ttsMatcher = ttsMatcher
        self.stateStore = stateStore
        self.clickCooldownGate = ClickCooldownGate(perBotCooldownSec: config.clickCooldownSec)
        self.clickPhraseBank = ClickPhraseBank()
        self.frameDurationsProvider = frameDurationsProvider

        if let persisted = stateStore?.load() {
            self.placements = persisted.placements
            self.hiddenBots = Set(persisted.hiddenBots)
        }

        let now = Date().timeIntervalSince1970
        reconcileResidentAndDutyBots(now: now)
    }

    public func setFrameDurationsProvider(_ provider: @escaping (String, PetAnimationName) -> [Double]) {
        self.frameDurationsProvider = provider
    }

    public static func defaultDurations(for animation: PetAnimationName) -> [Double] {
        switch animation {
        case .idle: return [1.1, 0.4, 0.14, 0.14, 0.16, 1.0]
        case .runningRight, .runningLeft: return Array(repeating: 0.11, count: 8)
        case .waving: return [0.18, 0.22, 0.22, 0.22]
        case .jumping: return [0.12, 0.13, 0.19, 0.13, 0.20]
        case .failed: return [0.18, 0.20, 0.24, 0.24, 0.24, 0.22, 0.18, 0.26]
        case .waiting: return [0.32, 0.22, 0.26, 0.26, 0.24, 0.32]
        case .running: return [0.16, 0.15, 0.15, 0.18, 0.15, 0.20]
        case .review: return [0.32, 0.22, 0.34, 0.22, 0.28, 0.32]
        }
    }

    public var isIdle: Bool {
        bots.isEmpty
    }

    public var spriteWidth: Double {
        SlotAllocator.spriteSize(scale: config.spriteScale).width
    }

    public var spriteHeight: Double {
        SlotAllocator.spriteSize(scale: config.spriteScale).height
    }

    public var orderedBots: [StageBotState] {
        bots.values.sorted { lhs, rhs in
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.botId < rhs.botId
        }
    }

    public func updateScreenFrames(_ frames: [CGRect]) {
        guard !frames.isEmpty else { return }
        screenFrames = frames
        // Keep anchored bots inside valid visible screen areas if display layout changed
        for botId in Array(bots.keys) {
            guard var state = bots[botId], let placement = state.placement, !state.isDragging else { continue }
            let clamped = PetGeometry.clampAnchor(
                centerX: placement.anchorX,
                bottomY: placement.anchorY,
                spriteWidth: spriteWidth,
                spriteHeight: spriteHeight,
                screenFrames: screenFrames
            )
            let updatedPlacement = PetPlacement(anchorX: clamped.x, anchorY: clamped.y, roamRadius: placement.roamRadius)
            state.placement = updatedPlacement
            let frame = PetGeometry.bestScreenFrame(for: CGPoint(x: clamped.x, y: clamped.y), frames: screenFrames)
            let range = PetGeometry.anchoredHorizontalRange(
                anchorX: clamped.x,
                roamRadius: updatedPlacement.roamRadius,
                spriteWidth: spriteWidth,
                visibleFrame: frame
            )
            state.anchoredX = min(max(state.anchoredX, range.lo), range.hi)
            state.anchoredTargetX = min(max(state.anchoredTargetX, range.lo), range.hi)
            state.anchoredY = clamped.y
            bots[botId] = state
        }
    }

    public func updateConfig(_ next: StageConfig, now: Double) {
        let oldDuty = config.dutyBot
        let oldShowDiscovered = config.showDiscoveredBots
        config = next
        clickCooldownGate.perBotCooldownSec = next.clickCooldownSec

        // If stage is disabled (e.g. closed via right-click menu or toggle), clear transient TTS/click bubbles
        if !next.enabled {
            clearAllBubbles(now: now)
        }

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let profile = registry.profile(for: botId, config: config)
            state.displayName = profile.displayName
            state.accentColorHex = profile.accentColorHex
            if var placement = state.placement {
                placement.roamRadius = next.roamRadiusPt
                state.placement = placement
                placements[botId] = placement
            }
            bots[botId] = state
        }

        if oldDuty != next.dutyBot {
            if let oldDuty, let state = bots[oldDuty],
               (state.phase == .duty || state.phase == .entering(next: .duty)),
               !shouldBeResident(botId: oldDuty) {
                beginLeaving(for: oldDuty, now: now)
            }
        }

        if oldShowDiscovered != next.showDiscoveredBots {
            if !next.showDiscoveredBots {
                for (botId, state) in bots where state.isResident {
                    if state.phase == .roaming || state.phase == .entering(next: .roaming) {
                        if config.dutyBot == botId {
                            var updated = state
                            updated.isResident = false
                            applySteadyPhase(&updated, next: .duty, now: now)
                            bots[botId] = updated
                        } else {
                            beginLeaving(for: botId, now: now)
                        }
                    }
                }
            }
        }

        reconcileResidentAndDutyBots(now: now)
        if !next.showDiscoveredBots && hasScopeContext {
            dismissIneligibleBots(now: now)
        }
        enforceConcurrencyCap(now: now)
        reclampAllSlots()
    }

    public func updateStageWidth(_ width: Double) {
        let clamped = max(320.0, width)
        guard abs(clamped - stageWidth) >= 1.0 else { return }
        stageWidth = clamped
        reclampAllSlots()
    }

    public func reloadResidents(now: Double) {
        reconcileResidentAndDutyBots(now: now)
    }

    public func isBotEligibleForScope(_ rawBotId: String, now: Double) -> Bool {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return false }
        if config.showDiscoveredBots { return true }
        if config.dutyBot == botId { return true }
        switch config.appearanceScope {
        case .all:
            return true
        case .focused:
            return focusedBot == botId
        case .engaged:
            if focusedBot == botId { return true }
            if let engagedAt = engagedAtByBot[botId], now - engagedAt <= config.engagedWindowSec {
                return true
            }
            return false
        }
    }

    public func activeEngagedBotIds(now: Double) -> [String] {
        var ids = Set<String>()
        if let focusedBot {
            ids.insert(focusedBot)
        }
        for (botId, engagedAt) in engagedAtByBot where now - engagedAt <= config.engagedWindowSec {
            ids.insert(botId)
        }
        return ids.sorted()
    }

    private func pruneExpiredEngagements(now: Double) {
        let window = config.engagedWindowSec
        engagedAtByBot = engagedAtByBot.filter { now - $0.value <= window }
    }

    private func dismissIneligibleBots(now: Double) {
        guard !config.showDiscoveredBots, config.appearanceScope != .all else { return }
        for (botId, state) in bots {
            if state.isSimulated || state.isResident || state.phase == .leaving { continue }
            if config.dutyBot == botId { continue }
            if !isBotEligibleForScope(botId, now: now) {
                beginLeaving(for: botId, now: now)
            }
        }
    }

    public func handleWorkspaceChanged(
        bot rawBotId: String?,
        displayName: String? = nil,
        now: Double = Date().timeIntervalSince1970
    ) {
        hasScopeContext = true
        let nextBot = BotIdNormalizer.normalize(rawBotId)
        let changed = (nextBot != focusedBot)
        if changed, let prev = focusedBot {
            engagedAtByBot[prev] = now
        }
        focusedBot = nextBot
        if let nextBot {
            registry.registerRuntimeBot(id: nextBot, displayName: displayName)
            if changed || engagedAtByBot[nextBot] == nil {
                engagedAtByBot[nextBot] = now
            }
        }
        pruneExpiredEngagements(now: now)
        if config.appearanceScope == .focused {
            dismissIneligibleBots(now: now)
        }
    }

    @discardableResult
    public func handleAgentStatus(
        bot rawBotId: String,
        displayName: String? = nil,
        state: AgentEventState,
        outcome: String? = nil,
        message: String? = nil,
        isSimulated: Bool = false,
        now: Double
    ) -> String? {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return nil }

        if hiddenBots.contains(botId) && !isSimulated {
            return botId
        }

        let effectiveState: AgentEventState
        if state == .done && outcome?.lowercased() == "failure" {
            effectiveState = .failed
        } else {
            effectiveState = state
        }

        // Strict lifecycle gate: never summon an absent/idle bot from standalone `.done` or `.failed` events.
        if (effectiveState == .done || effectiveState == .failed) && !isSimulated {
            guard let existing = bots[botId], Self.isActiveWorkPhase(existing.phase) else {
                return botId
            }
        }

        // Defense-in-depth scope gate when workspace focus/engagement context is synchronized.
        if hasScopeContext && !isSimulated && effectiveState != .idle && bots[botId] == nil {
            if !isBotEligibleForScope(botId, now: now) {
                return botId
            }
        }

        registry.registerRuntimeBot(id: botId, displayName: displayName)

        switch effectiveState {
        case .working:
            enterOrTransition(botId: botId, to: .working, message: nil, isSimulated: isSimulated, now: now)
        case .waiting, .blocked:
            enterOrTransition(botId: botId, to: .waiting, message: message, isSimulated: isSimulated, now: now)
        case .failed:
            enterOrTransition(botId: botId, to: .failed, message: message, isSimulated: isSimulated, now: now)
        case .done:
            enterOrTransition(botId: botId, to: .reviewing, message: message, isSimulated: isSimulated, now: now)
        case .idle:
            if let existing = bots[botId] {
                switch existing.phase {
                case .reviewing, .failed, .leaving:
                    break
                case .duty, .entering(next: .duty), .roaming, .entering(next: .roaming):
                    break
                default:
                    if shouldBeResident(botId: botId) {
                        enterOrTransition(botId: botId, to: .roaming, message: nil, isSimulated: false, now: now)
                    } else if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                        enterOrTransition(botId: botId, to: .duty, message: nil, isSimulated: false, now: now)
                    } else {
                        beginLeaving(for: botId, now: now)
                    }
                }
            }
        }
        reconcileResidentAndDutyBots(now: now)
        return botId
    }

    public func handleSync(
        entries: [(bot: String, displayName: String?, state: AgentEventState, message: String?)],
        focusedBot rawFocused: String? = nil,
        focusedBotProvided: Bool = false,
        engagedBots: [String: Double]? = nil,
        now: Double
    ) {
        if focusedBotProvided {
            hasScopeContext = true
            let nextFocused = BotIdNormalizer.normalize(rawFocused)
            if nextFocused != focusedBot {
                if let prev = focusedBot {
                    engagedAtByBot[prev] = max(engagedAtByBot[prev] ?? 0, now)
                }
                focusedBot = nextFocused
                if let nextFocused, engagedAtByBot[nextFocused] == nil {
                    engagedAtByBot[nextFocused] = now
                }
            }
        } else if let normalizedFocus = BotIdNormalizer.normalize(rawFocused) {
            hasScopeContext = true
            focusedBot = normalizedFocus
            if engagedAtByBot[normalizedFocus] == nil {
                engagedAtByBot[normalizedFocus] = now
            }
        }

        if let engagedBots {
            hasScopeContext = true
            var merged: [String: Double] = [:]
            for (rawId, ts) in engagedBots {
                guard let botId = BotIdNormalizer.normalize(rawId), ts.isFinite else { continue }
                if now - ts <= config.engagedWindowSec {
                    merged[botId] = max(merged[botId] ?? 0, ts)
                }
            }
            // Preserve newer direct Swift-side user interactions (drag/click) within the engagement window
            for (botId, localTs) in engagedAtByBot where now - localTs <= config.engagedWindowSec {
                if let syncedTs = merged[botId] {
                    merged[botId] = max(syncedTs, localTs)
                } else if localTs > now - min(config.engagedWindowSec, 60.0), bots[botId] != nil {
                    merged[botId] = localTs
                }
            }
            engagedAtByBot = merged
        }
        pruneExpiredEngagements(now: now)

        var activeMap: [String: (AgentEventState, String?, String?)] = [:]
        for entry in entries {
            guard let botId = BotIdNormalizer.normalize(entry.bot) else { continue }
            registry.registerRuntimeBot(id: botId, displayName: entry.displayName)
            activeMap[botId] = (entry.state, entry.message, entry.displayName)
        }

        for (botId, (state, message, displayName)) in activeMap {
            switch state {
            case .working, .waiting, .blocked, .failed:
                handleAgentStatus(bot: botId, displayName: displayName, state: state, message: message, now: now)
            case .done:
                if let existing = bots[botId],
                   existing.phase == .working || existing.phase == .waiting ||
                   existing.phase == .entering(next: .working) || existing.phase == .entering(next: .waiting) {
                    handleAgentStatus(bot: botId, displayName: displayName, state: .done, message: message, now: now)
                }
            case .idle:
                break
            }
        }

        for (botId, existing) in bots {
            if existing.isSimulated { continue }
            let syncedState = activeMap[botId]?.0
            let isStillBusy = syncedState == .working || syncedState == .waiting || syncedState == .blocked
            if !isStillBusy {
                switch existing.phase {
                case .working, .entering(next: .working), .waiting, .entering(next: .waiting):
                    // Never fabricate a `.done` ("finished") bubble from periodic sync reconciliation:
                    // genuine completions arrive via live `agent.status.changed`; omission from `sync`
                    // occurs on cancellation, scope expiry, or plugin reload and must exit quietly.
                    if shouldBeResident(botId: botId) {
                        enterOrTransition(botId: botId, to: .roaming, message: nil, isSimulated: false, now: now)
                    } else if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                        enterOrTransition(botId: botId, to: .duty, message: nil, isSimulated: false, now: now)
                    } else {
                        beginLeaving(for: botId, now: now)
                    }
                default:
                    break
                }
            }
        }
        if hasScopeContext {
            dismissIneligibleBots(now: now)
        }
        reconcileResidentAndDutyBots(now: now)
    }

    public func handleTTSStatus(_ payload: TTSStatusPayload, now: Double) {
        ttsMatcher.ingest(status: payload, now: now)
        syncTTSIntoActiveBots(now: now)
        enforceAllBubbles(now: now)
    }

    public func handleTTSOffline(now: Double) {
        ttsMatcher.markOffline(now: now)
        enforceAllBubbles(now: now)
    }

    @discardableResult
    public func handleExternalBubble(
        bot rawBotId: String,
        displayName: String? = nil,
        text: String,
        source: String = "tts",
        groupId: String? = nil,
        playing: Bool = false,
        durationSec: Double? = nil,
        summonIfAbsent: Bool = true,
        forceSummon: Bool = false,
        isSimulated: Bool = false,
        now: Double
    ) -> TTSUtterance? {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return nil }
        registry.registerRuntimeBot(id: botId, displayName: displayName)
        if hiddenBots.contains(botId) && !isSimulated {
            return nil
        }

        let hold = min(Self.maxBubbleHardTTLSec, StageConfig.clampBubbleDuration(durationSec ?? config.bubbleDurationSec))
        guard let utt = ttsMatcher.ingestBubble(
            botId: botId,
            text: text,
            source: source,
            groupId: groupId,
            playing: playing,
            durationSec: hold,
            now: now
        ) else {
            return nil
        }

        let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
        let hardEnd = min(firstSeen + Self.maxBubbleHardTTLSec, now + Self.maxBubbleHardTTLSec)

        if var state = bots[botId] {
            state.pendingLeaveAfterInteraction = false
            state.activeTTSUtterance = utt
            state.bubble = PetBubble(
                text: utt.text,
                kind: .tts,
                isFromTTS: true,
                source: utt.source,
                ttsDedupKey: utt.dedupKey,
                createdAt: now,
                expiresAt: min(now + hold, hardEnd),
                hardExpiresAt: hardEnd,
                alpha: 1.0
            )
            bots[botId] = state
        } else if summonIfAbsent && (isSimulated || forceSummon || isBotEligibleForScope(botId, now: now)) {
            enterOrTransition(botId: botId, to: .reviewing, message: utt.text, isSimulated: isSimulated, now: now)
            if var state = bots[botId], var bubble = state.bubble {
                bubble.expiresAt = min(now + hold, hardEnd)
                bubble.hardExpiresAt = hardEnd
                state.bubble = bubble
                bots[botId] = state
            }
        }
        return utt
    }

    // MARK: - Interactive Drag, Click & Context Menu Actions

    public func beginDrag(botId: String, screenCenterX: Double, screenBottomY: Double, now: Double) {
        guard var state = bots[botId] else { return }
        engagedAtByBot[botId] = now
        // If this bot was already walking off when grabbed, restore to a calm steady state until drop
        if state.phase == .leaving {
            state.phase = .reviewing
            state.pendingLeaveAfterInteraction = true
        }
        state.isDragging = true
        state.dragStartedAt = now
        state.anchoredX = screenCenterX
        state.anchoredTargetX = screenCenterX
        state.anchoredY = screenBottomY
        state.clickReactionStartedAt = nil
        state.clickReactionEndsAt = nil
        setAnimation(&state, .jumping)
        bots[botId] = state
    }

    public func updateDrag(botId: String, screenCenterX: Double, screenBottomY: Double) {
        guard var state = bots[botId], state.isDragging else { return }
        let clamped = PetGeometry.clampAnchor(
            centerX: screenCenterX,
            bottomY: screenBottomY,
            spriteWidth: spriteWidth,
            spriteHeight: spriteHeight,
            screenFrames: screenFrames
        )
        state.anchoredX = clamped.x
        state.anchoredTargetX = clamped.x
        state.anchoredY = clamped.y
        bots[botId] = state
    }

    public func endDrag(botId: String, screenCenterX: Double, screenBottomY: Double, now: Double) {
        guard var state = bots[botId] else { return }
        engagedAtByBot[botId] = now
        let clamped = PetGeometry.clampAnchor(
            centerX: screenCenterX,
            bottomY: screenBottomY,
            spriteWidth: spriteWidth,
            spriteHeight: spriteHeight,
            screenFrames: screenFrames
        )
        let placement = PetPlacement(
            anchorX: clamped.x,
            anchorY: clamped.y,
            roamRadius: config.roamRadiusPt
        )
        placements[botId] = placement
        state.isDragging = false
        state.dragStartedAt = nil
        state.placement = placement
        state.anchoredX = clamped.x
        state.anchoredTargetX = clamped.x
        state.anchoredY = clamped.y
        state.nextStrollAt = now + nextStrollPauseSec(for: botId)
        if state.phase == .roaming || state.phase == .duty {
            setAnimation(&state, .idle)
        } else if state.phase == .working {
            setAnimation(&state, .running)
        }
        bots[botId] = state
        persistState()
    }

    @discardableResult
    public func handlePetClicked(botId rawBotId: String, now: Double) -> PetClickResult? {
        guard let botId = BotIdNormalizer.normalize(rawBotId),
              var state = bots[botId],
              !state.isDragging else {
            return nil
        }
        engagedAtByBot[botId] = now

        let phrase = clickPhraseBank.nextPhrase(for: botId, config: config)
        let allowVisual = clickCooldownGate.allowVisualReaction(botId: botId, now: now)
        let allowSpeech = config.ttsSpeakEnabled && clickCooldownGate.allowSpeech(botId: botId, now: now)

        if allowVisual {
            state.clickReactionStartedAt = now
            state.clickReactionEndsAt = now + Self.clickReactionDurationSec
            setAnimation(&state, .jumping)
            let exp = now + Self.clickBubbleDurationSec
            state.bubble = PetBubble(
                text: phrase,
                kind: .chat,
                isFromTTS: false,
                source: "pet-click",
                ttsDedupKey: nil,
                createdAt: now,
                expiresAt: exp,
                hardExpiresAt: exp,
                alpha: 1.0
            )
            // Keep pet briefly paused while showing click reaction, then resume strolling naturally
            state.nextStrollAt = max(state.nextStrollAt, now + 2.0)
            bots[botId] = state
        }

        return PetClickResult(
            botId: botId,
            phrase: phrase,
            visualTriggered: allowVisual,
            shouldSpeak: allowSpeech,
            language: config.language,
            emotion: config.ttsSpeakEmotion
        )
    }

    public func setFreeRoam(botId rawBotId: String, now: Double) {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return }
        placements.removeValue(forKey: botId)
        if var state = bots[botId] {
            state.placement = nil
            state.isDragging = false
            let slot = SlotAllocator.allocateSlot(
                for: botId,
                occupied: occupiedFreeTargets(excluding: botId),
                stageWidth: stageWidth,
                spriteWidth: spriteWidth
            )
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + 1.2
            bots[botId] = state
        }
        persistState()
    }

    public func hideBot(botId rawBotId: String, now: Double) {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return }
        hiddenBots.insert(botId)
        if let state = bots[botId], let utt = state.activeTTSUtterance {
            ttsMatcher.markConsumed(utt, now: now)
        }
        bots.removeValue(forKey: botId)
        persistState()
    }

    public func unhideBot(botId rawBotId: String, now: Double) {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return }
        hiddenBots.remove(botId)
        persistState()
        reconcileResidentAndDutyBots(now: now)
    }

    public func resetPositions(now: Double) {
        placements.removeAll()
        hiddenBots.removeAll()
        persistState()

        // Reset existing bots back to non-overlapping free-roam slots
        var occupied: [String: Double] = [:]
        for botId in bots.keys.sorted() {
            guard var state = bots[botId] else { continue }
            state.placement = nil
            state.isDragging = false
            let slot = SlotAllocator.allocateSlot(
                for: botId,
                occupied: occupied,
                stageWidth: stageWidth,
                spriteWidth: spriteWidth
            )
            occupied[botId] = slot
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
            bots[botId] = state
        }

        reconcileResidentAndDutyBots(now: now)
    }

    public func clearAllBubbles(now: Double) {
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            if let key = state.bubble?.ttsDedupKey {
                ttsMatcher.markConsumedKey(key, now: now)
            }
            if let utt = state.activeTTSUtterance {
                ttsMatcher.markConsumed(utt, now: now)
            }
            state.bubble = nil
            state.activeTTSUtterance = nil
            state.clickReactionStartedAt = nil
            state.clickReactionEndsAt = nil
            if state.phase == .reviewing {
                if state.isResident {
                    applySteadyPhase(&state, next: .roaming, now: now)
                } else if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                    applySteadyPhase(&state, next: .duty, now: now)
                } else {
                    startLeaving(&state, now: now)
                }
            }
            bots[botId] = state
        }
    }

    public func clearAll(now: Double) {
        bots.removeAll()
        ttsMatcher.clearAll()
        reconcileResidentAndDutyBots(now: now)
    }

    public func simulateDemo(now: Double) {
        bots.removeAll()
        let demoList = registry.demoProfiles(config: config)
        guard !demoList.isEmpty else { return }

        let first = demoList[0]
        handleAgentStatus(bot: first.id, displayName: first.displayName, state: .working, isSimulated: true, now: now)

        if demoList.count >= 2 {
            let second = demoList[1]
            let speechText = config.language == .zh
                ? "测试都过了，可以看看结果。"
                : "Build finished and tests are green."
            handleExternalBubble(
                bot: second.id,
                displayName: second.displayName,
                text: speechText,
                source: "tts",
                groupId: "demo-\(second.id)-\(Int(now * 1000))",
                playing: false,
                durationSec: config.bubbleDurationSec,
                summonIfAbsent: false,
                isSimulated: true,
                now: now
            )
            handleAgentStatus(bot: second.id, displayName: second.displayName, state: .done, isSimulated: true, now: now)
        }

        if demoList.count >= 3 {
            let third = demoList[2]
            handleAgentStatus(bot: third.id, displayName: third.displayName, state: .done, isSimulated: true, now: now)
        }
    }

    // MARK: - Main Simulation Tick

    @discardableResult
    public func tick(dt: Double, now: Double) -> Bool {
        let safeDt = min(max(dt, 0.0), 0.2)
        ttsMatcher.prune(now: now)
        if hasScopeContext && !config.showDiscoveredBots && config.appearanceScope != .all {
            pruneExpiredEngagements(now: now)
            dismissIneligibleBots(now: now)
        }

        var toRemove: [String] = []

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }

            // 1. Enforce hard bubble TTL & TTS self-healing across EVERY phase
            let bubbleExpired = enforceBubbleLifecycle(&state, now: now)

            // 2. While dragged, hold lifted pose and keep animation ticking smoothly
            if state.isDragging {
                setAnimation(&state, .jumping)
                advanceAnimationFrame(&state, dt: safeDt)
                bots[botId] = state
                continue
            }

            // 3. Handle temporary click reaction burst (never freezes movement permanently)
            var inClickReaction = false
            if let reactionEnd = state.clickReactionEndsAt {
                if now >= reactionEnd {
                    state.clickReactionStartedAt = nil
                    state.clickReactionEndsAt = nil
                } else {
                    inClickReaction = true
                    let elapsed = now - (state.clickReactionStartedAt ?? now)
                    setAnimation(&state, elapsed < Self.clickHopDurationSec ? .jumping : .waving)
                }
            }

            // 3.5. Resume deferred exit once drag & click interaction naturally finish
            if state.pendingLeaveAfterInteraction && !isUserInteractingWithBot(state, now: now) {
                switch state.phase {
                case .working, .waiting, .leaving:
                    state.pendingLeaveAfterInteraction = false
                default:
                    if shouldBeResident(botId: botId) {
                        state.pendingLeaveAfterInteraction = false
                        applySteadyPhase(&state, next: .roaming, now: now)
                    } else if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                        state.pendingLeaveAfterInteraction = false
                        applySteadyPhase(&state, next: .duty, now: now)
                    } else {
                        startLeaving(&state, now: now)
                    }
                }
            }

            // 4. Phase progression & strolling
            switch state.phase {
            case .entering(let next):
                if state.isAnchored {
                    applySteadyPhase(&state, next: next, now: now)
                } else {
                    let dx = state.targetX - state.x
                    let step = Self.enterSpeedPtPerSec * safeDt
                    if abs(dx) <= step {
                        state.x = state.targetX
                        applySteadyPhase(&state, next: next, now: now)
                    } else {
                        state.x += (dx > 0 ? step : -step)
                        if !inClickReaction {
                            setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
                        }
                    }
                }

            case .working:
                if state.isAnchored {
                    tickAnchoredLocalStroll(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, restAnimation: .running)
                } else if !inClickReaction {
                    setAnimation(&state, .running)
                }

            case .waiting:
                if !inClickReaction {
                    setAnimation(&state, .waiting)
                }

            case .failed:
                if !inClickReaction {
                    setAnimation(&state, .failed)
                }
                let failedDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= Self.failedHoldSec))
                if failedDone {
                    finishTransientPhase(&state, now: now)
                }

            case .reviewing:
                if !inClickReaction {
                    setAnimation(&state, .review)
                }
                let reviewDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= config.bubbleDurationSec))
                if reviewDone {
                    finishTransientPhase(&state, now: now)
                }

            case .leaving:
                state.bubble = nil
                if state.isAnchored {
                    let dx = state.anchoredTargetX - state.anchoredX
                    let step = Self.leaveSpeedPtPerSec * safeDt
                    if abs(dx) <= step {
                        toRemove.append(botId)
                        continue
                    } else {
                        state.anchoredX += (dx > 0 ? step : -step)
                        setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
                    }
                } else {
                    let dx = state.targetX - state.x
                    let step = Self.leaveSpeedPtPerSec * safeDt
                    if abs(dx) <= step {
                        toRemove.append(botId)
                        continue
                    } else {
                        state.x += (dx > 0 ? step : -step)
                        setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
                    }
                }

            case .duty:
                tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: state.isAnchored)

            case .roaming:
                tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: true)
            }

            advanceAnimationFrame(&state, dt: safeDt)
            bots[botId] = state
        }

        for botId in toRemove {
            bots.removeValue(forKey: botId)
        }

        if !toRemove.isEmpty {
            reconcileResidentAndDutyBots(now: now)
        }

        return !bots.isEmpty
    }

    // MARK: - Bubble Watchdog & Self-Healing

    private func enforceAllBubbles(now: Double) {
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let expired = enforceBubbleLifecycle(&state, now: now)
            if expired && (state.phase == .reviewing || state.phase == .failed) {
                finishTransientPhase(&state, now: now)
            }
            bots[botId] = state
        }
    }

    /// Enforces hard TTL and TTS stop/disconnect self-healing on a bot's bubble.
    /// Returns `true` if a bubble just expired and was cleared on this tick.
    @discardableResult
    private func enforceBubbleLifecycle(_ state: inout StageBotState, now: Double) -> Bool {
        guard var bubble = state.bubble else { return false }

        if bubble.isFromTTS {
            let stillPlaying = ttsMatcher.isPlaying(botId: state.botId, now: now)
            if stillPlaying {
                // Allow gentle extension ONLY up to immutable hardExpiresAt
                let extended = min(bubble.hardExpiresAt, now + Self.ttsPostPlayHoldSec)
                if let cur = bubble.expiresAt {
                    bubble.expiresAt = min(bubble.hardExpiresAt, max(cur, extended))
                } else {
                    bubble.expiresAt = extended
                }
            } else {
                // TTS stopped, errored, or disconnected -> guarantee timely fade-out (NEVER stays nil!)
                let stopDeadline = min(bubble.hardExpiresAt, now + Self.ttsPostPlayHoldSec)
                if let cur = bubble.expiresAt {
                    bubble.expiresAt = min(cur, stopDeadline)
                } else {
                    bubble.expiresAt = stopDeadline
                }
            }
        } else if bubble.kind != .waiting && bubble.expiresAt == nil {
            bubble.expiresAt = bubble.hardExpiresAt
        }

        guard let effectiveExpiry = bubble.effectiveExpiresAt else {
            bubble.alpha = 1.0
            state.bubble = bubble
            return false
        }

        let remaining = effectiveExpiry - now
        if remaining <= 0.0 {
            if let key = bubble.ttsDedupKey {
                ttsMatcher.markConsumedKey(key, now: now)
            }
            if let utt = state.activeTTSUtterance {
                ttsMatcher.markConsumed(utt, now: now)
            }
            state.bubble = nil
            state.activeTTSUtterance = nil
            return true
        }

        if remaining <= Self.bubbleFadeOutSec {
            bubble.alpha = max(0.0, min(1.0, remaining / Self.bubbleFadeOutSec))
        } else {
            bubble.alpha = 1.0
        }
        state.bubble = bubble
        return false
    }

    // MARK: - Stroll & Animation Helpers

    private func tickGentleStrollOrWave(
        _ state: inout StageBotState,
        dt: Double,
        now: Double,
        inClickReaction: Bool,
        allowStroll: Bool
    ) {
        if allowStroll {
            if let placement = state.placement {
                let frame = PetGeometry.bestScreenFrame(for: CGPoint(x: placement.anchorX, y: placement.anchorY), frames: screenFrames)
                let range = PetGeometry.anchoredHorizontalRange(
                    anchorX: placement.anchorX,
                    roamRadius: placement.roamRadius,
                    spriteWidth: spriteWidth,
                    visibleFrame: frame
                )
                state.anchoredTargetX = min(max(state.anchoredTargetX, range.lo), range.hi)
                let dx = state.anchoredTargetX - state.anchoredX
                let step = Self.strollSpeedPtPerSec * dt
                if state.nextStrollAt - now > 30.0 {
                    state.nextStrollAt = now + 1.5
                }
                if abs(dx) > 1.0 && !inClickReaction {
                    if abs(dx) <= step {
                        state.anchoredX = state.anchoredTargetX
                        state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                        setAnimation(&state, .idle)
                    } else {
                        state.anchoredX += (dx > 0 ? step : -step)
                        setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
                    }
                    return
                } else if now >= state.nextStrollAt && !inClickReaction && (range.hi - range.lo) >= 16.0 {
                    state.anchoredTargetX = pickNextStrollTarget(
                        current: state.anchoredX,
                        lo: range.lo,
                        hi: range.hi,
                        botId: state.botId
                    )
                    state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                    return
                }
            } else {
                let bounds = SlotAllocator.horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
                let localLo = max(bounds.lo, state.freeHomeX - min(config.roamRadiusPt, 68.0))
                let localHi = min(bounds.hi, state.freeHomeX + min(config.roamRadiusPt, 68.0))
                state.targetX = min(max(state.targetX, localLo), max(localLo, localHi))
                let dx = state.targetX - state.x
                let step = Self.strollSpeedPtPerSec * dt
                if state.nextStrollAt - now > 30.0 {
                    state.nextStrollAt = now + 1.5
                }
                if abs(dx) > 1.0 && !inClickReaction {
                    if abs(dx) <= step {
                        state.x = state.targetX
                        state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                        setAnimation(&state, .idle)
                    } else {
                        state.x += (dx > 0 ? step : -step)
                        setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
                    }
                    return
                } else if now >= state.nextStrollAt && !inClickReaction && (localHi - localLo) >= 16.0 {
                    state.targetX = pickNextStrollTarget(
                        current: state.x,
                        lo: localLo,
                        hi: localHi,
                        botId: state.botId
                    )
                    state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                    return
                }
            }
        }

        if inClickReaction { return }

        if let waveEnd = state.dutyWaveEndsAt {
            if now >= waveEnd {
                state.dutyWaveEndsAt = nil
                state.nextDutyWaveAt = now + 22.0
                setAnimation(&state, .idle)
            } else {
                setAnimation(&state, .waving)
            }
        } else {
            setAnimation(&state, .idle)
            if let nextWave = state.nextDutyWaveAt, now >= nextWave {
                state.dutyWaveEndsAt = now + 1.15
                setAnimation(&state, .waving)
            }
        }
    }

    private func pickNextStrollTarget(current: Double, lo: Double, hi: Double, botId: String) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(botId)|stroll|\(strollCounter)")
        let frac = Double(hash % 1000) / 999.0
        var candidate = lo + (hi - lo) * frac
        if abs(candidate - current) < 14.0 {
            let mid = (lo + hi) * 0.5
            candidate = (current <= mid) ? hi : lo
        }
        return candidate.rounded()
    }

    private func nextStrollPauseSec(for botId: String) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(botId)|pause|\(strollCounter)")
        return 3.0 + Double(hash % 45) / 10.0 // 3.0s – 7.4s
    }

    private func advanceAnimationFrame(_ state: inout StageBotState, dt: Double) {
        let durations = frameDurationsProvider(state.botId, state.animation)
        guard !durations.isEmpty else { return }
        state.frameElapsed += dt
        var safety = 0
        while safety < 8 {
            let idx = state.frameIndex % durations.count
            let dur = max(0.03, durations[idx])
            if state.frameElapsed >= dur {
                state.frameElapsed -= dur
                state.frameIndex = (idx + 1) % durations.count
                safety += 1
            } else {
                break
            }
        }
    }

    private func tickAnchoredLocalStroll(
        _ state: inout StageBotState,
        dt: Double,
        now: Double,
        inClickReaction: Bool,
        restAnimation: PetAnimationName
    ) {
        guard let placement = state.placement else {
            if !inClickReaction {
                setAnimation(&state, restAnimation)
            }
            return
        }
        let frame = PetGeometry.bestScreenFrame(for: CGPoint(x: placement.anchorX, y: placement.anchorY), frames: screenFrames)
        let range = PetGeometry.anchoredHorizontalRange(
            anchorX: placement.anchorX,
            roamRadius: placement.roamRadius,
            spriteWidth: spriteWidth,
            visibleFrame: frame
        )
        state.anchoredTargetX = min(max(state.anchoredTargetX, range.lo), range.hi)
        let dx = state.anchoredTargetX - state.anchoredX
        let step = Self.strollSpeedPtPerSec * dt
        if state.nextStrollAt - now > 30.0 {
            state.nextStrollAt = now + 1.5
        }
        if abs(dx) > 1.0 && !inClickReaction {
            if abs(dx) <= step {
                state.anchoredX = state.anchoredTargetX
                state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                setAnimation(&state, restAnimation)
            } else {
                state.anchoredX += (dx > 0 ? step : -step)
                setAnimation(&state, dx > 0 ? .runningRight : .runningLeft)
            }
            return
        } else if now >= state.nextStrollAt && !inClickReaction && (range.hi - range.lo) >= 16.0 {
            state.anchoredTargetX = pickNextStrollTarget(
                current: state.anchoredX,
                lo: range.lo,
                hi: range.hi,
                botId: state.botId
            )
            state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
            return
        }
        if !inClickReaction {
            setAnimation(&state, restAnimation)
        }
    }

    private func isUserInteractingWithBot(_ state: StageBotState, now: Double) -> Bool {
        if state.isDragging { return true }
        if let reactionEnd = state.clickReactionEndsAt, now < reactionEnd { return true }
        if let bubble = state.bubble, bubble.source == "pet-click" { return true }
        return false
    }

    private func finishTransientPhase(_ state: inout StageBotState, now: Double) {
        if isUserInteractingWithBot(state, now: now) {
            state.pendingLeaveAfterInteraction = true
            return
        }
        if let utt = state.activeTTSUtterance {
            ttsMatcher.markConsumed(utt, now: now)
        }
        state.bubble = nil
        state.activeTTSUtterance = nil
        if shouldBeResident(botId: state.botId) {
            state.isResident = true
            state.pendingLeaveAfterInteraction = false
            applySteadyPhase(&state, next: .roaming, now: now)
        } else if config.dutyBot == state.botId && !hasNonDutyActiveBots(excluding: state.botId) {
            state.pendingLeaveAfterInteraction = false
            applySteadyPhase(&state, next: .duty, now: now)
        } else {
            startLeaving(&state, now: now)
        }
    }

    // MARK: - Internal Helpers

    private func shouldBeResident(botId: String) -> Bool {
        guard config.showDiscoveredBots, !hiddenBots.contains(botId) else { return false }
        return registry.discoveredProfiles(config: config).contains { $0.id == botId }
    }

    private func occupiedFreeTargets(excluding: String? = nil) -> [String: Double] {
        var map: [String: Double] = [:]
        for (botId, state) in bots {
            if botId == excluding { continue }
            if state.phase == .leaving || state.isAnchored { continue }
            map[botId] = state.freeHomeX
        }
        return map
    }

    private func hasNonDutyActiveBots(excluding: String? = nil) -> Bool {
        for (botId, state) in bots {
            if botId == excluding { continue }
            switch state.phase {
            case .duty, .entering(next: .duty), .roaming, .entering(next: .roaming), .leaving:
                continue
            default:
                return true
            }
        }
        return false
    }

    private func reconcileResidentAndDutyBots(now: Double) {
        if config.showDiscoveredBots {
            let discovered = registry.discoveredProfiles(config: config)
            for profile in discovered {
                guard !hiddenBots.contains(profile.id) else { continue }
                if var existing = bots[profile.id] {
                    existing.isResident = true
                    if existing.phase == .leaving {
                        let newSlot = SlotAllocator.allocateSlot(
                            for: profile.id,
                            occupied: occupiedFreeTargets(excluding: profile.id),
                            stageWidth: stageWidth,
                            spriteWidth: spriteWidth
                        )
                        existing.freeHomeX = newSlot
                        existing.targetX = newSlot
                        existing.phase = .entering(next: .roaming)
                        existing.phaseEnteredAt = now
                        let anim: PetAnimationName = newSlot >= existing.x ? .runningRight : .runningLeft
                        setAnimation(&existing, anim)
                    }
                    bots[profile.id] = existing
                } else {
                    spawnResidentBot(profile: profile, now: now)
                }
            }
        }

        if let dutyId = config.dutyBot, !hiddenBots.contains(dutyId), bots.isEmpty {
            enterOrTransition(botId: dutyId, to: .duty, message: nil, isSimulated: false, now: now)
        }
    }

    private func spawnResidentBot(profile: BotProfile, now: Double) {
        let placement = placements[profile.id]
        let slot = SlotAllocator.allocateSlot(
            for: profile.id,
            occupied: occupiedFreeTargets(),
            stageWidth: stageWidth,
            spriteWidth: spriteWidth
        )
        let anchorX = placement?.anchorX ?? 0.0
        let anchorY = placement?.anchorY ?? 0.0
        let initialPause = nextStrollPauseSec(for: profile.id)
        let botState = StageBotState(
            botId: profile.id,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: .roaming,
            x: slot,
            targetX: slot,
            freeHomeX: slot,
            placement: placement,
            anchoredX: anchorX,
            anchoredTargetX: anchorX,
            anchoredY: anchorY,
            isDragging: false,
            dragStartedAt: nil,
            clickReactionStartedAt: nil,
            clickReactionEndsAt: nil,
            animation: .idle,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            taskStartedAt: nil,
            admittedAt: now,
            phaseEnteredAt: now,
            nextStrollAt: now + initialPause,
            nextDutyWaveAt: now + 15.0 + Double(StableHash.fnv1a64(profile.id) % 15),
            dutyWaveEndsAt: nil,
            activeTTSUtterance: nil,
            pendingMessage: nil,
            isSimulated: false,
            isResident: true
        )
        bots[profile.id] = botState
    }

    private static func isActiveWorkPhase(_ phase: BotStagePhase) -> Bool {
        switch phase {
        case .working, .entering(next: .working), .waiting, .entering(next: .waiting):
            return true
        default:
            return false
        }
    }

    private func concurrencyPriority(botId: String, state: StageBotState?, isSimulated: Bool, now: Double) -> Int {
        if let focused = focusedBot, focused == botId {
            return 4
        }
        if state?.isDragging == true {
            return 3
        }
        if let state, isUserInteractingWithBot(state, now: now) {
            return 3
        }
        if ttsMatcher.isPlaying(botId: botId, now: now) || state?.bubble?.isFromTTS == true {
            return 3
        }
        if config.dutyBot == botId || isSimulated || state?.isSimulated == true {
            return 2
        }
        return 1
    }

    private func pickEvictionCandidate(excluding excludedBotId: String?, now: Double) -> (botId: String, priority: Int)? {
        var candidates: [(botId: String, priority: Int, isBusy: Bool, admittedAt: Double)] = []
        for (id, state) in bots {
            if id == excludedBotId { continue }
            if state.phase == .leaving { continue }
            if isUserInteractingWithBot(state, now: now) { continue }
            let prio = concurrencyPriority(botId: id, state: state, isSimulated: state.isSimulated, now: now)
            let isBusy = Self.isActiveWorkPhase(state.phase)
            candidates.append((botId: id, priority: prio, isBusy: isBusy, admittedAt: state.admittedAt))
        }
        candidates.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.isBusy != rhs.isBusy { return !lhs.isBusy && rhs.isBusy }
            if lhs.admittedAt != rhs.admittedAt { return lhs.admittedAt > rhs.admittedAt }
            return lhs.botId > rhs.botId
        }
        guard let first = candidates.first else { return nil }
        return (first.botId, first.priority)
    }

    private func canAdmitUnderConcurrencyCap(botId: String, isSimulated: Bool, now: Double) -> Bool {
        guard !config.showDiscoveredBots, !isSimulated else { return true }
        let activeCount = bots.values.filter { $0.botId != botId && $0.phase != .leaving }.count
        let cap = StageConfig.clampMaxConcurrentPets(config.maxConcurrentPets)
        if activeCount < cap {
            return true
        }
        let incomingPriority = concurrencyPriority(botId: botId, state: nil, isSimulated: isSimulated, now: now)
        guard let victim = pickEvictionCandidate(excluding: botId, now: now) else {
            return false
        }
        guard incomingPriority > victim.priority else {
            return false
        }
        beginLeaving(for: victim.botId, now: now)
        return true
    }

    private func enforceConcurrencyCap(now: Double) {
        guard !config.showDiscoveredBots else { return }
        let cap = StageConfig.clampMaxConcurrentPets(config.maxConcurrentPets)
        while bots.values.filter({ $0.phase != .leaving }).count > cap {
            guard let victim = pickEvictionCandidate(excluding: nil, now: now) else {
                break
            }
            beginLeaving(for: victim.botId, now: now)
        }
    }

    private func enterOrTransition(botId: String, to target: SteadyPhase, message: String?, isSimulated: Bool, now: Double) {
        let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMsg = (cleanMsg?.isEmpty == false) ? cleanMsg : nil
        let profile = registry.profile(for: botId, config: config)

        if var existing = bots[botId] {
            if existing.phase == .leaving && !canAdmitUnderConcurrencyCap(botId: botId, isSimulated: isSimulated, now: now) {
                return
            }
            existing.displayName = profile.displayName
            existing.accentColorHex = profile.accentColorHex
            existing.pendingMessage = effectiveMsg
            existing.isSimulated = isSimulated
            existing.pendingLeaveAfterInteraction = false
            if target == .working && existing.taskStartedAt == nil {
                existing.taskStartedAt = now
            } else if target == .working && existing.phase != .working && existing.phase != .entering(next: .working) {
                existing.taskStartedAt = now
                if !ttsMatcher.isPlaying(botId: botId, now: now) {
                    existing.bubble = nil
                    existing.activeTTSUtterance = nil
                }
            }

            switch existing.phase {
            case .leaving:
                let newSlot = SlotAllocator.allocateSlot(
                    for: botId,
                    occupied: occupiedFreeTargets(excluding: botId),
                    stageWidth: stageWidth,
                    spriteWidth: spriteWidth
                )
                existing.freeHomeX = newSlot
                existing.targetX = newSlot
                existing.admittedAt = now
                existing.phase = .entering(next: target)
                existing.phaseEnteredAt = now
                let anim: PetAnimationName = newSlot >= existing.x ? .runningRight : .runningLeft
                setAnimation(&existing, anim)
                bots[botId] = existing

            case .entering:
                existing.phase = .entering(next: target)
                bots[botId] = existing

            default:
                applySteadyPhase(&existing, next: target, now: now)
                bots[botId] = existing
            }
            return
        }

        guard canAdmitUnderConcurrencyCap(botId: botId, isSimulated: isSimulated, now: now) else {
            return
        }

        let targetX = SlotAllocator.allocateSlot(
            for: botId,
            occupied: occupiedFreeTargets(),
            stageWidth: stageWidth,
            spriteWidth: spriteWidth
        )
        let rawPlacement = placements[botId]
        let placement: PetPlacement? = rawPlacement.map { p in
            let clamped = PetGeometry.clampAnchor(
                centerX: p.anchorX,
                bottomY: p.anchorY,
                spriteWidth: spriteWidth,
                spriteHeight: spriteHeight,
                screenFrames: screenFrames
            )
            return PetPlacement(anchorX: clamped.x, anchorY: clamped.y, roamRadius: p.roamRadius)
        }
        let offscreenMargin = spriteWidth * 0.5 + 14.0
        let distLeft = targetX
        let distRight = stageWidth - targetX
        let startX: Double = (distLeft <= distRight) ? -offscreenMargin : (stageWidth + offscreenMargin)
        let entryAnim: PetAnimationName = (startX < targetX) ? .runningRight : .runningLeft

        var botState = StageBotState(
            botId: botId,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: placement != nil ? .roaming : .entering(next: target),
            x: placement != nil ? targetX : startX,
            targetX: targetX,
            freeHomeX: targetX,
            placement: placement,
            anchoredX: placement?.anchorX ?? 0.0,
            anchoredTargetX: placement?.anchorX ?? 0.0,
            anchoredY: placement?.anchorY ?? 0.0,
            isDragging: false,
            dragStartedAt: nil,
            clickReactionStartedAt: nil,
            clickReactionEndsAt: nil,
            animation: entryAnim,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            taskStartedAt: (target == .working || target == .reviewing) ? now : nil,
            admittedAt: now,
            phaseEnteredAt: now,
            nextStrollAt: now + nextStrollPauseSec(for: botId),
            nextDutyWaveAt: nil,
            dutyWaveEndsAt: nil,
            activeTTSUtterance: nil,
            pendingMessage: effectiveMsg,
            isSimulated: isSimulated,
            isResident: shouldBeResident(botId: botId)
        )
        if placement != nil {
            applySteadyPhase(&botState, next: target, now: now)
        }
        bots[botId] = botState
    }

    private func applySteadyPhase(_ state: inout StageBotState, next: SteadyPhase, now: Double) {
        state.phaseEnteredAt = now

        switch next {
        case .working:
            state.phase = .working
            if state.taskStartedAt == nil { state.taskStartedAt = now }
            setAnimation(&state, .running)
            if let utt = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now),
               utt.isPlaying {
                let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
                let hardEnd = min(firstSeen + Self.maxBubbleHardTTLSec, now + Self.maxBubbleHardTTLSec)
                if hardEnd > now {
                    state.activeTTSUtterance = utt
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        source: utt.source,
                        ttsDedupKey: utt.dedupKey,
                        createdAt: now,
                        expiresAt: min(hardEnd, now + config.bubbleDurationSec),
                        hardExpiresAt: hardEnd,
                        alpha: 1.0
                    )
                }
            }

        case .waiting:
            state.phase = .waiting
            setAnimation(&state, .waiting)
            let fallback = config.statusMessages.message(for: .waiting, botId: state.botId, language: config.language)
            let text = state.pendingMessage ?? fallback
            state.bubble = PetBubble(
                text: text,
                kind: .waiting,
                isFromTTS: false,
                createdAt: now,
                expiresAt: nil,
                hardExpiresAt: now + 3600.0,
                alpha: 1.0
            )

        case .failed:
            state.phase = .failed
            setAnimation(&state, .failed)
            let fallback = config.statusMessages.message(for: .failed, botId: state.botId, language: config.language)
            let text = state.pendingMessage ?? fallback
            let exp = now + Self.failedHoldSec
            state.bubble = PetBubble(
                text: text,
                kind: .failed,
                isFromTTS: false,
                createdAt: now,
                expiresAt: exp,
                hardExpiresAt: exp,
                alpha: 1.0
            )

        case .reviewing:
            state.phase = .reviewing
            setAnimation(&state, .review)

            let matchedTTS = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now)
            let hold = min(Self.maxBubbleHardTTLSec, matchedTTS?.durationSec ?? config.bubbleDurationSec)

            if let utt = matchedTTS {
                let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
                let hardEnd = min(firstSeen + Self.maxBubbleHardTTLSec, state.phaseEnteredAt + Self.maxReviewHoldSec)
                if hardEnd > now {
                    state.activeTTSUtterance = utt
                    if var existingBubble = state.bubble, existingBubble.isFromTTS, existingBubble.ttsDedupKey == utt.dedupKey {
                        existingBubble.hardExpiresAt = min(existingBubble.hardExpiresAt, hardEnd)
                        existingBubble.expiresAt = min(existingBubble.hardExpiresAt, now + hold)
                        existingBubble.alpha = 1.0
                        state.bubble = existingBubble
                    } else {
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            source: utt.source,
                            ttsDedupKey: utt.dedupKey,
                            createdAt: now,
                            expiresAt: min(hardEnd, now + hold),
                            hardExpiresAt: hardEnd,
                            alpha: 1.0
                        )
                    }
                } else {
                    ttsMatcher.markConsumed(utt, now: now)
                    state.bubble = nil
                    state.activeTTSUtterance = nil
                }
            } else if var existingBubble = state.bubble, existingBubble.isFromTTS {
                let hardEnd = min(existingBubble.hardExpiresAt, state.phaseEnteredAt + Self.maxReviewHoldSec)
                existingBubble.hardExpiresAt = hardEnd
                existingBubble.expiresAt = min(hardEnd, now + hold)
                existingBubble.alpha = 1.0
                state.bubble = existingBubble
            } else {
                let fallback = config.statusMessages.message(for: .done, botId: state.botId, language: config.language)
                let text = state.pendingMessage ?? fallback
                let exp = now + hold
                state.bubble = PetBubble(
                    text: text,
                    kind: .done,
                    isFromTTS: false,
                    createdAt: now,
                    expiresAt: exp,
                    hardExpiresAt: exp,
                    alpha: 1.0
                )
            }

        case .duty:
            state.phase = .duty
            state.bubble = nil
            state.activeTTSUtterance = nil
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 18.0
            setAnimation(&state, .idle)

        case .roaming:
            state.phase = .roaming
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 18.0
            state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
            setAnimation(&state, .idle)
        }
    }

    private func syncTTSIntoActiveBots(now: Double, preferredDurationByBot: [String: Double] = [:]) {
        // On-demand appearance: if an absent bot actively starts speaking via TTS,
        // only summon it when allowed by appearanceScope (engaged / focused / all / duty / resident).
        if let playingUtt = ttsMatcher.currentPlaying,
           playingUtt.isPlaying,
           playingUtt.source != "pet-click",
           !hiddenBots.contains(playingUtt.botId),
           bots[playingUtt.botId] == nil,
           isBotEligibleForScope(playingUtt.botId, now: now),
           ttsMatcher.bestUtterance(for: playingUtt.botId, taskStartedAt: nil, now: now)?.dedupKey == playingUtt.dedupKey {
            let firstSeen = ttsMatcher.firstSeenAt(for: playingUtt.dedupKey) ?? now
            let hardEnd = firstSeen + Self.maxBubbleHardTTLSec
            if hardEnd > now {
                enterOrTransition(botId: playingUtt.botId, to: .reviewing, message: playingUtt.text, isSimulated: false, now: now)
            }
        }

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            guard let utt = ttsMatcher.bestUtterance(for: botId, taskStartedAt: state.taskStartedAt, now: now) else {
                continue
            }
            // Don't re-spawn a duplicate bubble from a pet-click echo that already displayed immediately
            if utt.source == "pet-click" && state.bubble?.source == "pet-click" {
                continue
            }

            let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
            let hardEnd = firstSeen + Self.maxBubbleHardTTLSec
            guard hardEnd > now else {
                ttsMatcher.markConsumed(utt, now: now)
                continue
            }

            let hold = min(Self.maxBubbleHardTTLSec, preferredDurationByBot[botId] ?? utt.durationSec ?? config.bubbleDurationSec)

            switch state.phase {
            case .working:
                if utt.isPlaying || utt.isPushed || (now - utt.at <= 4.0) {
                    if state.bubble?.ttsDedupKey != utt.dedupKey {
                        state.activeTTSUtterance = utt
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            source: utt.source,
                            ttsDedupKey: utt.dedupKey,
                            createdAt: now,
                            expiresAt: min(hardEnd, now + hold),
                            hardExpiresAt: hardEnd,
                            alpha: 1.0
                        )
                        bots[botId] = state
                    }
                }

            case .reviewing:
                let withinUpgradeWindow = (now - state.phaseEnteredAt) <= Self.lateTTSUpgradeWindowSec
                let isDifferentTTS = state.bubble?.ttsDedupKey != utt.dedupKey
                if (state.bubble?.isFromTTS != true && withinUpgradeWindow) || (isDifferentTTS && (utt.isPlaying || utt.isPushed)) {
                    let cappedHard = min(hardEnd, state.phaseEnteredAt + Self.maxReviewHoldSec)
                    if cappedHard > now {
                        state.activeTTSUtterance = utt
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            source: utt.source,
                            ttsDedupKey: utt.dedupKey,
                            createdAt: now,
                            expiresAt: min(cappedHard, now + hold),
                            hardExpiresAt: cappedHard,
                            alpha: 1.0
                        )
                        bots[botId] = state
                    }
                }

            case .roaming, .duty, .waiting:
                if (utt.isPlaying || utt.isPushed) && state.bubble?.ttsDedupKey != utt.dedupKey {
                    state.activeTTSUtterance = utt
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        source: utt.source,
                        ttsDedupKey: utt.dedupKey,
                        createdAt: now,
                        expiresAt: min(hardEnd, now + hold),
                        hardExpiresAt: hardEnd,
                        alpha: 1.0
                    )
                    bots[botId] = state
                }

            default:
                break
            }
        }
    }

    private func beginLeaving(for botId: String, now: Double) {
        guard var state = bots[botId] else { return }
        if isUserInteractingWithBot(state, now: now) {
            state.pendingLeaveAfterInteraction = true
            bots[botId] = state
            return
        }
        startLeaving(&state, now: now)
        bots[botId] = state
    }

    private func startLeaving(_ state: inout StageBotState, now: Double) {
        state.phase = .leaving
        state.phaseEnteredAt = now
        state.pendingLeaveAfterInteraction = false
        state.bubble = nil
        state.taskStartedAt = nil
        state.activeTTSUtterance = nil
        if state.isAnchored {
            let frame = PetGeometry.bestScreenFrame(for: CGPoint(x: state.anchoredX, y: state.anchoredY), frames: screenFrames)
            let goLeft = (state.anchoredX - Double(frame.minX)) <= (Double(frame.maxX) - state.anchoredX)
            let exitStep = 68.0
            state.anchoredTargetX = goLeft ? (state.anchoredX - exitStep) : (state.anchoredX + exitStep)
            setAnimation(&state, goLeft ? .runningLeft : .runningRight)
        } else {
            let offscreenMargin = spriteWidth * 0.5 + 16.0
            let distLeft = state.x
            let distRight = stageWidth - state.x
            if distLeft <= distRight {
                state.targetX = -offscreenMargin
                setAnimation(&state, .runningLeft)
            } else {
                state.targetX = stageWidth + offscreenMargin
                setAnimation(&state, .runningRight)
            }
        }
    }

    private func setAnimation(_ state: inout StageBotState, _ next: PetAnimationName) {
        guard state.animation != next else { return }
        state.animation = next
        state.frameIndex = 0
        state.frameElapsed = 0.0
    }

    private func reclampAllSlots() {
        let currentOccupied = occupiedFreeTargets()
        let clamped = SlotAllocator.reclampSlots(
            occupied: currentOccupied,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth
        )
        for (botId, newX) in clamped {
            guard var state = bots[botId] else { continue }
            if state.phase != .leaving && !state.isAnchored {
                state.freeHomeX = newX
                state.targetX = newX
                if case .entering = state.phase {
                    // keep walking to clamped target
                } else {
                    state.x = newX
                }
                bots[botId] = state
            }
        }
    }

    private func persistState() {
        stateStore?.save(PersistedStageState(
            placements: placements,
            hiddenBots: Array(hiddenBots).sorted()
        ))
    }
}
