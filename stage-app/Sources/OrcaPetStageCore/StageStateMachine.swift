import CoreGraphics
import Foundation

public enum PetEventOrigin: String, Codable, Equatable, Sendable {
    case orca
    case external

    public static func parse(raw: String?, defaultOrigin: PetEventOrigin = .external) -> PetEventOrigin {
        guard let raw else { return defaultOrigin }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "":
            return defaultOrigin
        case "orca", "orca-plugin", "orca_plugin":
            return .orca
        default:
            return .external
        }
    }

    public static func sanitizeSourceLabel(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(48))
    }
}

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
    /// `true` ONLY when this bubble was observed while TTS audio was actively streaming/playing.
    /// Fixed-duration bubbles (`playing: false`, demo, `/bubble`) keep `wasStreamingTTS = false`
    /// so their configured `durationSec` is never cut short to `ttsPostPlayHoldSec`.
    public var wasStreamingTTS: Bool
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
        wasStreamingTTS: Bool = false,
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
        self.wasStreamingTTS = wasStreamingTTS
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
    /// Home slot X when free-roaming so multiple pets spread cleanly in the dock zone.
    public var freeHomeX: Double
    /// Clamped runtime placement (resolved from `rawPlacement` + current Orca/screen geometry).
    public var placement: PetPlacement?
    /// Current global AppKit center X / bottom Y when anchored or dragging.
    public var anchoredX: Double
    public var anchoredTargetX: Double
    public var anchoredY: Double
    public var isDragging: Bool
    public var dragStartedAt: Double?
    public var lastDropAt: Double?
    public var isHovered: Bool = false
    public var clickReactionStartedAt: Double?
    public var clickReactionEndsAt: Double?
    public var animation: PetAnimationName
    public var frameIndex: Int
    public var frameElapsed: Double
    public var bubble: PetBubble?
    /// Preserved critical `.waiting` reminder bubble restored automatically after a click/short TTS finishes.
    public var savedReminderBubble: PetBubble?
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
    public var origin: PetEventOrigin = .orca
    public var sourceLabel: String? = nil
    public var lastExternalHeartbeatAt: Double? = nil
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
            "origin": origin.rawValue,
            "source": sourceLabel as Any? ?? NSNull(),
            "x": (x * 10.0).rounded() / 10.0,
            "target_x": (targetX * 10.0).rounded() / 10.0,
            "anchored": isAnchored,
            "dragging": isDragging,
            "resident": isResident,
            "simulated": isSimulated,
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

private struct DragRollbackSnapshot {
    let placement: PetPlacement?
    let anchoredX: Double
    let anchoredTargetX: Double
    let anchoredY: Double
    let phase: BotStagePhase
    let pendingLeaveAfterInteraction: Bool
}

public final class StageStateMachine: @unchecked Sendable {
    public static let enterSpeedPtPerSec: Double = 185.0
    public static let leaveSpeedPtPerSec: Double = 195.0
    public static let strollSpeedPtPerSec: Double = 38.0
    public static let bubbleFadeOutSec: Double = 0.6
    public static let bubblePopInSec: Double = 0.15
    public static let landingSquashSec: Double = 0.18
    public static let waitingDimAfterSec: Double = 20.0
    public static let waitingDimmedAlpha: Double = 0.55
    public static let failedHoldSec: Double = 5.0
    public static let ttsPostPlayHoldSec: Double = 2.5
    public static let clickSpeechRenewHoldSec: Double = 1.5
    public static let maxReviewHoldSec: Double = 14.0
    public static let maxBubbleHardTTLSec: Double = 14.0
    public static let externalActiveTTLSec: Double = 20.0 * 60.0
    public static let lateTTSUpgradeWindowSec: Double = 6.0
    public static let clickBubbleDurationSec: Double = 4.2
    public static let clickReactionDurationSec: Double = 1.15
    public static let clickHopDurationSec: Double = 0.42

    public private(set) var config: StageConfig
    public private(set) var stageWidth: Double
    public private(set) var orcaAppKitFrame: CGRect?
    public private(set) var screenFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    public private(set) var bots: [String: StageBotState] = [:]
    /// Raw persisted placements (never overwritten by temporary clamping when a monitor is unplugged).
    public private(set) var placements: [String: PetPlacement] = [:]
    public private(set) var hiddenBots: Set<String> = []
    public let registry: BotRegistry
    public let ttsMatcher: TTSMatcher
    public let clickCooldownGate: ClickCooldownGate
    public let clickPhraseBank: ClickPhraseBank
    public private(set) var focusedBot: String?
    public private(set) var engagedAtByBot: [String: Double] = [:]
    public private(set) var activeHost: String? = "orca"
    private var hasScopeContext: Bool = false

    private let stateStore: PetStateStore?
    private var frameDurationsProvider: (String, PetAnimationName) -> [Double]
    private var strollCounter: UInt64 = 0
    private var messageRotationCounter: UInt64 = 0
    private var dragRollbacks: [String: DragRollbackSnapshot] = [:]
    private var recentClickSpeechByBot: [String: (phrase: String, clickedAt: Double)] = [:]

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

    public var resolvedDockMode: ResolvedDockMode {
        SlotAllocator.resolvedDockMode(dockEdge: config.dockEdge, stageWidth: stageWidth)
    }

    public var orderedBots: [StageBotState] {
        bots.values.sorted { lhs, rhs in
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.botId < rhs.botId
        }
    }

    /// Returns `true` when any pet needs 60fps smooth motion (walking, dragging, landing squash, hop, bubble fade/pop-in).
    /// When `false`, the render timer can relax to low-power 8–10Hz cadence matching sprite frame changes.
    public func needsHighRefreshRate(now: Double) -> Bool {
        for state in bots.values {
            if state.isDragging { return true }
            if let dropAt = state.lastDropAt, (now - dropAt) <= Self.landingSquashSec + 0.04 { return true }
            if let reactEnd = state.clickReactionEndsAt, now < reactEnd { return true }
            switch state.phase {
            case .entering, .leaving:
                return true
            case .roaming, .duty:
                if state.isAnchored {
                    if abs(state.anchoredTargetX - state.anchoredX) > 1.0 { return true }
                } else {
                    if abs(state.targetX - state.x) > 1.0 { return true }
                }
            default:
                break
            }
            if let bubble = state.bubble {
                if (now - bubble.createdAt) <= Self.bubblePopInSec + 0.05 { return true }
                if let exp = bubble.effectiveExpiresAt, (exp - now) <= Self.bubbleFadeOutSec + 0.08 { return true }
            }
        }
        return false
    }

    public func updateScreenFrames(_ frames: [CGRect]) {
        guard !frames.isEmpty else { return }
        screenFrames = frames
        reapplyAnchoredPlacements()
    }

    public func updateOrcaFrame(_ frame: CGRect) {
        let oldMode = resolvedDockMode
        orcaAppKitFrame = frame
        let nextWidth = max(320.0, Double(frame.width))
        let widthChanged = abs(nextWidth - stageWidth) >= 1.0
        stageWidth = nextWidth
        if oldMode != resolvedDockMode {
            relayoutFreeSlots()
        } else if widthChanged {
            reclampAllSlots()
        }
        reapplyAnchoredPlacements()
    }

    public func updateStageWidth(_ width: Double) {
        let oldMode = resolvedDockMode
        let clamped = max(320.0, width)
        guard abs(clamped - stageWidth) >= 1.0 else { return }
        stageWidth = clamped
        if oldMode != resolvedDockMode {
            relayoutFreeSlots()
        } else {
            reclampAllSlots()
        }
    }

    public func updateConfig(_ next: StageConfig, now: Double) {
        let oldDuty = config.dutyBot
        let oldShowDiscovered = config.showDiscoveredBots
        let oldDock = config.dockEdge
        config = next
        clickCooldownGate.perBotCooldownSec = next.clickCooldownSec

        if !next.enabled {
            clearAllBubbles(now: now)
        }

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let profile = registry.profile(for: botId, config: config)
            state.displayName = profile.displayName
            state.accentColorHex = profile.accentColorHex
            if var rawPlacement = placements[botId] {
                rawPlacement.roamRadius = next.roamRadiusPt
                placements[botId] = rawPlacement
                state.placement = resolvedClampedPlacement(from: rawPlacement)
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

        if oldShowDiscovered != next.showDiscoveredBots && !next.showDiscoveredBots {
            // Clear `isResident` across ALL bots (not just `.roaming`) so busy bots exit cleanly when finished
            for botId in Array(bots.keys) {
                guard var state = bots[botId], state.isResident else { continue }
                state.isResident = false
                if state.phase == .roaming || state.phase == .entering(next: .roaming) {
                    if config.dutyBot == botId {
                        applySteadyPhase(&state, next: .duty, now: now)
                        bots[botId] = state
                    } else {
                        bots[botId] = state
                        beginLeaving(for: botId, now: now)
                    }
                } else {
                    bots[botId] = state
                }
            }
        }

        reconcileResidentAndDutyBots(now: now)
        if !next.showDiscoveredBots && hasScopeContext {
            dismissIneligibleBots(now: now)
        }
        enforceConcurrencyCap(now: now)
        if oldDock != next.dockEdge {
            relayoutFreeSlots()
        } else {
            reclampAllSlots()
        }
        reapplyAnchoredPlacements()
    }

    public func reloadResidents(now: Double) {
        reconcileResidentAndDutyBots(now: now)
    }

    public func updateActiveHost(_ host: String?) {
        activeHost = host
    }

    public func isBotEligibleForScope(_ rawBotId: String, origin: PetEventOrigin = .orca, now: Double) -> Bool {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return false }
        if config.showDiscoveredBots { return true }
        if config.hostMode == .standalone { return true }
        if origin == .external && activeHost != "orca" { return true }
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
        if config.hostMode == .standalone { return }
        for (botId, state) in bots {
            if state.isSimulated || state.isResident || state.phase == .leaving { continue }
            if state.origin == .external { continue }
            if config.dutyBot == botId { continue }
            // Never evict a bot actively working or waiting on the user just because the 10-minute engaged timer elapsed
            if config.appearanceScope == .engaged && Self.isActiveWorkPhase(state.phase) {
                continue
            }
            if !isBotEligibleForScope(botId, origin: state.origin, now: now) {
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
        origin: PetEventOrigin = .orca,
        sourceLabel: String? = nil,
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

        // Prevent Orca replay bursts from fabricating done/failed bubbles on absent bots;
        // external desktop hooks (e.g. Codex `notify` agent-turn-complete) may send `done`/`failed` directly.
        if (effectiveState == .done || effectiveState == .failed) && !isSimulated && origin == .orca {
            guard let existing = bots[botId], Self.isActiveWorkPhase(existing.phase) else {
                return botId
            }
        }

        // Never allow an Orca idle/done event to clobber an active external agent session sharing the same bot ID.
        if origin == .orca,
           let existing = bots[botId],
           existing.origin == .external,
           Self.isActiveWorkPhase(existing.phase),
           (effectiveState == .idle || effectiveState == .done) {
            return botId
        }

        if hasScopeContext && !isSimulated && effectiveState != .idle && bots[botId] == nil {
            if !isBotEligibleForScope(botId, origin: origin, now: now) {
                return botId
            }
        }

        let cleanSource = PetEventOrigin.sanitizeSourceLabel(
            sourceLabel,
            fallback: origin == .orca ? "orca" : "external"
        )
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
            if var existing = bots[botId] {
                if origin == .external {
                    existing.lastExternalHeartbeatAt = nil
                    bots[botId] = existing
                }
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

        if effectiveState != .idle, var st = bots[botId] {
            if origin == .external {
                st.origin = .external
                st.sourceLabel = cleanSource
                if effectiveState == .working || effectiveState == .waiting || effectiveState == .blocked {
                    st.lastExternalHeartbeatAt = now
                } else {
                    st.lastExternalHeartbeatAt = nil
                }
            } else {
                st.origin = .orca
                st.sourceLabel = cleanSource
                st.lastExternalHeartbeatAt = nil
            }
            bots[botId] = st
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
            if let existing = bots[botId], existing.origin == .external, Self.isActiveWorkPhase(existing.phase) {
                continue
            }
            switch state {
            case .working, .waiting, .blocked, .failed:
                handleAgentStatus(bot: botId, displayName: displayName, state: state, message: message, origin: .orca, sourceLabel: "orca", now: now)
            case .done:
                if let existing = bots[botId],
                   existing.origin == .orca,
                   (existing.phase == .working || existing.phase == .waiting ||
                    existing.phase == .entering(next: .working) || existing.phase == .entering(next: .waiting)) {
                    handleAgentStatus(bot: botId, displayName: displayName, state: .done, message: message, origin: .orca, sourceLabel: "orca", now: now)
                }
            case .idle:
                break
            }
        }

        for (botId, existing) in bots {
            if existing.isSimulated || existing.origin == .external { continue }
            let syncedState = activeMap[botId]?.0
            let isStillBusy = syncedState == .working || syncedState == .waiting || syncedState == .blocked
            if !isStillBusy {
                switch existing.phase {
                case .working, .entering(next: .working), .waiting, .entering(next: .waiting):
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
        origin: PetEventOrigin = .orca,
        groupId: String? = nil,
        chunkIndex: Int? = nil,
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

        let hold = min(TTSMatcher.maxDynamicHardTTLSec, StageConfig.clampBubbleDuration(durationSec ?? config.bubbleDurationSec))
        guard let utt = ttsMatcher.ingestBubble(
            botId: botId,
            text: text,
            source: source,
            groupId: groupId,
            chunkIndex: chunkIndex,
            playing: playing,
            durationSec: hold,
            now: now
        ) else {
            return nil
        }

        let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
        let hardTTL = max(hold, utt.effectiveHardTTLSec)
        let hardEnd = min(firstSeen + hardTTL, now + hardTTL)

        if var state = bots[botId] {
            state.pendingLeaveAfterInteraction = false
            if state.origin == .external || origin == .external {
                state.lastExternalHeartbeatAt = now
            }
            preserveWaitingReminderIfNeeded(&state)
            state.activeTTSUtterance = utt
            state.bubble = PetBubble(
                text: utt.text,
                kind: .tts,
                isFromTTS: true,
                wasStreamingTTS: playing,
                source: utt.source,
                ttsDedupKey: utt.dedupKey,
                createdAt: now,
                expiresAt: min(now + hold, hardEnd),
                hardExpiresAt: hardEnd,
                alpha: 1.0
            )
            bots[botId] = state
        } else if summonIfAbsent && (isSimulated || forceSummon || isBotEligibleForScope(botId, origin: origin, now: now)) {
            enterOrTransition(botId: botId, to: .reviewing, message: utt.text, isSimulated: isSimulated, now: now)
            if var state = bots[botId], var bubble = state.bubble {
                if origin == .external {
                    state.origin = .external
                    state.sourceLabel = PetEventOrigin.sanitizeSourceLabel(source, fallback: "external")
                }
                bubble.wasStreamingTTS = playing
                bubble.expiresAt = min(now + hold, hardEnd)
                bubble.hardExpiresAt = hardEnd
                state.bubble = bubble
                bots[botId] = state
            }
        }
        return utt
    }

    // MARK: - Interactive Drag, Hover, Click & Context Menu Actions

    public func setHovered(botId rawBotId: String, hovering: Bool, now: Double) {
        guard let botId = BotIdNormalizer.normalize(rawBotId),
              var state = bots[botId] else { return }
        guard state.isHovered != hovering else { return }
        state.isHovered = hovering
        if hovering, var bubble = state.bubble, bubble.kind == .waiting {
            bubble.alpha = 1.0
            state.bubble = bubble
        }
        bots[botId] = state
    }

    public func beginDrag(botId: String, screenCenterX: Double, screenBottomY: Double, now: Double) {
        guard var state = bots[botId] else { return }
        engagedAtByBot[botId] = now
        dragRollbacks[botId] = DragRollbackSnapshot(
            placement: state.placement,
            anchoredX: state.anchoredX,
            anchoredTargetX: state.anchoredTargetX,
            anchoredY: state.anchoredY,
            phase: state.phase,
            pendingLeaveAfterInteraction: state.pendingLeaveAfterInteraction
        )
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

    public func cancelDrag(botId: String, now: Double) {
        guard var state = bots[botId], state.isDragging else { return }
        state.isDragging = false
        state.dragStartedAt = nil
        if let snap = dragRollbacks.removeValue(forKey: botId) {
            state.placement = snap.placement
            state.anchoredX = snap.anchoredX
            state.anchoredTargetX = snap.anchoredTargetX
            state.anchoredY = snap.anchoredY
            state.phase = snap.phase
            state.pendingLeaveAfterInteraction = snap.pendingLeaveAfterInteraction
        }
        if state.phase == .roaming || state.phase == .duty {
            setAnimation(&state, .idle)
        } else if state.phase == .working {
            setAnimation(&state, .running)
        }
        bots[botId] = state
    }

    public func endDrag(botId: String, screenCenterX: Double, screenBottomY: Double, now: Double) {
        guard var state = bots[botId] else { return }
        dragRollbacks.removeValue(forKey: botId)
        engagedAtByBot[botId] = now
        let screenClamped = PetGeometry.clampAnchor(
            centerX: screenCenterX,
            bottomY: screenBottomY,
            spriteWidth: spriteWidth,
            spriteHeight: spriteHeight,
            screenFrames: screenFrames
        )
        let rawPlacement = PetPlacement.fromDrop(
            screenCenterX: screenClamped.x,
            screenBottomY: screenClamped.y,
            orcaFrame: orcaAppKitFrame,
            roamRadius: config.roamRadiusPt
        )
        placements[botId] = rawPlacement
        let runtimePlacement = resolvedClampedPlacement(from: rawPlacement)

        state.isDragging = false
        state.dragStartedAt = nil
        state.lastDropAt = now
        state.placement = runtimePlacement
        state.anchoredX = runtimePlacement.anchorX
        state.anchoredTargetX = runtimePlacement.anchorX
        state.anchoredY = runtimePlacement.anchorY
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

        // Clicking a leaving pet rescues it briefly so it displays its click hop & bubble instead of speaking invisibly
        if state.phase == .leaving {
            state.phase = .reviewing
            state.phaseEnteredAt = now
            state.pendingLeaveAfterInteraction = true
        }

        let allowVisual = clickCooldownGate.allowVisualReaction(botId: botId, now: now)
        let speechCoolingDown = clickCooldownGate.isSpeechCoolingDown(botId: botId, now: now)
        let allowSpeech = config.ttsSpeakEnabled && clickCooldownGate.allowSpeech(botId: botId, now: now)

        // During speech cooldown with an active click bubble, give gentle hop/blink feedback without silently swapping the line
        let keepExistingClickLine = speechCoolingDown && state.bubble?.source == "pet-click"
        let phrase: String
        if keepExistingClickLine, let existingText = state.bubble?.text {
            phrase = existingText
        } else {
            phrase = clickPhraseBank.nextPhrase(for: botId, config: config)
        }

        if allowSpeech {
            recentClickSpeechByBot[botId] = (phrase: phrase, clickedAt: now)
        }

        if allowVisual {
            state.clickReactionStartedAt = now
            state.clickReactionEndsAt = now + Self.clickReactionDurationSec
            setAnimation(&state, .jumping)
            if !keepExistingClickLine {
                preserveWaitingReminderIfNeeded(&state)
                let exp = now + Self.clickBubbleDurationSec
                state.bubble = PetBubble(
                    text: phrase,
                    kind: .chat,
                    isFromTTS: false,
                    wasStreamingTTS: false,
                    source: "pet-click",
                    ttsDedupKey: nil,
                    createdAt: now,
                    expiresAt: exp,
                    hardExpiresAt: max(exp, now + Self.maxBubbleHardTTLSec),
                    alpha: 1.0
                )
            }
            state.nextStrollAt = max(state.nextStrollAt, now + 3.0)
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
                spriteWidth: spriteWidth,
                dockEdge: config.dockEdge
            )
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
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

    public func showAllHiddenBots(now: Double) {
        hiddenBots.removeAll()
        persistState()
        reconcileResidentAndDutyBots(now: now)
    }

    /// Resets all custom pinned anchors back to the safe smart-dock edge without altering hidden bots.
    public func resetPositions(now: Double) {
        placements.removeAll()
        persistState()

        let botIds = bots.keys.sorted()
        let laidOut = SlotAllocator.relayoutSlots(
            botIds: botIds,
            existingX: [:],
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: config.dockEdge
        )
        for botId in botIds {
            guard var state = bots[botId], let slot = laidOut[botId] else { continue }
            state.placement = nil
            state.isDragging = false
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
            bots[botId] = state
        }

        reconcileResidentAndDutyBots(now: now)
    }

    /// Clears speech bubbles only — never kills or removes active pets from stage.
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
            state.savedReminderBubble = nil
            state.activeTTSUtterance = nil
            state.clickReactionStartedAt = nil
            state.clickReactionEndsAt = nil
            bots[botId] = state
        }
    }

    public func clearAll(now: Double) {
        bots.removeAll()
        ttsMatcher.clearAll()
        reconcileResidentAndDutyBots(now: now)
    }

    public func clearSimulatedBots(now: Double) {
        for (botId, state) in bots where state.isSimulated {
            bots.removeValue(forKey: botId)
        }
        reconcileResidentAndDutyBots(now: now)
    }

    /// Spawns a staggered 3-pet demo without destroying currently active real bots,
    /// using natural guide lines and fixed-duration bubbles that never flash away early.
    public func simulateDemo(now: Double) {
        // Remove previous simulated bots first while preserving real active bots
        for (botId, state) in bots where state.isSimulated {
            bots.removeValue(forKey: botId)
        }

        let demoList = registry.demoProfiles(config: config)
        guard !demoList.isEmpty else { return }

        let first = demoList[0]
        if bots[first.id] == nil {
            handleAgentStatus(bot: first.id, displayName: first.displayName, state: .working, isSimulated: true, now: now)
        }

        if demoList.count >= 2 {
            let second = demoList[1]
            let speechText = config.language == .zh
                ? "测试都过了，可以看看结果。"
                : "Build finished and tests are green."
            if bots[second.id] == nil {
                handleAgentStatus(bot: second.id, displayName: second.displayName, state: .done, isSimulated: true, now: now)
                // Slight staggered entrance offset so pets don't march in lockstep
                if var st = bots[second.id], !st.isAnchored {
                    st.x += (st.x < st.targetX ? -56.0 : 56.0)
                    bots[second.id] = st
                }
            }
            handleExternalBubble(
                bot: second.id,
                displayName: second.displayName,
                text: speechText,
                source: "tts",
                groupId: "demo-\(second.id)-\(Int(now * 1000))",
                playing: false,
                durationSec: max(config.bubbleDurationSec, 8.0),
                summonIfAbsent: false,
                isSimulated: true,
                now: now
            )
        }

        if demoList.count >= 3 {
            let third = demoList[2]
            let tipText = config.language == .zh
                ? "点我试试，也能把我拖走。"
                : "Click me, or drag me anywhere."
            if bots[third.id] == nil {
                handleAgentStatus(bot: third.id, displayName: third.displayName, state: .done, isSimulated: true, now: now)
                if var st = bots[third.id], !st.isAnchored {
                    st.x += (st.x < st.targetX ? -112.0 : 112.0)
                    bots[third.id] = st
                }
            }
            if var st = bots[third.id] {
                let dur = max(config.bubbleDurationSec, 9.0)
                st.bubble = PetBubble(
                    text: tipText,
                    kind: .chat,
                    isFromTTS: false,
                    wasStreamingTTS: false,
                    source: "demo-guide",
                    createdAt: now,
                    expiresAt: now + dur,
                    hardExpiresAt: now + dur,
                    alpha: 1.0
                )
                bots[third.id] = st
            }
        }
    }

    // MARK: - Main Simulation Tick

    @discardableResult
    public func tick(dt: Double, now: Double) -> Bool {
        let safeDt = min(max(dt, 0.0), 0.2)
        ttsMatcher.prune(now: now)
        recentClickSpeechByBot = recentClickSpeechByBot.filter { now - $0.value.clickedAt < 15.0 }

        if hasScopeContext && !config.showDiscoveredBots && config.appearanceScope != .all {
            pruneExpiredEngagements(now: now)
            dismissIneligibleBots(now: now)
        }

        var toRemove: [String] = []

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }

            // 1. Enforce bubble TTL, hover pause, waiting dimming, & TTS self-healing
            let bubbleExpired = enforceBubbleLifecycle(&state, dt: safeDt, now: now)

            // 2. While dragged, hold lifted pose and keep animation ticking smoothly
            if state.isDragging {
                setAnimation(&state, .jumping)
                advanceAnimationFrame(&state, dt: safeDt)
                bots[botId] = state
                continue
            }

            // 3. Handle temporary click reaction burst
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

            // 4. Phase progression & calm strolling
            switch state.phase {
            case .entering(let next):
                if state.origin == .external,
                   (next == .working || next == .waiting),
                   let lastBeat = state.lastExternalHeartbeatAt,
                   (now - lastBeat) >= Self.externalActiveTTLSec,
                   !isUserInteractingWithBot(state, now: now) {
                    state.lastExternalHeartbeatAt = nil
                    finishTransientPhase(&state, now: now)
                    break
                }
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
                // Anti-zombie TTL for external agents that exit abruptly without emitting done/idle
                if state.origin == .external,
                   let lastBeat = state.lastExternalHeartbeatAt,
                   (now - lastBeat) >= Self.externalActiveTTLSec,
                   !isUserInteractingWithBot(state, now: now) {
                    state.lastExternalHeartbeatAt = nil
                    finishTransientPhase(&state, now: now)
                    break
                }
                // Calm in-place working animation (no anxious pacing while working)
                if !inClickReaction {
                    setAnimation(&state, .running)
                }

            case .waiting:
                if state.origin == .external,
                   let lastBeat = state.lastExternalHeartbeatAt,
                   (now - lastBeat) >= Self.externalActiveTTLSec,
                   !isUserInteractingWithBot(state, now: now) {
                    state.lastExternalHeartbeatAt = nil
                    finishTransientPhase(&state, now: now)
                    break
                }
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

    // MARK: - Bubble Watchdog, Hover Pause & Reminder Protection

    private func preserveWaitingReminderIfNeeded(_ state: inout StageBotState) {
        if state.phase == .waiting,
           let cur = state.bubble,
           cur.kind == .waiting,
           !cur.isFromTTS,
           state.savedReminderBubble == nil {
            state.savedReminderBubble = cur
        }
    }

    private func enforceAllBubbles(now: Double) {
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let expired = enforceBubbleLifecycle(&state, dt: 0.0, now: now)
            if expired && (state.phase == .reviewing || state.phase == .failed) {
                finishTransientPhase(&state, now: now)
            }
            bots[botId] = state
        }
    }

    /// Enforces hard TTL, hover pause, waiting dimming, and streaming TTS post-play wind-down.
    /// Returns `true` if a bubble just expired and was cleared on this tick.
    @discardableResult
    private func enforceBubbleLifecycle(_ state: inout StageBotState, dt: Double, now: Double) -> Bool {
        guard var bubble = state.bubble else { return false }

        // Pause bubble countdown while hovering (still strictly bounded by immutable hardExpiresAt)
        if state.isHovered && dt > 0.0, let curExp = bubble.expiresAt {
            bubble.expiresAt = min(bubble.hardExpiresAt, curExp + dt)
        }

        // Only apply `ttsPostPlayHoldSec` wind-down to bubbles that actually streamed live TTS audio;
        // fixed-duration bubbles (`playing: false`, demo, `/bubble`) keep their full configured `expiresAt`.
        if bubble.isFromTTS && bubble.wasStreamingTTS {
            let stillPlaying = ttsMatcher.isPlaying(botId: state.botId, now: now)
            if stillPlaying {
                let extended = min(bubble.hardExpiresAt, now + Self.ttsPostPlayHoldSec)
                if let cur = bubble.expiresAt {
                    bubble.expiresAt = min(bubble.hardExpiresAt, max(cur, extended))
                } else {
                    bubble.expiresAt = extended
                }
            } else {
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

        // Waiting reminder bubbles gently dim after 20s to stay unobtrusive, restoring full clarity on hover
        guard let effectiveExpiry = bubble.effectiveExpiresAt else {
            if bubble.kind == .waiting {
                if state.isHovered {
                    bubble.alpha = 1.0
                } else if (now - bubble.createdAt) >= Self.waitingDimAfterSec {
                    bubble.alpha = Self.waitingDimmedAlpha
                } else {
                    bubble.alpha = 1.0
                }
            } else {
                bubble.alpha = 1.0
            }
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
            // Restore protected `.waiting` reminder bubble if bot is still waiting on the user
            if state.phase == .waiting, var saved = state.savedReminderBubble {
                saved.alpha = 1.0
                saved.createdAt = now
                state.bubble = saved
                state.savedReminderBubble = nil
                return false
            }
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

    // MARK: - Stroll & Anti-Overlap Helpers

    private func tickGentleStrollOrWave(
        _ state: inout StageBotState,
        dt: Double,
        now: Double,
        inClickReaction: Bool,
        allowStroll: Bool
    ) {
        if allowStroll {
            if let placement = state.placement {
                let boundingRect: CGRect
                if placement.isRelativeToOrca == true, let orca = orcaAppKitFrame {
                    boundingRect = orca
                } else {
                    boundingRect = PetGeometry.bestScreenFrame(
                        for: CGPoint(x: placement.anchorX, y: placement.anchorY),
                        frames: screenFrames
                    )
                }
                let range = PetGeometry.anchoredHorizontalRange(
                    anchorX: placement.anchorX,
                    roamRadius: placement.roamRadius,
                    spriteWidth: spriteWidth,
                    visibleFrame: boundingRect
                )
                state.anchoredTargetX = min(max(state.anchoredTargetX, range.lo), range.hi)
                let dx = state.anchoredTargetX - state.anchoredX
                let step = Self.strollSpeedPtPerSec * dt
                if state.nextStrollAt - now > 50.0 {
                    state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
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
                    state.anchoredTargetX = pickSeparatedStrollTarget(
                        for: state,
                        current: state.anchoredX,
                        lo: range.lo,
                        hi: range.hi,
                        isGlobalX: true
                    )
                    state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                    return
                }
            } else {
                let bounds = SlotAllocator.horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
                let roamRadius = SlotAllocator.effectiveFreeRoamRadius(
                    configRadius: config.roamRadiusPt,
                    mode: resolvedDockMode
                )
                let localLo = max(bounds.lo, state.freeHomeX - roamRadius)
                let localHi = min(bounds.hi, state.freeHomeX + roamRadius)
                state.targetX = min(max(state.targetX, localLo), max(localLo, localHi))
                let dx = state.targetX - state.x
                let step = Self.strollSpeedPtPerSec * dt
                if state.nextStrollAt - now > 50.0 {
                    state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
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
                    state.targetX = pickSeparatedStrollTarget(
                        for: state,
                        current: state.x,
                        lo: localLo,
                        hi: localHi,
                        isGlobalX: false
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
                state.nextDutyWaveAt = now + 28.0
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

    /// Picks a calm stroll destination while preserving `>= 0.8 * spriteWidth` horizontal separation from neighboring pets.
    private func pickSeparatedStrollTarget(
        for state: StageBotState,
        current: Double,
        lo: Double,
        hi: Double,
        isGlobalX: Bool
    ) -> Double {
        let minSep = spriteWidth * 0.80
        let orcaMinX = Double(orcaAppKitFrame?.minX ?? 0.0)
        let ownY: Double = {
            if state.isAnchored { return state.anchoredY }
            if let orca = orcaAppKitFrame {
                return SlotAllocator.freeRoamBaselineY(
                    orcaAppKitFrame: orca,
                    spriteHeight: spriteHeight,
                    dockEdge: config.dockEdge,
                    bottomSafeInset: config.bottomSafeInset
                )
            }
            return 0.0
        }()

        var peerXs: [Double] = []
        for (otherId, other) in bots where otherId != state.botId && other.phase != .leaving {
            let otherY: Double = {
                if other.isAnchored { return other.anchoredY }
                if let orca = orcaAppKitFrame {
                    return SlotAllocator.freeRoamBaselineY(
                        orcaAppKitFrame: orca,
                        spriteHeight: spriteHeight,
                        dockEdge: config.dockEdge,
                        bottomSafeInset: config.bottomSafeInset
                    )
                }
                return 0.0
            }()
            guard abs(otherY - ownY) < spriteHeight * 0.70 else { continue }
            let otherGlobalX = other.isAnchored ? other.anchoredTargetX : (orcaMinX + other.targetX)
            peerXs.append(isGlobalX ? otherGlobalX : (otherGlobalX - orcaMinX))
        }

        var bestCandidate = current
        var bestScore = -Double.greatestFiniteMagnitude
        for _ in 0..<5 {
            strollCounter &+= 1
            let hash = StableHash.fnv1a64("\(state.botId)|stroll|\(strollCounter)")
            let frac = Double(hash % 1000) / 999.0
            var candidate = (lo + (hi - lo) * frac).rounded()
            if abs(candidate - current) < 10.0 {
                let mid = (lo + hi) * 0.5
                candidate = (current <= mid ? hi : lo).rounded()
            }
            let minDist = peerXs.map { abs($0 - candidate) }.min() ?? Double.greatestFiniteMagnitude
            if minDist >= minSep {
                return candidate
            }
            if minDist > bestScore {
                bestScore = minDist
                bestCandidate = candidate
            }
        }
        return bestScore >= minSep * 0.65 ? bestCandidate : current
    }

    private func nextStrollPauseSec(for botId: String) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(botId)|pause|\(strollCounter)")
        return 18.0 + Double(hash % 271) / 10.0 // 18.0s – 45.0s calm rhythm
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

    private func resolvedClampedPlacement(from raw: PetPlacement) -> PetPlacement {
        let resolved = raw.resolvedPoint(orcaFrame: orcaAppKitFrame)
        let clamped: (x: Double, y: Double)
        if resolved.attachedToOrca, let orca = orcaAppKitFrame {
            clamped = PetGeometry.clampInsideRect(
                centerX: resolved.x,
                bottomY: resolved.y,
                spriteWidth: spriteWidth,
                spriteHeight: spriteHeight,
                rect: orca
            )
        } else {
            clamped = PetGeometry.clampAnchor(
                centerX: resolved.x,
                bottomY: resolved.y,
                spriteWidth: spriteWidth,
                spriteHeight: spriteHeight,
                screenFrames: screenFrames
            )
        }
        return PetPlacement(
            anchorX: clamped.x,
            anchorY: clamped.y,
            roamRadius: raw.roamRadius,
            relativeEdge: raw.relativeEdge,
            relativeOffsetX: raw.relativeOffsetX,
            relativeOffsetY: raw.relativeOffsetY,
            isRelativeToOrca: raw.isRelativeToOrca
        )
    }

    private func reapplyAnchoredPlacements() {
        for botId in Array(bots.keys) {
            guard var state = bots[botId], !state.isDragging, let raw = placements[botId] else { continue }
            let previousAnchorX = state.placement?.anchorX ?? raw.anchorX
            let runtime = resolvedClampedPlacement(from: raw)
            let deltaX = runtime.anchorX - previousAnchorX
            state.placement = runtime

            let boundingRect: CGRect
            if runtime.isRelativeToOrca == true, let orca = orcaAppKitFrame {
                boundingRect = orca
            } else {
                boundingRect = PetGeometry.bestScreenFrame(
                    for: CGPoint(x: runtime.anchorX, y: runtime.anchorY),
                    frames: screenFrames
                )
            }
            let range = PetGeometry.anchoredHorizontalRange(
                anchorX: runtime.anchorX,
                roamRadius: runtime.roamRadius,
                spriteWidth: spriteWidth,
                visibleFrame: boundingRect
            )
            state.anchoredX = min(max(state.anchoredX + deltaX, range.lo), range.hi)
            state.anchoredTargetX = min(max(state.anchoredTargetX + deltaX, range.lo), range.hi)
            state.anchoredY = runtime.anchorY
            bots[botId] = state
        }
    }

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
                            spriteWidth: spriteWidth,
                            dockEdge: config.dockEdge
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
        let runtimePlacement = placements[profile.id].map { resolvedClampedPlacement(from: $0) }
        let slot = SlotAllocator.allocateSlot(
            for: profile.id,
            occupied: occupiedFreeTargets(),
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: config.dockEdge
        )
        let anchorX = runtimePlacement?.anchorX ?? 0.0
        let anchorY = runtimePlacement?.anchorY ?? 0.0
        let initialPause = nextStrollPauseSec(for: profile.id)
        let botState = StageBotState(
            botId: profile.id,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: .roaming,
            x: slot,
            targetX: slot,
            freeHomeX: slot,
            placement: runtimePlacement,
            anchoredX: anchorX,
            anchoredTargetX: anchorX,
            anchoredY: anchorY,
            isDragging: false,
            dragStartedAt: nil,
            lastDropAt: nil,
            clickReactionStartedAt: nil,
            clickReactionEndsAt: nil,
            animation: .idle,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            savedReminderBubble: nil,
            taskStartedAt: nil,
            admittedAt: now,
            phaseEnteredAt: now,
            nextStrollAt: now + initialPause,
            nextDutyWaveAt: now + 20.0 + Double(StableHash.fnv1a64(profile.id) % 20),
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
        if isSimulated || state?.isSimulated == true {
            return 2
        }
        // Idle duty bot yields to any actively working/waiting bot
        if let state, (state.phase == .duty || state.phase == .entering(next: .duty)) {
            return 0
        }
        if config.dutyBot == botId && state == nil {
            return 0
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
                    existing.savedReminderBubble = nil
                    existing.activeTTSUtterance = nil
                }
            }

            switch existing.phase {
            case .leaving:
                let newSlot = SlotAllocator.allocateSlot(
                    for: botId,
                    occupied: occupiedFreeTargets(excluding: botId),
                    stageWidth: stageWidth,
                    spriteWidth: spriteWidth,
                    dockEdge: config.dockEdge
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
            spriteWidth: spriteWidth,
            dockEdge: config.dockEdge
        )
        let runtimePlacement = placements[botId].map { resolvedClampedPlacement(from: $0) }
        let offscreenMargin = spriteWidth * 0.5 + 14.0
        let distLeft = targetX
        let distRight = stageWidth - targetX
        let startX: Double = (distLeft <= distRight) ? -offscreenMargin : (stageWidth + offscreenMargin)
        let entryAnim: PetAnimationName = (startX < targetX) ? .runningRight : .runningLeft

        var botState = StageBotState(
            botId: botId,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: runtimePlacement != nil ? .roaming : .entering(next: target),
            x: runtimePlacement != nil ? targetX : startX,
            targetX: targetX,
            freeHomeX: targetX,
            placement: runtimePlacement,
            anchoredX: runtimePlacement?.anchorX ?? 0.0,
            anchoredTargetX: runtimePlacement?.anchorX ?? 0.0,
            anchoredY: runtimePlacement?.anchorY ?? 0.0,
            isDragging: false,
            dragStartedAt: nil,
            lastDropAt: nil,
            clickReactionStartedAt: nil,
            clickReactionEndsAt: nil,
            animation: entryAnim,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            savedReminderBubble: nil,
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
        if runtimePlacement != nil {
            applySteadyPhase(&botState, next: target, now: now)
        }
        bots[botId] = botState
    }

    private func nextRotatedStatusMessage(kind: BubbleKind, botId: String) -> String {
        messageRotationCounter &+= 1
        return config.statusMessages.message(
            for: kind,
            botId: botId,
            language: config.language,
            rotationCounter: messageRotationCounter
        )
    }

    private func applySteadyPhase(_ state: inout StageBotState, next: SteadyPhase, now: Double) {
        state.phaseEnteredAt = now

        switch next {
        case .working:
            state.phase = .working
            state.savedReminderBubble = nil
            if state.taskStartedAt == nil { state.taskStartedAt = now }
            setAnimation(&state, .running)
            if let utt = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now),
               utt.isPlaying {
                let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
                let hardTTL = utt.effectiveHardTTLSec
                let hardEnd = min(firstSeen + hardTTL, now + hardTTL)
                if hardEnd > now {
                    state.activeTTSUtterance = utt
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        wasStreamingTTS: true,
                        source: utt.source,
                        ttsDedupKey: utt.dedupKey,
                        createdAt: now,
                        expiresAt: min(hardEnd, now + max(config.bubbleDurationSec, utt.durationSec ?? 0.0)),
                        hardExpiresAt: hardEnd,
                        alpha: 1.0
                    )
                }
            }

        case .waiting:
            state.phase = .waiting
            setAnimation(&state, .waiting)
            let fallback = nextRotatedStatusMessage(kind: .waiting, botId: state.botId)
            let text = state.pendingMessage ?? fallback
            let waitingBubble = PetBubble(
                text: text,
                kind: .waiting,
                isFromTTS: false,
                wasStreamingTTS: false,
                createdAt: now,
                expiresAt: nil,
                hardExpiresAt: now + 3600.0,
                alpha: 1.0
            )
            state.bubble = waitingBubble
            state.savedReminderBubble = nil

        case .failed:
            state.phase = .failed
            state.savedReminderBubble = nil
            setAnimation(&state, .failed)
            let fallback = nextRotatedStatusMessage(kind: .failed, botId: state.botId)
            let text = state.pendingMessage ?? fallback
            let exp = now + Self.failedHoldSec
            state.bubble = PetBubble(
                text: text,
                kind: .failed,
                isFromTTS: false,
                wasStreamingTTS: false,
                createdAt: now,
                expiresAt: exp,
                hardExpiresAt: exp,
                alpha: 1.0
            )

        case .reviewing:
            state.phase = .reviewing
            state.savedReminderBubble = nil
            setAnimation(&state, .review)

            let matchedTTS = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now)
            let hold = min(TTSMatcher.maxDynamicHardTTLSec, matchedTTS?.durationSec ?? config.bubbleDurationSec)

            if let utt = matchedTTS {
                let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
                let hardTTL = utt.effectiveHardTTLSec
                let hardEnd = min(firstSeen + hardTTL, state.phaseEnteredAt + max(Self.maxReviewHoldSec, hardTTL))
                if hardEnd > now {
                    state.activeTTSUtterance = utt
                    if var existingBubble = state.bubble, existingBubble.isFromTTS, existingBubble.ttsDedupKey == utt.dedupKey {
                        existingBubble.hardExpiresAt = min(existingBubble.hardExpiresAt, hardEnd)
                        existingBubble.expiresAt = min(existingBubble.hardExpiresAt, now + hold)
                        existingBubble.wasStreamingTTS = existingBubble.wasStreamingTTS || utt.isPlaying
                        existingBubble.alpha = 1.0
                        state.bubble = existingBubble
                    } else {
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            wasStreamingTTS: utt.isPlaying,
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
                let hardEnd = min(existingBubble.hardExpiresAt, state.phaseEnteredAt + max(Self.maxReviewHoldSec, hold))
                existingBubble.hardExpiresAt = hardEnd
                existingBubble.expiresAt = min(hardEnd, now + hold)
                existingBubble.alpha = 1.0
                state.bubble = existingBubble
            } else {
                let fallback = nextRotatedStatusMessage(kind: .done, botId: state.botId)
                let text = state.pendingMessage ?? fallback
                let exp = now + hold
                state.bubble = PetBubble(
                    text: text,
                    kind: .done,
                    isFromTTS: false,
                    wasStreamingTTS: false,
                    createdAt: now,
                    expiresAt: exp,
                    hardExpiresAt: exp,
                    alpha: 1.0
                )
            }

        case .duty:
            state.phase = .duty
            state.bubble = nil
            state.savedReminderBubble = nil
            state.activeTTSUtterance = nil
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 22.0
            setAnimation(&state, .idle)

        case .roaming:
            state.phase = .roaming
            state.savedReminderBubble = nil
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 22.0
            state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
            setAnimation(&state, .idle)
        }
    }

    private func syncTTSIntoActiveBots(now: Double, preferredDurationByBot: [String: Double] = [:]) {
        // On-demand appearance when an eligible absent bot actively starts speaking via TTS
        if let playingUtt = ttsMatcher.currentPlaying,
           playingUtt.isPlaying,
           playingUtt.source != "pet-click",
           !hiddenBots.contains(playingUtt.botId),
           bots[playingUtt.botId] == nil,
           isBotEligibleForScope(playingUtt.botId, now: now),
           ttsMatcher.bestUtterance(for: playingUtt.botId, taskStartedAt: nil, now: now)?.dedupKey == playingUtt.dedupKey {
            let firstSeen = ttsMatcher.firstSeenAt(for: playingUtt.dedupKey) ?? now
            let hardEnd = firstSeen + playingUtt.effectiveHardTTLSec
            if hardEnd > now {
                enterOrTransition(botId: playingUtt.botId, to: .reviewing, message: playingUtt.text, isSimulated: false, now: now)
            }
        }

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            guard let utt = ttsMatcher.bestUtterance(for: botId, taskStartedAt: state.taskStartedAt, now: now) else {
                continue
            }

            // Click-speech synchronization: renew active click bubble while speaking, suppress duplicate queued echoes
            if utt.source == "pet-click" {
                if var curBubble = state.bubble, curBubble.source == "pet-click" {
                    if utt.isPlaying || utt.isSynthesizing {
                        let renewed = min(curBubble.hardExpiresAt, now + Self.clickSpeechRenewHoldSec)
                        curBubble.expiresAt = max(curBubble.expiresAt ?? renewed, renewed)
                        state.bubble = curBubble
                        bots[botId] = state
                    }
                    continue
                }
                if let recentClick = recentClickSpeechByBot[botId], (now - recentClick.clickedAt) < 15.0 {
                    ttsMatcher.markConsumed(utt, now: now)
                    continue
                }
            }

            let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
            let hardTTL = utt.effectiveHardTTLSec
            let hardEnd = firstSeen + hardTTL
            guard hardEnd > now else {
                ttsMatcher.markConsumed(utt, now: now)
                continue
            }

            let hold = min(hardTTL, preferredDurationByBot[botId] ?? utt.durationSec ?? config.bubbleDurationSec)

            switch state.phase {
            case .working:
                if utt.isPlaying || utt.isPushed || (now - utt.at <= 4.0) {
                    if state.bubble?.ttsDedupKey != utt.dedupKey {
                        state.activeTTSUtterance = utt
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            wasStreamingTTS: utt.isPlaying,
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
                // Never clobber an active user click bubble with a stale late TTS poll
                if state.bubble?.source == "pet-click" {
                    break
                }
                let withinUpgradeWindow = (now - state.phaseEnteredAt) <= Self.lateTTSUpgradeWindowSec
                let isDifferentTTS = state.bubble?.ttsDedupKey != utt.dedupKey
                if (state.bubble?.isFromTTS != true && withinUpgradeWindow) || (isDifferentTTS && (utt.isPlaying || utt.isPushed)) {
                    let cappedHard = min(hardEnd, state.phaseEnteredAt + max(Self.maxReviewHoldSec, hardTTL))
                    if cappedHard > now {
                        state.activeTTSUtterance = utt
                        state.bubble = PetBubble(
                            text: utt.text,
                            kind: .tts,
                            isFromTTS: true,
                            wasStreamingTTS: utt.isPlaying,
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
                    preserveWaitingReminderIfNeeded(&state)
                    state.activeTTSUtterance = utt
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        wasStreamingTTS: utt.isPlaying,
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
        state.savedReminderBubble = nil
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

    private func relayoutFreeSlots() {
        let freeIds = bots.values
            .filter { $0.phase != .leaving && !$0.isAnchored }
            .map { $0.botId }
        guard !freeIds.isEmpty else { return }
        let existingX = Dictionary(uniqueKeysWithValues: freeIds.compactMap { id in
            bots[id].map { (id, $0.freeHomeX) }
        })
        let laidOut = SlotAllocator.relayoutSlots(
            botIds: freeIds,
            existingX: existingX,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: config.dockEdge
        )
        for (botId, newX) in laidOut {
            guard var state = bots[botId] else { continue }
            state.freeHomeX = newX
            state.targetX = newX
            if case .entering = state.phase {
                // keep walking to updated slot
            } else {
                state.x = newX
            }
            bots[botId] = state
        }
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
