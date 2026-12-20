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
    case asking
    case blocked
    case failed
    case done
    case idle

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working", "running", "active": self = .working
        case "waiting", "needs-you", "needs_you": self = .waiting
        case "asking", "ask", "permission", "elicitation", "approval": self = .asking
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
    case asking
    case failed
    case interaction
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
    /// Sanitized directory basename of the winning session (<= 24 chars, never a full path).
    public var cwdBasename: String?
    /// Concurrent session badge text (e.g. `"×2"`) when `badgeCount >= 2`.
    public var badgeLabel: String?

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
        alpha: Double = 1.0,
        cwdBasename: String? = nil,
        badgeLabel: String? = nil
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
        self.cwdBasename = cwdBasename
        self.badgeLabel = badgeLabel
    }

    public var effectiveExpiresAt: Double? {
        if (kind == .waiting || kind == .asking) && !isFromTTS && expiresAt == nil {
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
    public var activity: BotActivityKind? = nil
    public var toolCallsInTurn: Int = 0
    public var lastTurnId: String? = nil
    /// Explicit facing override (`true` = right, `false` = left, `nil` = derive from animation).
    public var facingOverride: Bool? = nil
    public var peekEdge: PeekEdge = .none
    public var peekRevealed: Bool = false
    public var hostApp: String? = nil
    public var activeInteractionId: String? = nil
    public var peekHoverStartedAt: Double? = nil
    public var peekHoverEndedAt: Double? = nil
    public var peekAutoHideAfterAt: Double? = nil
    // v0.5.0 Snapshot projection & movement metadata (defaults preserve legacy callers)
    public var target: PetTarget? = nil
    public var harness: HarnessID? = nil
    public var urgency: UrgencyLevel = .idle
    public var activeSessionCount: Int = 0
    public var badgeCount: Int = 0
    public var badgeSpec: SessionBadgeSpec? = nil
    public var winningSessionKey: SessionKey? = nil
    public var winningHostBinding: HostBinding? = nil
    public var cwdBasename: String? = nil
    public var isPinned: Bool = false
    public var isVisibleOnStage: Bool = true
    public var temporarilyVisibleUnbound: Bool = false
    public var hostHintMessage: String? = nil
    public var matchedHostPID: Int32? = nil
    public var matchedHostBundleId: String? = nil
    public var visibilityReason: String? = nil
    public var isProjectedFromSnapshot: Bool = false
    public var isMoving: Bool = false
    public var lastDisplacementPt: Double = 0.0
    public var speechSuppressedByAsking: Bool = false
    public var preferredExtendedKey: String? = nil
    /// Non-nil strictly during the brief post-recall showcase window (never persisted, not a session TTL).
    public var recallShowcaseUntil: Double? = nil
    /// True strictly for the ephemeral onboarding guide pet (`stage-guide`); never registered or persisted.
    public var isEphemeralGuide: Bool = false

    public var isAnchored: Bool {
        placement != nil
    }

    public var resolvedFacing: String {
        if isMoving {
            switch animation {
            case .runningLeft: return "left"
            case .runningRight: return "right"
            default: break
            }
        }
        if let override = facingOverride {
            return override ? "right" : "left"
        }
        switch animation {
        case .runningLeft: return "left"
        case .runningRight: return "right"
        default: return "right"
        }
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
            "activity": activity?.rawValue as Any? ?? NSNull(),
            "tool_count": toolCallsInTurn,
            "facing": resolvedFacing,
            "peek_edge": peekEdge.rawValue,
            "peek_revealed": peekRevealed,
            "host_app": hostApp as Any? ?? NSNull(),
            "active_interaction_id": activeInteractionId as Any? ?? NSNull(),
            "x": (x * 10.0).rounded() / 10.0,
            "target_x": (targetX * 10.0).rounded() / 10.0,
            "anchored": isAnchored,
            "dragging": isDragging,
            "resident": isResident,
            "simulated": isSimulated,
            "animation": animation.rawValue,
            "frame_index": frameIndex,
            "is_moving": isMoving,
            "preferred_extended_key": preferredExtendedKey as Any? ?? NSNull(),
            "urgency": urgency.wireName,
            "active_session_count": activeSessionCount,
            "badge_count": badgeCount,
            "badge_label": badgeSpec?.label as Any? ?? NSNull(),
            "cwd_basename": cwdBasename as Any? ?? NSNull(),
            "pinned": isPinned,
            "visible": isVisibleOnStage,
            "visibility_reason": visibilityReason as Any? ?? NSNull(),
            "temporarily_visible_unbound": temporarilyVisibleUnbound,
            "host_hint": hostHintMessage as Any? ?? NSNull(),
            "speech_suppressed_by_asking": speechSuppressedByAsking,
            "harness": harness?.rawValue as Any? ?? NSNull(),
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
    let peekEdge: PeekEdge
    let peekRevealed: Bool
}

private struct ActiveInteractionRecord {
    let interaction: StageInteraction
    var replyDueAt: Double?
    var replyDelivered: Bool
}

public final class StageStateMachine: @unchecked Sendable {
    public static let enterSpeedPtPerSec: Double = 185.0
    public static let leaveSpeedPtPerSec: Double = 195.0
    public static let collabMoveSpeedPtPerSec: Double = 140.0
    public static let strollSpeedPtPerSec: Double = 38.0
    public static let bubbleFadeOutSec: Double = 0.6
    public static let bubblePopInSec: Double = 0.15
    public static let landingSquashSec: Double = 0.18
    public static let waitingDimAfterSec: Double = 20.0
    public static let waitingDimmedAlpha: Double = 0.55
    public static let failedHoldSec: Double = 5.0
    public static let proudHoldSec: Double = 5.0
    public static let bigTaskToolThreshold: Int = 8
    public static let asyncAskWindowSec: Double = 5.0
    public static let interactionDefaultDurationSec: Double = 7.0
    public static let interactionReplyDelaySec: Double = 1.2
    public static let maxInteractionPairSpacingPt: Double = 240.0
    public static let collabDurationSec: Double = 4.5
    public static let collabPairWindowSec: Double = 4.0
    public static let collabGlobalCooldownSec: Double = 120.0
    public static let collabPairCooldownSec: Double = 300.0
    public static let peekRevealDelaySec: Double = 0.15
    public static let peekHideDelaySec: Double = 0.30
    public static let peekAutoHideAfterDoneSec: Double = 10.0
    public static let ttsPostPlayHoldSec: Double = 2.5
    public static let clickSpeechRenewHoldSec: Double = 1.5
    public static let maxReviewHoldSec: Double = 14.0
    public static let maxBubbleHardTTLSec: Double = 14.0
    public static let externalActiveTTLSec: Double = 20.0 * 60.0
    public static let lateTTSUpgradeWindowSec: Double = 6.0
    public static let clickBubbleDurationSec: Double = 4.2
    public static let clickReactionDurationSec: Double = 1.15
    public static let clickHopDurationSec: Double = 0.42
    public static let recallShowcaseDurationSec: Double = 6.0

    public private(set) var config: StageConfig
    public private(set) var stageWidth: Double
    public private(set) var orcaAppKitFrame: CGRect?
    public private(set) var screenFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    public private(set) var bots: [String: StageBotState] = [:]
    /// Raw persisted placements (never overwritten by temporary clamping when a monitor is unplugged).
    public private(set) var placements: [String: PetPlacement] = [:]
    public private(set) var persistedPeekEdges: [String: PeekEdge] = [:]
    public private(set) var hiddenBots: Set<String> = []
    public let registry: BotRegistry
    public let ttsMatcher: TTSMatcher
    public let clickCooldownGate: ClickCooldownGate
    public let clickPhraseBank: ClickPhraseBank
    public private(set) var focusedBot: String?
    public private(set) var engagedAtByBot: [String: Double] = [:]
    public private(set) var activeHost: String? = "orca"
    public private(set) var lastSnapshot: Snapshot? = nil
    public private(set) var lastDisplayDecision: StageDisplayDecision? = nil
    public private(set) var isStageVisible: Bool = true
    public private(set) var stageVisibilityReason: String = "idle"
    public private(set) var unrecognizedHostHints: [String: String] = [:]
    private var hasScopeContext: Bool = false
    private var lastOrcaSplitNamedBots: Bool? = nil
    private var recallVisibilityUntil: Double? = nil
    private var activeAskingSessionByEntity: [String: (sessionKey: SessionKey, turnId: String?, dedupeKey: String)] = [:]
    private var lastProjectedUrgencyByEntity: [String: UrgencyLevel] = [:]

    private let stateStore: PetStateStore?
    private var frameDurationsProvider: (String, PetAnimationName) -> [Double]
    private var strollCounter: UInt64 = 0
    private var messageRotationCounter: UInt64 = 0
    private var dragRollbacks: [String: DragRollbackSnapshot] = [:]
    private var recentClickSpeechByBot: [String: (phrase: String, clickedAt: Double)] = [:]
    private var activeInteractionsById: [String: ActiveInteractionRecord] = [:]
    private var interactionSeq: UInt64 = 0
    private var pendingSoundAlerts: [SoundAlertEvent] = []
    private var emittedSoundKeys: [String: Double] = [:]
    private var askingEpisodeByBot: [String: String] = [:]
    private var soundEpisodeSeq: UInt64 = 0
    private var recentWorkEndByBot: [String: Double] = [:]
    private var lastGlobalCollabAt: Double = -.greatestFiniteMagnitude
    private var lastPairCollabAt: [String: Double] = [:]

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
            self.persistedPeekEdges = persisted.peekEdges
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

    public var visibleBots: [String: StageBotState] {
        bots.filter { $0.value.isVisibleOnStage }
    }

    public var orderedVisibleBots: [StageBotState] {
        orderedBots.filter { $0.isVisibleOnStage }
    }

    /// Returns `nil` whenever the bot is actively displacing horizontally so locomotion frames never mix with static office poses.
    public func preferredExtendedKey(for botId: String) -> String? {
        guard let state = bots[botId], !state.isMoving else { return nil }
        return state.preferredExtendedKey ?? state.activity?.rawValue
    }

    public func effectiveRuntimeState(for snapshot: Snapshot, now: Double) -> StageRuntimeState {
        if snapshot.runtimeState == .disabled || (!config.enabled && !config.paused) {
            return .disabled
        }
        if snapshot.runtimeState == .paused || config.isPaused(at: now) {
            return .paused
        }
        return .running
    }

    /// Preserves namespaced Orca bot IDs (`"orca:<slug>"`) verbatim while normalizing plain slugs and harness IDs.
    public static func normalizeEntityId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            guard let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: trimmed) else {
                return nil
            }
            return "\(HarnessIdNormalizer.orcaEntityPrefix)\(orcaSlug)"
        }
        return BotIdNormalizer.normalize(trimmed)
    }

    /// Returns `true` when an active asking state or reminder must be protected from done/proud/collab/TTS overwrites.
    public static func isProtectedAskingState(_ state: StageBotState) -> Bool {
        if state.urgency == .asking { return true }
        if state.bubble?.kind == .asking { return true }
        if state.savedReminderBubble?.kind == .asking { return true }
        if state.activity == .asking && (state.phase == .waiting || state.phase == .entering(next: .waiting)) {
            return true
        }
        return false
    }

    /// Returns `true` when any visible pet needs 60fps smooth motion (walking, dragging, landing squash, hop, bubble fade/pop-in).
    /// When `false`, the render timer can relax to low-power 8–10Hz cadence matching sprite frame changes.
    public func needsHighRefreshRate(now: Double) -> Bool {
        if !isStageVisible {
            return false
        }
        if activeInteractionsById.values.contains(where: { record in
            guard now < record.interaction.expiresAt else { return false }
            let fromVisible = bots[record.interaction.fromBot]?.isVisibleOnStage ?? false
            let toVisible = bots[record.interaction.toBot]?.isVisibleOnStage ?? false
            return fromVisible || toVisible
        }) {
            return true
        }
        for state in bots.values where state.isVisibleOnStage {
            if state.isDragging { return true }
            if state.isMoving { return true }
            // Keep high refresh ONLY during active peek slide/hover transitions (never lock 60fps on sustained `.asking`).
            if state.peekEdge != .none {
                if (state.peekHoverStartedAt != nil && !state.peekRevealed)
                    || (state.peekHoverEndedAt != nil && state.peekRevealed) {
                    return true
                }
            }
            if let dropAt = state.lastDropAt, (now - dropAt) <= Self.landingSquashSec + 0.04 { return true }
            if let reactEnd = state.clickReactionEndsAt, now < reactEnd { return true }
            switch state.phase {
            case .entering, .leaving:
                return true
            case .working, .waiting, .failed, .reviewing, .roaming, .duty:
                if state.isAnchored {
                    if abs(state.anchoredTargetX - state.anchoredX) > 1.0 && (state.phase == .roaming || state.phase == .duty) {
                        return true
                    }
                } else {
                    if abs(state.targetX - state.x) > 1.0 { return true }
                }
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
            if !next.paused {
                clearAllBubbles(now: now)
            }
            if isStageVisible {
                isStageVisible = false
                stageVisibilityReason = next.paused ? "paused" : "disabled"
                for botId in Array(bots.keys) {
                    guard var st = bots[botId] else { continue }
                    st.isVisibleOnStage = false
                    st.visibilityReason = stageVisibilityReason
                    st.isMoving = false
                    st.lastDisplacementPt = 0.0
                    bots[botId] = st
                }
            }
        } else if !next.isPaused(at: now) && (stageVisibilityReason == "paused" || stageVisibilityReason == "disabled") {
            isStageVisible = true
            stageVisibilityReason = "resumed"
            for botId in Array(bots.keys) {
                guard var st = bots[botId] else { continue }
                if !isEntityHidden(entityId: botId, snapshotHidden: false) {
                    st.isVisibleOnStage = true
                    st.visibilityReason = "resumed"
                }
                bots[botId] = st
            }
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

        if !next.interactionEffectsEnabled {
            clearAllInteractions()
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
            if state.activeInteractionId != nil { continue }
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
    public func handleEvent(
        bot rawBotId: String,
        displayName: String? = nil,
        state: AgentEventState,
        outcome: String? = nil,
        message: String? = nil,
        origin: PetEventOrigin = .orca,
        sourceLabel: String? = nil,
        isSimulated: Bool = false,
        activity: BotActivityKind? = nil,
        toolName: String? = nil,
        toolCount: Int? = nil,
        bigTask: Bool? = nil,
        asyncAskTs: TimeInterval? = nil,
        hostApp: String? = nil,
        turnId: String? = nil,
        now: Double
    ) -> String? {
        handleAgentStatus(
            bot: rawBotId,
            displayName: displayName,
            state: state,
            outcome: outcome,
            message: message,
            origin: origin,
            sourceLabel: sourceLabel,
            isSimulated: isSimulated,
            activity: activity,
            toolName: toolName,
            toolCount: toolCount,
            bigTask: bigTask,
            asyncAskTs: asyncAskTs,
            hostApp: hostApp,
            turnId: turnId,
            now: now
        )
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
        activity: BotActivityKind? = nil,
        toolName: String? = nil,
        toolCount: Int? = nil,
        bigTask: Bool? = nil,
        asyncAskTs: TimeInterval? = nil,
        hostApp: String? = nil,
        turnId: String? = nil,
        now: Double
    ) -> String? {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return nil }

        if hiddenBots.contains(botId) && !isSimulated {
            return botId
        }

        let isExplicitAsking = (state == .asking) || (activity == .asking)
        let effectiveState: AgentEventState
        if state == .done && outcome?.lowercased() == "failure" {
            effectiveState = .failed
        } else if state == .asking {
            effectiveState = .waiting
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

        let prevPhase = bots[botId]?.phase
        let prevTurnId = bots[botId]?.lastTurnId
        let prevToolCount = bots[botId]?.toolCallsInTurn ?? 0
        let prevActivity = bots[botId]?.activity
        let wasWorking: Bool = {
            guard let prevPhase else { return false }
            return prevPhase == .working || prevPhase == .entering(next: .working)
        }()
        let isStartingWorkFromRest: Bool = {
            guard let prevPhase else { return true }
            switch prevPhase {
            case .roaming, .duty, .leaving, .entering(next: .roaming), .entering(next: .duty):
                return true
            default:
                return false
            }
        }()

        let cleanTurnId: String? = {
            let trimmed = turnId?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }()
        let isNewTurn = (cleanTurnId != nil && cleanTurnId != prevTurnId)
            || (effectiveState == .working && isStartingWorkFromRest)
        let baseToolCount = isNewTurn ? 0 : prevToolCount

        let cleanToolName: String? = {
            let trimmed = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }()
        let classifiedActivity = activity ?? BotActivityKind.classify(toolName: cleanToolName)

        let cleanHostApp: String? = {
            let trimmed = hostApp?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }()

        let hasRecentAsyncAsk: Bool = {
            guard let askTs = asyncAskTs, askTs.isFinite else { return false }
            return askTs <= now + 2.0 && (now - askTs) <= Self.asyncAskWindowSec
        }()

        let cleanSource = PetEventOrigin.sanitizeSourceLabel(
            sourceLabel,
            fallback: origin == .orca ? "orca" : "external"
        )
        registry.registerRuntimeBot(id: botId, displayName: displayName)

        let isSuccessfulDone = (effectiveState == .done && outcome?.lowercased() != "failure")
        let computedDoneTools = max(baseToolCount, max(0, toolCount ?? 0))
        let promoteProud = isSuccessfulDone && (
            bigTask == true
            || computedDoneTools >= Self.bigTaskToolThreshold
            || classifiedActivity == .proud
        )

        var resolvedActivity: BotActivityKind? = nil
        var nextToolCount = baseToolCount

        switch effectiveState {
        case .working:
            if let explicitCount = toolCount, explicitCount >= 0 {
                nextToolCount = isNewTurn ? explicitCount : max(baseToolCount, explicitCount)
            } else if cleanToolName != nil {
                nextToolCount = baseToolCount + 1
            }
            if isExplicitAsking {
                resolvedActivity = .asking
            } else if let classifiedActivity {
                resolvedActivity = classifiedActivity
            } else if !isNewTurn {
                resolvedActivity = (prevActivity == .asking || prevActivity == .proud) ? nil : prevActivity
            }
            askingEpisodeByBot.removeValue(forKey: botId)

        case .waiting, .asking, .blocked:
            if isExplicitAsking {
                resolvedActivity = .asking
            } else if let classifiedActivity {
                resolvedActivity = classifiedActivity
            }

        case .done:
            resolvedActivity = promoteProud ? .proud : classifiedActivity
            nextToolCount = 0
            askingEpisodeByBot.removeValue(forKey: botId)

        case .failed, .idle:
            resolvedActivity = nil
            nextToolCount = 0
            askingEpisodeByBot.removeValue(forKey: botId)
        }

        // Pre-apply activity/tool metadata on existing bot so `applySteadyPhase` sees the exact state immediately.
        if effectiveState != .idle, var existing = bots[botId] {
            existing.activity = resolvedActivity
            existing.toolCallsInTurn = nextToolCount
            if let cleanTurnId {
                existing.lastTurnId = cleanTurnId
            } else if effectiveState == .done || effectiveState == .failed {
                existing.lastTurnId = nil
            }
            if let cleanHostApp {
                existing.hostApp = cleanHostApp
            }
            bots[botId] = existing
        }

        switch effectiveState {
        case .working:
            enterOrTransition(
                botId: botId,
                to: .working,
                message: nil,
                isSimulated: isSimulated,
                initialActivity: resolvedActivity,
                initialHostApp: cleanHostApp,
                now: now
            )
        case .waiting, .asking, .blocked:
            enterOrTransition(
                botId: botId,
                to: .waiting,
                message: message,
                isSimulated: isSimulated,
                initialActivity: resolvedActivity,
                initialHostApp: cleanHostApp,
                now: now
            )
        case .failed:
            enterOrTransition(
                botId: botId,
                to: .failed,
                message: message,
                isSimulated: isSimulated,
                initialActivity: nil,
                initialHostApp: cleanHostApp,
                now: now
            )
        case .done:
            enterOrTransition(
                botId: botId,
                to: .reviewing,
                message: message,
                isSimulated: isSimulated,
                initialActivity: resolvedActivity,
                initialHostApp: cleanHostApp,
                now: now
            )
        case .idle:
            if var existing = bots[botId] {
                if origin == .external {
                    existing.lastExternalHeartbeatAt = nil
                }
                existing.activity = nil
                existing.toolCallsInTurn = 0
                existing.lastTurnId = nil
                if existing.peekEdge != .none && wasWorking {
                    existing.peekAutoHideAfterAt = now + Self.peekAutoHideAfterDoneSec
                }
                bots[botId] = existing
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

            st.activity = resolvedActivity
            st.toolCallsInTurn = nextToolCount
            if let cleanTurnId {
                st.lastTurnId = cleanTurnId
            } else if effectiveState == .done || effectiveState == .failed {
                st.lastTurnId = nil
            }
            if let cleanHostApp {
                st.hostApp = cleanHostApp
            }

            if st.peekEdge != .none {
                if effectiveState == .working || effectiveState == .waiting || effectiveState == .blocked {
                    st.peekRevealed = true
                    st.peekAutoHideAfterAt = nil
                } else if effectiveState == .done || effectiveState == .failed {
                    if st.peekAutoHideAfterAt == nil {
                        st.peekAutoHideAfterAt = now + Self.peekAutoHideAfterDoneSec
                    }
                }
            }
            bots[botId] = st
        }

        // Sound alerts (strictly deduplicated & gated by config).
        if !isSimulated {
            if (isExplicitAsking && (effectiveState == .waiting || effectiveState == .blocked)) || (hasRecentAsyncAsk && effectiveState != .failed && effectiveState != .idle) {
                let ep: String
                if let cleanTurnId {
                    ep = "turn:\(cleanTurnId)"
                } else if let existingEp = askingEpisodeByBot[botId] {
                    ep = existingEp
                } else if let askTs = asyncAskTs, hasRecentAsyncAsk {
                    ep = "askts:\(Int(askTs.rounded()))"
                    askingEpisodeByBot[botId] = ep
                } else {
                    soundEpisodeSeq &+= 1
                    ep = "ep:\(soundEpisodeSeq)"
                    askingEpisodeByBot[botId] = ep
                }
                if config.askingSoundEnabled {
                    let dedupe = hasRecentAsyncAsk && asyncAskTs != nil
                        ? "\(botId)|async_ask|\(Int(asyncAskTs!.rounded()))"
                        : "\(botId)|asking|\(ep)"
                    enqueueSoundAlert(kind: .asking, dedupeKey: dedupe, botId: botId, now: now)
                }
            } else if isSuccessfulDone && config.doneSoundEnabled {
                soundEpisodeSeq &+= 1
                let ep = cleanTurnId.map { "turn:\($0)" } ?? "ep:\(soundEpisodeSeq)"
                enqueueSoundAlert(kind: .done, dedupeKey: "\(botId)|done|\(ep)", botId: botId, now: now)
            }
        }

        // Multi-bot concurrent collaboration soft inference (no fabricated bubbles).
        if !isSimulated && config.interactionEffectsEnabled {
            if wasWorking && (effectiveState == .waiting || effectiveState == .blocked || isSuccessfulDone) {
                recentWorkEndByBot[botId] = now
            }
            if effectiveState == .working && isStartingWorkFromRest {
                maybeTriggerInferredCollab(forStartingBot: botId, now: now)
            }
        }

        reconcileResidentAndDutyBots(now: now)
        return botId
    }

    // MARK: - Snapshot Projection (v0.5.0 Single-Source-of-Truth)

    private struct ProjectedEntityDescriptor {
        let entityId: String
        let target: PetTarget
        let harness: HarnessID
        let displayName: String
        let accentColorHex: String
        let urgency: UrgencyLevel
        let activity: BotActivityKind?
        let activeSessionCount: Int
        let badgeCount: Int
        let winningSession: SessionSnapshot?
        let hostBinding: HostBinding?
        let isPinned: Bool
        let isHidden: Bool
        let nestedAllSuppressed: Bool
        let isConnected: Bool
        let snapshotPeekEdge: PeekEdge
    }

    /// Projects an authoritative read-only `Snapshot` from `SessionStore` onto visual stage pets.
    /// Does NOT maintain any second session aggregation table, arbitration store, or TTL watchdog.
    @discardableResult
    public func applySnapshot(
        _ snapshot: Snapshot,
        displayDecision: StageDisplayDecision? = nil,
        emitSoundAlerts: Bool = true,
        immediateExit: Bool = false,
        now: Double? = nil
    ) -> StageProjectionReport {
        let t = now ?? (Double(snapshot.generatedAtMs) / 1000.0)
        let forceRecallVisible: Bool = {
            guard let until = recallVisibilityUntil else { return false }
            if t < until { return true }
            recallVisibilityUntil = nil
            return false
        }()
        return applySnapshotInternal(
            snapshot,
            displayDecision: displayDecision,
            emitSoundAlerts: emitSoundAlerts,
            immediateExit: immediateExit,
            ignoreSnapshotHidden: false,
            ignoreSnapshotRuntimeGate: false,
            recallShowcaseIds: [],
            recallShowcaseUntil: nil,
            forceVisibleForRecall: forceRecallVisible,
            now: t
        )
    }

    /// Re-projects the post-wake `Snapshot`, clears stale locomotion/movement flags so sprites never freeze mid-stride,
    /// clears expired recall showcase / ephemeral guide pets, and removes expired unpinned entities immediately.
    @discardableResult
    public func wake(
        snapshot: Snapshot,
        displayDecision: StageDisplayDecision? = nil,
        now: Double? = nil
    ) -> StageProjectionReport {
        let t = now ?? (Double(snapshot.generatedAtMs) / 1000.0)
        recallVisibilityUntil = nil
        bots.removeValue(forKey: BotRegistry.onboardingGuideProfileId)
        for botId in Array(bots.keys) {
            if let until = bots[botId]?.recallShowcaseUntil, t >= until {
                var st = bots[botId]!
                st.recallShowcaseUntil = nil
                bots[botId] = st
            }
        }
        let report = applySnapshotInternal(
            snapshot,
            displayDecision: displayDecision,
            emitSoundAlerts: true,
            immediateExit: true,
            ignoreSnapshotHidden: false,
            ignoreSnapshotRuntimeGate: false,
            recallShowcaseIds: [],
            recallShowcaseUntil: nil,
            forceVisibleForRecall: false,
            now: t
        )
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            if !state.isDragging {
                if !state.isAnchored && state.phase != .leaving {
                    state.x = state.targetX
                }
                if case .entering(let next) = state.phase {
                    state.phase = .entering(next: next)
                    applySteadyPhase(&state, next: next, now: t)
                }
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: t)
            }
            bots[botId] = state
        }
        return report
    }

    /// Reversible pause: hides pets and freezes motion while preserving placements, pins, hidden flags, and `asking` state.
    public func pause(durationSec: Double? = nil, now: Double) {
        let until: Double? = {
            guard let durationSec, durationSec.isFinite, durationSec > 0.0 else { return nil }
            return now + durationSec
        }()
        recallVisibilityUntil = nil
        config = config.paused(until: until)
        isStageVisible = false
        stageVisibilityReason = "paused"
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            state.isVisibleOnStage = false
            state.visibilityReason = "paused"
            state.isMoving = false
            state.lastDisplacementPt = 0.0
            if !state.isDragging && state.phase == .working {
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            }
            bots[botId] = state
        }
    }

    /// Resumes from pause without losing placements, pins, hidden flags, or `asking` reminders.
    public func resume(now: Double) {
        config = config.resumed()
        if let lastSnapshot {
            _ = applySnapshotInternal(
                lastSnapshot,
                displayDecision: (lastDisplayDecision?.reason == "paused" || lastDisplayDecision?.reason == "disabled") ? nil : lastDisplayDecision,
                emitSoundAlerts: false,
                immediateExit: false,
                ignoreSnapshotHidden: false,
                ignoreSnapshotRuntimeGate: true,
                recallShowcaseIds: [],
                recallShowcaseUntil: nil,
                forceVisibleForRecall: false,
                now: now
            )
            return
        }
        isStageVisible = true
        stageVisibilityReason = "resumed"
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            if !isEntityHidden(entityId: botId, snapshotHidden: false) {
                state.isVisibleOnStage = true
                state.visibilityReason = "resumed"
            }
            bots[botId] = state
        }
    }

    /// Explicit user recovery action: restores `enabled`, cancels manual and timed pause, unhides all pets,
    /// clears all custom anchors and edge-peeks, preserves skins and pins, briefly showcases connected and
    /// previously hidden entities (or shows the ephemeral onboarding guide when empty), still obeys
    /// `screen_locked` / `fullscreen_occluded`, and never replays sound alerts.
    /// Legacy `resetPositions(now:)` remains untouched.
    /// Note: Slice 13 must persist the restored config/state and update `SnapshotContext`.
    @discardableResult
    public func recallAllPets(now: Double) -> StageRecallResult {
        let restoredEnabled = !config.enabled
        let cancelledPause = config.paused || config.pauseUntil != nil || lastSnapshot?.runtimeState == .paused
        let clearedAnchorCount = placements.count
        let clearedPeekCount = persistedPeekEdges.count

        let previouslyHiddenLocal = hiddenBots
        var previouslyHidden = previouslyHiddenLocal
        if let lastSnapshot {
            for harness in lastSnapshot.harnesses {
                if harness.hidden {
                    previouslyHidden.insert(harness.harness.rawValue)
                }
                if harness.harness.isOrca && lastSnapshot.orcaSplitNamedBots {
                    for bot in harness.namedBots where bot.hidden {
                        previouslyHidden.insert("\(HarnessIdNormalizer.orcaEntityPrefix)\(bot.botId)")
                    }
                }
            }
        }

        // Restore enabled=true and cancel both manual & timed pause; preserve skins and pins intact.
        config = config.resumed()

        // Clear all hidden flags, anchors, edge-peeks, and drag rollbacks; never wipe sound dedup caches.
        hiddenBots.removeAll()
        placements.removeAll()
        persistedPeekEdges.removeAll()
        dragRollbacks.removeAll()
        persistState()

        let externalSuppressionReason: String? = {
            if let r = lastDisplayDecision?.reason, r == "screen_locked" || r == "fullscreen_occluded" {
                return r
            }
            if let r = lastSnapshot?.visibilityReason, r == "screen_locked" || r == "fullscreen_occluded" {
                return r
            }
            return nil
        }()
        let isExternallySuppressed = (externalSuppressionReason != nil)
        let showcaseDeadline = now + Self.recallShowcaseDurationSec
        recallVisibilityUntil = showcaseDeadline

        var showcaseIds = Set<String>()
        if let lastSnapshot {
            let descriptors = expandSnapshotDescriptors(lastSnapshot, ignoreSnapshotHidden: true)
            for desc in descriptors {
                let wasHidden = previouslyHidden.contains(desc.entityId) || {
                    guard let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: desc.entityId),
                          !HarnessIdNormalizer.isHarnessOrAlias(slug) else {
                        return false
                    }
                    return previouslyHiddenLocal.contains(slug)
                }()
                if (!desc.nestedAllSuppressed || desc.isPinned || wasHidden) && (desc.isConnected || wasHidden) {
                    showcaseIds.insert(desc.entityId)
                }
            }
            _ = applySnapshotInternal(
                lastSnapshot,
                displayDecision: lastDisplayDecision,
                emitSoundAlerts: false,
                immediateExit: true,
                ignoreSnapshotHidden: true,
                ignoreSnapshotRuntimeGate: true,
                recallShowcaseIds: showcaseIds,
                recallShowcaseUntil: showcaseDeadline,
                forceVisibleForRecall: !isExternallySuppressed,
                now: now
            )
        } else {
            reconcileResidentAndDutyBots(now: now)
            // Briefly re-summon previously hidden legacy bots so recall reveals what was hidden.
            for hiddenId in previouslyHiddenLocal.sorted() where bots[hiddenId] == nil {
                guard BotRegistry.isPersistable(botId: hiddenId) else { continue }
                let profile = registry.profile(for: hiddenId, config: config)
                bots[hiddenId] = StageBotState(
                    botId: hiddenId,
                    displayName: profile.displayName,
                    accentColorHex: profile.accentColorHex,
                    phase: .roaming,
                    x: stageWidth * 0.5,
                    targetX: stageWidth * 0.5,
                    freeHomeX: stageWidth * 0.5,
                    placement: nil,
                    anchoredX: 0.0,
                    anchoredTargetX: 0.0,
                    anchoredY: 0.0,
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
                    nextStrollAt: now + nextStrollPauseSec(for: hiddenId),
                    nextDutyWaveAt: nil,
                    dutyWaveEndsAt: nil,
                    activeTTSUtterance: nil,
                    pendingMessage: nil,
                    isSimulated: false,
                    isResident: false,
                    isVisibleOnStage: !isExternallySuppressed,
                    visibilityReason: externalSuppressionReason ?? "recalled",
                    recallShowcaseUntil: showcaseDeadline
                )
                showcaseIds.insert(hiddenId)
            }
            isStageVisible = !isExternallySuppressed
            stageVisibilityReason = externalSuppressionReason ?? "recalled"
            for botId in Array(bots.keys) {
                guard var st = bots[botId] else { continue }
                st.isVisibleOnStage = !isExternallySuppressed
                st.visibilityReason = externalSuppressionReason ?? "recalled"
                bots[botId] = st
            }
        }

        // Empty set: spawn ephemeral onboarding guide pet (never registered or persisted).
        var showedGuide = false
        if bots.isEmpty {
            let guide = BotRegistry.onboardingGuideProfile(language: config.language, config: config)
            let guideText = BotRegistry.onboardingGuideMessage(language: config.language)
            bots[guide.id] = StageBotState(
                botId: guide.id,
                displayName: guide.displayName,
                accentColorHex: guide.accentColorHex,
                phase: .roaming,
                x: stageWidth * 0.5,
                targetX: stageWidth * 0.5,
                freeHomeX: stageWidth * 0.5,
                placement: nil,
                anchoredX: 0.0,
                anchoredTargetX: 0.0,
                anchoredY: 0.0,
                isDragging: false,
                dragStartedAt: nil,
                lastDropAt: nil,
                clickReactionStartedAt: nil,
                clickReactionEndsAt: nil,
                animation: .idle,
                frameIndex: 0,
                frameElapsed: 0.0,
                bubble: PetBubble(
                    text: guideText,
                    kind: .chat,
                    isFromTTS: false,
                    wasStreamingTTS: false,
                    source: "onboarding-guide",
                    createdAt: now,
                    expiresAt: showcaseDeadline,
                    hardExpiresAt: showcaseDeadline,
                    alpha: 1.0
                ),
                savedReminderBubble: nil,
                taskStartedAt: nil,
                admittedAt: now,
                phaseEnteredAt: now,
                nextStrollAt: now + nextStrollPauseSec(for: guide.id),
                nextDutyWaveAt: nil,
                dutyWaveEndsAt: nil,
                activeTTSUtterance: nil,
                pendingMessage: nil,
                isSimulated: false,
                isResident: false,
                isVisibleOnStage: !isExternallySuppressed,
                visibilityReason: externalSuppressionReason ?? "recalled",
                recallShowcaseUntil: showcaseDeadline,
                isEphemeralGuide: true
            )
            showedGuide = true
        } else {
            bots.removeValue(forKey: BotRegistry.onboardingGuideProfileId)
        }

        // Reset all placements & edge-peeks cleanly onto safe non-overlapping slots within current stage bounds.
        let botIds = bots.keys.sorted()
        let effectiveEdge = SlotAllocator.effectiveDockEdge(
            for: config.displayMode,
            configured: config.dockEdge
        )
        let laidOut = SlotAllocator.relayoutSlots(
            botIds: botIds,
            existingX: [:],
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: effectiveEdge
        )
        for botId in botIds {
            guard var state = bots[botId], let slot = laidOut[botId] else { continue }
            state.placement = nil
            state.isDragging = false
            state.dragStartedAt = nil
            state.peekEdge = .none
            state.peekRevealed = false
            state.peekHoverStartedAt = nil
            state.peekHoverEndedAt = nil
            state.peekAutoHideAfterAt = nil
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            bots[botId] = state
        }

        return StageRecallResult(
            restoredEnabled: restoredEnabled,
            cancelledPause: cancelledPause,
            unhiddenEntityIds: previouslyHidden.sorted(),
            clearedAnchorCount: clearedAnchorCount,
            clearedPeekCount: clearedPeekCount,
            showcasedEntityIds: bots.values.filter { $0.recallShowcaseUntil != nil && !$0.isEphemeralGuide }.map(\.botId).sorted(),
            showedOnboardingGuide: showedGuide,
            visible: isStageVisible,
            visibilityReason: stageVisibilityReason,
            showcaseUntil: recallVisibilityUntil
        )
    }

    public func setPinned(target: PetTarget, pinned: Bool, now: Double) {
        switch target {
        case .harness(let harness):
            config = config.pinning(botId: harness.rawValue, pinned: pinned)
        case .orcaBot(let botId):
            let trimmed = botId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candidate = trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix)
                ? trimmed
                : "\(HarnessIdNormalizer.orcaEntityPrefix)\(trimmed)"
            guard let entityKey = Self.normalizeEntityId(candidate),
                  let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: entityKey) else {
                break
            }
            // Write canonical `orca:<slug>` directly so colon prefix is preserved regardless of legacy flat normalizers.
            var set = Set(config.pinnedBots)
            if pinned {
                set.insert(entityKey)
            } else {
                set.remove(entityKey)
                if !HarnessIdNormalizer.isHarnessOrAlias(slug) {
                    set.remove(slug)
                }
            }
            config.pinnedBots = set.sorted()
        }
        if let lastSnapshot {
            _ = applySnapshotInternal(
                lastSnapshot,
                displayDecision: lastDisplayDecision,
                emitSoundAlerts: false,
                immediateExit: !pinned,
                ignoreSnapshotHidden: false,
                ignoreSnapshotRuntimeGate: false,
                recallShowcaseIds: [],
                recallShowcaseUntil: nil,
                forceVisibleForRecall: false,
                now: now
            )
        } else if var state = bots[target.identifier] {
            state.isPinned = pinned
            bots[target.identifier] = state
        }
    }

    public func setHidden(target: PetTarget, hidden: Bool, now: Double) {
        if hidden {
            hideBot(botId: target.identifier, now: now)
        } else {
            unhideBot(botId: target.identifier, now: now)
            if case .orcaBot(let slug) = target,
               let norm = BotIdNormalizer.normalize(slug),
               !HarnessIdNormalizer.isHarnessOrAlias(norm),
               hiddenBots.remove(norm) != nil {
                persistState()
            }
            if let lastSnapshot {
                _ = applySnapshotInternal(
                    lastSnapshot,
                    displayDecision: lastDisplayDecision,
                    emitSoundAlerts: false,
                    immediateExit: false,
                    ignoreSnapshotHidden: false,
                    ignoreSnapshotRuntimeGate: false,
                    recallShowcaseIds: [],
                    recallShowcaseUntil: nil,
                    forceVisibleForRecall: false,
                    now: now
                )
            }
        }
    }

    public func unpeek(target: PetTarget, now: Double) {
        setPeekEdge(botId: target.identifier, edge: .none, now: now)
    }

    public func freeRoam(target: PetTarget, now: Double) {
        setFreeRoam(botId: target.identifier, now: now)
    }

    public func resetAllProjectionState(now: Double) {
        clearAllInteractions()
        bots.removeAll()
        ttsMatcher.clearAll()
        dragRollbacks.removeAll()
        activeAskingSessionByEntity.removeAll()
        lastProjectedUrgencyByEntity.removeAll()
        emittedSoundKeys.removeAll()
        pendingSoundAlerts.removeAll()
        askingEpisodeByBot.removeAll()
        recentWorkEndByBot.removeAll()
        recentClickSpeechByBot.removeAll()
        lastSnapshot = nil
        lastDisplayDecision = nil
        lastOrcaSplitNamedBots = nil
        recallVisibilityUntil = nil
        unrecognizedHostHints.removeAll()
        isStageVisible = !config.isPaused(at: now) && config.enabled
        stageVisibilityReason = isStageVisible ? "idle" : (config.paused ? "paused" : "disabled")
        reconcileResidentAndDutyBots(now: now)
    }

    private func applySnapshotInternal(
        _ snapshot: Snapshot,
        displayDecision: StageDisplayDecision?,
        emitSoundAlerts: Bool,
        immediateExit: Bool,
        ignoreSnapshotHidden: Bool,
        ignoreSnapshotRuntimeGate: Bool,
        recallShowcaseIds: Set<String>,
        recallShowcaseUntil: Double?,
        forceVisibleForRecall: Bool,
        now: Double
    ) -> StageProjectionReport {
        let orcaSplitChanged = (lastOrcaSplitNamedBots != nil && lastOrcaSplitNamedBots != snapshot.orcaSplitNamedBots)
        lastOrcaSplitNamedBots = snapshot.orcaSplitNamedBots
        lastSnapshot = snapshot
        lastDisplayDecision = displayDecision

        let runtimeState: StageRuntimeState = ignoreSnapshotRuntimeGate
            ? (config.isPaused(at: now) ? .paused : (config.enabled ? .running : .disabled))
            : effectiveRuntimeState(for: snapshot, now: now)
        let isGlobalPaused = (runtimeState == .paused)
        let isGlobalDisabled = (runtimeState == .disabled)
        let globalReason: String
        let globalSuppressed: Bool
        let globalVisible: Bool

        if isGlobalDisabled {
            recallVisibilityUntil = nil
            globalVisible = false
            globalSuppressed = true
            globalReason = "disabled"
        } else if isGlobalPaused {
            recallVisibilityUntil = nil
            globalVisible = false
            globalSuppressed = true
            globalReason = "paused"
        } else if let decision = displayDecision {
            let isLockOrFullscreen = (decision.reason == "screen_locked" || decision.reason == "fullscreen_occluded")
            if isLockOrFullscreen {
                globalVisible = false
                globalSuppressed = true
                globalReason = decision.reason
            } else if ignoreSnapshotRuntimeGate && (decision.reason == "paused" || decision.reason == "disabled") {
                globalVisible = true
                globalSuppressed = false
                globalReason = forceVisibleForRecall ? "recalled" : "resumed"
            } else if forceVisibleForRecall {
                globalVisible = true
                globalSuppressed = false
                globalReason = "recalled"
            } else {
                globalVisible = decision.visible
                globalReason = decision.reason
                globalSuppressed = !decision.visible && (
                    decision.reason == "disabled"
                        || decision.reason == "paused"
                        || decision.reason == "screen_locked"
                        || decision.reason == "fullscreen_occluded"
                )
            }
        } else {
            let isLockOrFullscreen = (snapshot.visibilityReason == "screen_locked" || snapshot.visibilityReason == "fullscreen_occluded")
            if isLockOrFullscreen {
                globalVisible = false
                globalSuppressed = true
                globalReason = snapshot.visibilityReason
            } else if ignoreSnapshotRuntimeGate && (snapshot.visibilityReason == "paused" || snapshot.visibilityReason == "disabled") {
                globalVisible = true
                globalSuppressed = false
                globalReason = forceVisibleForRecall ? "recalled" : "resumed"
            } else if forceVisibleForRecall {
                globalVisible = true
                globalSuppressed = false
                globalReason = "recalled"
            } else {
                globalVisible = snapshot.visible
                globalReason = snapshot.visibilityReason
                globalSuppressed = !snapshot.visible && (
                    snapshot.visibilityReason == "disabled"
                        || snapshot.visibilityReason == "paused"
                        || snapshot.visibilityReason == "screen_locked"
                        || snapshot.visibilityReason == "fullscreen_occluded"
                )
            }
        }

        let descriptors = expandSnapshotDescriptors(
            snapshot,
            ignoreSnapshotHidden: ignoreSnapshotHidden
        )
        let displayByEntity = Dictionary(
            uniqueKeysWithValues: (displayDecision?.entities ?? []).map { ($0.entityId, $0) }
        )

        var activeEntityIds: [String] = []
        var visibleEntityIds: [String] = []
        var suppressedNestedEntityIds: [String] = []
        var mergedHints: [String: String] = displayDecision?.unrecognizedHostHints ?? [:]
        var enteredEntityIds: [String] = []
        var updatedEntityIds: [String] = []
        var exitedEntityIds: [String] = []
        var newlyEnqueuedAlerts: [SoundAlertEvent] = []

        // Determine entities referenced by non-expired snapshot interactions (never summons hidden entities).
        let liveSnapshotInteractions = snapshot.activeInteractions.filter {
            Double($0.expiresAtMs) / 1000.0 > now
        }
        let descriptorIds = Set(descriptors.map(\.entityId))
        var interactionReferencedIds = Set<String>()
        for ix in liveSnapshotInteractions {
            if let f = resolveInteractionEntityId(ix.fromBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds),
               let t = resolveInteractionEntityId(ix.toBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds),
               f != t {
                interactionReferencedIds.insert(f)
                interactionReferencedIds.insert(t)
            }
        }

        // Remove stale Orca entities immediately when switching between split named bots and merged Orca.
        if orcaSplitChanged {
            let staleOrcaIds = bots.keys.filter { botId in
                let st = bots[botId]
                let isOrcaEntity = (st?.harness == .orca)
                    || botId == HarnessID.orca.rawValue
                    || HarnessIdNormalizer.orcaNamedBotSlug(from: botId) != nil
                return isOrcaEntity && !descriptorIds.contains(botId) && st?.isDragging != true
            }
            for botId in staleOrcaIds {
                clearInteractionsInvolving(botId: botId)
                bots.removeValue(forKey: botId)
                activeAskingSessionByEntity.removeValue(forKey: botId)
                lastProjectedUrgencyByEntity.removeValue(forKey: botId)
                exitedEntityIds.append(botId)
            }
        }

        // Allocate stable slots across all entities that should be present on stage.
        let effectiveEdge = SlotAllocator.effectiveDockEdge(
            for: config.displayMode,
            configured: config.dockEdge
        )
        let candidatePresentIds = descriptors.compactMap { desc -> String? in
            if desc.isHidden { return nil }
            let isRecalledShowcase = recallShowcaseIds.contains(desc.entityId)
                || (bots[desc.entityId]?.recallShowcaseUntil.map { now < $0 } ?? false)
            if desc.nestedAllSuppressed && !desc.isPinned && !isRecalledShowcase { return nil }
            let shouldStayForInteraction = config.interactionEffectsEnabled && interactionReferencedIds.contains(desc.entityId)
            if desc.urgency.isActive || desc.isPinned || shouldStayForInteraction || isRecalledShowcase {
                return desc.entityId
            }
            return nil
        }
        let existingFreeSlots = occupiedFreeTargets()
        let stableSlots = SlotAllocator.stableSlotMap(
            entityIds: candidatePresentIds,
            existingSlots: existingFreeSlots,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: effectiveEdge
        )

        var desiredEntityIds = Set<String>()
        let allowAlerts = emitSoundAlerts && !isGlobalPaused && !isGlobalDisabled

        for desc in descriptors {
            let entityDecision = displayByEntity[desc.entityId]
            let requestedShowcase = recallShowcaseIds.contains(desc.entityId)
            let activeShowcaseUntil: Double? = {
                if requestedShowcase, let recallShowcaseUntil, now < recallShowcaseUntil {
                    return recallShowcaseUntil
                }
                if let existing = bots[desc.entityId]?.recallShowcaseUntil, now < existing {
                    return existing
                }
                return nil
            }()
            let isInRecallShowcase = (activeShowcaseUntil != nil)
            let isNestedSuppressed = desc.nestedAllSuppressed && !desc.isPinned && !isInRecallShowcase

            if isNestedSuppressed {
                suppressedNestedEntityIds.append(desc.entityId)
            }

            // Emit sound alerts strictly on real winning session transitions (independent of follow background visibility).
            if desc.isHidden || isNestedSuppressed || desc.urgency != .asking {
                activeAskingSessionByEntity.removeValue(forKey: desc.entityId)
            }
            let prevUrgency = lastProjectedUrgencyByEntity[desc.entityId]
            if !desc.isHidden && !isNestedSuppressed {
                if desc.urgency == .asking {
                    let winner = desc.winningSession
                    let prevAsking = activeAskingSessionByEntity[desc.entityId]
                    let isSameEpisode: Bool = {
                        guard let prevAsking else { return false }
                        if let winner {
                            return prevAsking.sessionKey == winner.key && prevAsking.turnId == winner.turnId
                        }
                        return prevAsking.turnId == nil && prevAsking.dedupeKey == "\(desc.entityId)|asking|generic"
                    }()
                    if !isSameEpisode {
                        let dedupeKey: String
                        if let winner {
                            let token = winner.turnId.map { "turn:\($0)" } ?? "evt:\(winner.lastEventId)"
                            dedupeKey = "\(desc.entityId)|asking|\(winner.key.canonicalKey)|\(token)"
                        } else {
                            dedupeKey = "\(desc.entityId)|asking|generic"
                        }
                        let trackingKey = winner?.key ?? SessionKey(harness: desc.harness, sessionId: "asking:\(desc.entityId)")
                        activeAskingSessionByEntity[desc.entityId] = (
                            sessionKey: trackingKey,
                            turnId: winner?.turnId,
                            dedupeKey: dedupeKey
                        )
                        if allowAlerts && config.askingSoundEnabled && emittedSoundKeys[dedupeKey] == nil {
                            emittedSoundKeys[dedupeKey] = now
                            let alert = SoundAlertEvent(
                                kind: .asking,
                                dedupeKey: dedupeKey,
                                timestamp: Date(timeIntervalSince1970: now),
                                botId: desc.entityId
                            )
                            pendingSoundAlerts.append(alert)
                            newlyEnqueuedAlerts.append(alert)
                        }
                    }
                } else if desc.urgency == .done,
                          let prevUrgency,
                          (prevUrgency == .working || prevUrgency == .asking),
                          allowAlerts && config.doneSoundEnabled {
                    let winner = desc.winningSession
                    let token = winner.map { "\($0.key.canonicalKey)|\($0.turnId ?? "evt:\($0.lastEventId)")" } ?? "generic"
                    let dedupeKey = "\(desc.entityId)|done|\(token)"
                    if emittedSoundKeys[dedupeKey] == nil {
                        emittedSoundKeys[dedupeKey] = now
                        let alert = SoundAlertEvent(
                            kind: .done,
                            dedupeKey: dedupeKey,
                            timestamp: Date(timeIntervalSince1970: now),
                            botId: desc.entityId
                        )
                        pendingSoundAlerts.append(alert)
                        newlyEnqueuedAlerts.append(alert)
                    }
                }
            }
            lastProjectedUrgencyByEntity[desc.entityId] = desc.isHidden || isNestedSuppressed ? .idle : desc.urgency

            if desc.isHidden {
                if let existing = bots[desc.entityId], !existing.isDragging {
                    clearInteractionsInvolving(botId: desc.entityId)
                    bots.removeValue(forKey: desc.entityId)
                    exitedEntityIds.append(desc.entityId)
                }
                continue
            }

            if isNestedSuppressed {
                if let existing = bots[desc.entityId], !existing.isDragging {
                    clearInteractionsInvolving(botId: desc.entityId)
                    bots.removeValue(forKey: desc.entityId)
                    exitedEntityIds.append(desc.entityId)
                }
                continue
            }

            let effectiveUrgency: UrgencyLevel = desc.nestedAllSuppressed ? .idle : desc.urgency
            let effectiveActivity: BotActivityKind? = desc.nestedAllSuppressed ? nil : desc.activity
            let effectiveActiveCount: Int = desc.nestedAllSuppressed ? 0 : desc.activeSessionCount
            let effectiveBadgeCount: Int = desc.nestedAllSuppressed ? 0 : desc.badgeCount
            let effectiveWinner: SessionSnapshot? = desc.nestedAllSuppressed ? nil : desc.winningSession
            let effectiveBinding: HostBinding? = effectiveWinner?.hostBinding ?? desc.hostBinding
            let shouldStayForInteraction = config.interactionEffectsEnabled && interactionReferencedIds.contains(desc.entityId)
            let isPresent = effectiveUrgency.isActive || desc.isPinned || shouldStayForInteraction || isInRecallShowcase

            if effectiveUrgency.isActive {
                activeEntityIds.append(desc.entityId)
            }

            // Compute entity visibility and unbound hints.
            let entityVisible: Bool
            let entityReason: String
            let tempUnbound: Bool
            let hintMessage: String?
            let matchedPID: Int32?
            let matchedBundle: String?

            if globalSuppressed {
                entityVisible = false
                entityReason = globalReason
                tempUnbound = false
                hintMessage = nil
                matchedPID = nil
                matchedBundle = nil
            } else if forceVisibleForRecall || isInRecallShowcase {
                entityVisible = isPresent
                entityReason = isPresent ? "recalled" : "idle"
                tempUnbound = entityDecision?.temporarilyVisibleUnbound ?? false
                hintMessage = entityDecision?.hostHintMessage
                matchedPID = entityDecision?.matchedHostPID
                matchedBundle = entityDecision?.matchedHostBundleId ?? effectiveBinding?.bundleId
                if let hintMessage {
                    mergedHints[desc.entityId] = hintMessage
                }
            } else if let entityDecision {
                if ignoreSnapshotHidden && entityDecision.reason == "hidden" {
                    entityVisible = isPresent && !globalSuppressed
                    entityReason = isPresent ? (globalSuppressed ? globalReason : "recalled") : "idle"
                } else {
                    entityVisible = entityDecision.visible && isPresent
                    entityReason = entityDecision.reason
                }
                tempUnbound = entityDecision.temporarilyVisibleUnbound
                hintMessage = entityDecision.hostHintMessage
                matchedPID = entityDecision.matchedHostPID
                matchedBundle = entityDecision.matchedHostBundleId
                if let hintMessage {
                    mergedHints[desc.entityId] = hintMessage
                }
            } else {
                let hasValidBinding = effectiveBinding?.canSafelyFocus == true
                if effectiveUrgency.isActive && !hasValidBinding {
                    tempUnbound = true
                    hintMessage = WindowTrackerCore.unrecognizedTerminalHint(language: snapshot.language)
                    mergedHints[desc.entityId] = hintMessage
                } else {
                    tempUnbound = false
                    hintMessage = nil
                }
                entityVisible = isPresent && globalVisible
                entityReason = isPresent ? globalReason : "idle"
                matchedPID = nil
                matchedBundle = effectiveBinding?.bundleId
            }

            if !isPresent {
                if let existing = bots[desc.entityId], !existing.isSimulated {
                    if existing.isDragging {
                        desiredEntityIds.insert(desc.entityId)
                        updatedEntityIds.append(desc.entityId)
                    } else if immediateExit || !existing.isVisibleOnStage || !entityVisible && !globalVisible {
                        if !isUserInteractingWithBot(existing, now: now) {
                            clearInteractionsInvolving(botId: desc.entityId)
                            bots.removeValue(forKey: desc.entityId)
                            exitedEntityIds.append(desc.entityId)
                        } else {
                            desiredEntityIds.insert(desc.entityId)
                            var deferred = existing
                            deferred.pendingLeaveAfterInteraction = true
                            deferred.urgency = .idle
                            deferred.activeSessionCount = 0
                            deferred.badgeCount = 0
                            deferred.badgeSpec = nil
                            deferred.cwdBasename = nil
                            bots[desc.entityId] = deferred
                        }
                    } else if existing.phase != .leaving {
                        desiredEntityIds.insert(desc.entityId)
                        beginLeaving(for: desc.entityId, now: now)
                        if bots[desc.entityId]?.phase == .leaving {
                            exitedEntityIds.append(desc.entityId)
                        }
                    } else {
                        desiredEntityIds.insert(desc.entityId)
                    }
                }
                continue
            }

            desiredEntityIds.insert(desc.entityId)
            if entityVisible {
                visibleEntityIds.append(desc.entityId)
            }

            let targetSlot = stableSlots[desc.entityId] ?? SlotAllocator.allocateSlot(
                for: desc.entityId,
                occupied: existingFreeSlots,
                stageWidth: stageWidth,
                spriteWidth: spriteWidth,
                dockEdge: effectiveEdge
            )
            let safeBasename = effectiveWinner.flatMap {
                BubbleTextSanitizer.sanitizeBasename(
                    $0.cwdBasename,
                    maxLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
                )
            }
            let badgeSpec = SessionBadgeSpec.from(
                count: effectiveBadgeCount,
                hasAsking: effectiveUrgency == .asking
            )
            let resolvedActivity: BotActivityKind? = {
                if effectiveUrgency == .asking { return .asking }
                if effectiveUrgency == .failed { return nil }
                return effectiveActivity
            }()
            let targetPhase: SteadyPhase = {
                switch effectiveUrgency {
                case .asking: return .waiting
                case .failed: return .failed
                case .working: return .working
                case .done: return .reviewing
                case .idle: return .roaming
                }
            }()

            let wasExisting = bots[desc.entityId] != nil
            let replaceSimulated = (bots[desc.entityId]?.isSimulated == true)
            var state: StageBotState
            if let existing = bots[desc.entityId], !replaceSimulated {
                state = existing
            } else {
                let runtimePlacement = placements[desc.entityId].map { resolvedClampedPlacement(from: $0) }
                let peek = persistedPeekEdges[desc.entityId] ?? desc.snapshotPeekEdge
                let spawnOnSlot = runtimePlacement != nil || !entityVisible || effectiveUrgency == .idle
                let startX = spawnOnSlot ? targetSlot : SlotAllocator.offscreenEntryX(
                    targetX: targetSlot,
                    stageWidth: stageWidth,
                    spriteWidth: spriteWidth
                )
                state = StageBotState(
                    botId: desc.entityId,
                    displayName: desc.displayName,
                    accentColorHex: desc.accentColorHex,
                    phase: spawnOnSlot ? .roaming : .entering(next: targetPhase),
                    x: startX,
                    targetX: targetSlot,
                    freeHomeX: targetSlot,
                    placement: runtimePlacement,
                    anchoredX: runtimePlacement?.anchorX ?? 0.0,
                    anchoredTargetX: runtimePlacement?.anchorX ?? 0.0,
                    anchoredY: runtimePlacement?.anchorY ?? 0.0,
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
                    taskStartedAt: effectiveUrgency.isActive ? now : nil,
                    admittedAt: now,
                    phaseEnteredAt: now,
                    nextStrollAt: now + nextStrollPauseSec(for: desc.entityId),
                    nextDutyWaveAt: nil,
                    dutyWaveEndsAt: nil,
                    activeTTSUtterance: nil,
                    pendingMessage: nil,
                    isSimulated: false,
                    isResident: false,
                    origin: desc.harness.isOrca ? .orca : .external,
                    sourceLabel: desc.harness.rawValue,
                    lastExternalHeartbeatAt: nil,
                    peekEdge: peek,
                    peekRevealed: peek != .none && (effectiveUrgency == .asking || effectiveUrgency == .working)
                )
                enteredEntityIds.append(desc.entityId)
            }

            let prevStateUrgency = state.urgency
            let prevPhase = state.phase
            state.displayName = desc.displayName
            state.accentColorHex = desc.accentColorHex
            state.target = desc.target
            state.harness = desc.harness
            state.urgency = effectiveUrgency
            state.activity = resolvedActivity
            state.activeSessionCount = effectiveActiveCount
            state.badgeCount = effectiveBadgeCount
            state.badgeSpec = badgeSpec
            state.winningSessionKey = effectiveWinner?.key
            state.winningHostBinding = effectiveBinding
            state.hostApp = effectiveBinding?.bundleId
            state.cwdBasename = safeBasename
            state.isPinned = desc.isPinned
            state.isVisibleOnStage = entityVisible
            state.temporarilyVisibleUnbound = tempUnbound
            state.hostHintMessage = hintMessage
            state.matchedHostPID = matchedPID
            state.matchedHostBundleId = matchedBundle
            state.visibilityReason = entityReason
            state.isProjectedFromSnapshot = true
            state.isSimulated = false
            state.isEphemeralGuide = false
            state.recallShowcaseUntil = activeShowcaseUntil
            state.pendingLeaveAfterInteraction = false
            state.origin = desc.harness.isOrca ? .orca : .external
            state.sourceLabel = desc.harness.rawValue
            state.lastExternalHeartbeatAt = nil

            if !state.isAnchored && !state.isDragging {
                state.freeHomeX = targetSlot
                if state.activeInteractionId == nil {
                    state.targetX = targetSlot
                }
            }

            // Transition phase cleanly without restarting entry walk or overwriting `asking`.
            let wasEntering = {
                if case .entering = prevPhase { return true }
                return false
            }()
            if state.phase == .leaving {
                state.phase = (state.isAnchored || !entityVisible || abs(state.targetX - state.x) <= StageAnimationPolicy.movementEpsilonPt)
                    ? .roaming
                    : .entering(next: targetPhase)
            }
            if case .entering = state.phase, !state.isAnchored, entityVisible, abs(state.targetX - state.x) > StageAnimationPolicy.movementEpsilonPt {
                state.phase = .entering(next: targetPhase)
            } else {
                switch targetPhase {
                case .working:
                    state.phase = .working
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .working || state.taskStartedAt == nil {
                        state.taskStartedAt = now
                        state.phaseEnteredAt = now
                    }
                case .waiting:
                    state.phase = .waiting
                    if prevStateUrgency != .asking {
                        state.phaseEnteredAt = now
                    }
                case .failed:
                    state.phase = .failed
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .failed {
                        state.phaseEnteredAt = now
                    }
                case .reviewing:
                    state.phase = .reviewing
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .done {
                        state.phaseEnteredAt = now
                    }
                case .roaming, .duty:
                    state.phase = .roaming
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .idle {
                        state.phaseEnteredAt = now
                    }
                    if state.peekEdge != .none && prevStateUrgency != .idle && state.peekAutoHideAfterAt == nil {
                        state.peekAutoHideAfterAt = now + Self.peekAutoHideAfterDoneSec
                    }
                }
            }

            // Reveal peek immediately on urgent work/asking.
            if state.peekEdge != .none && (effectiveUrgency == .asking || effectiveUrgency == .working) {
                state.peekRevealed = true
                state.peekAutoHideAfterAt = nil
            }

            // Project bubble safely: `asking` is strictly protected against done/proud/collab/TTS overwrites.
            let isTTSPlayingNow = ttsMatcher.isPlaying(botId: state.botId, now: now)
                || (state.bubble?.isFromTTS == true && (state.bubble?.effectiveExpiresAt ?? 0.0) > now)
            state.speechSuppressedByAsking = (effectiveUrgency == .asking) && isTTSPlayingNow

            if effectiveUrgency == .asking {
                let text = SessionStore.formatBubbleText(
                    urgency: .asking,
                    basename: safeBasename,
                    badgeCount: effectiveBadgeCount,
                    language: snapshot.language,
                    maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
                ) ?? (snapshot.language == .zh ? "等你确认" : "Needs you")
                if state.bubble?.source == "pet-click" {
                    // User click stays briefly visible; `.asking` reminder is saved for automatic restoration.
                    state.savedReminderBubble = PetBubble(
                        text: text,
                        kind: .asking,
                        isFromTTS: false,
                        wasStreamingTTS: false,
                        createdAt: state.savedReminderBubble?.createdAt ?? now,
                        expiresAt: nil,
                        hardExpiresAt: now + 3600.0,
                        alpha: 1.0,
                        cwdBasename: safeBasename,
                        badgeLabel: badgeSpec?.label
                    )
                } else {
                    let preservedCreated = (state.bubble?.kind == .asking) ? (state.bubble?.createdAt ?? now) : now
                    state.bubble = PetBubble(
                        text: text,
                        kind: .asking,
                        isFromTTS: false,
                        wasStreamingTTS: false,
                        createdAt: preservedCreated,
                        expiresAt: nil,
                        hardExpiresAt: now + 3600.0,
                        alpha: 1.0,
                        cwdBasename: safeBasename,
                        badgeLabel: badgeSpec?.label
                    )
                    state.savedReminderBubble = nil
                    state.activeTTSUtterance = nil
                }
            } else if effectiveUrgency == .failed {
                if state.bubble?.source != "pet-click" {
                    let text = SessionStore.formatBubbleText(
                        urgency: .failed,
                        basename: safeBasename,
                        badgeCount: effectiveBadgeCount,
                        language: snapshot.language,
                        maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
                    ) ?? (snapshot.language == .zh ? "出错了" : "Failed")
                    let exp = state.phaseEnteredAt + Self.failedHoldSec
                    state.bubble = PetBubble(
                        text: text,
                        kind: .failed,
                        isFromTTS: false,
                        wasStreamingTTS: false,
                        createdAt: (state.bubble?.kind == .failed) ? (state.bubble?.createdAt ?? now) : now,
                        expiresAt: exp,
                        hardExpiresAt: max(exp, now + 1.0),
                        alpha: 1.0,
                        cwdBasename: safeBasename,
                        badgeLabel: badgeSpec?.label
                    )
                }
            } else if effectiveUrgency == .done {
                if state.bubble?.source != "pet-click" && state.bubble?.isFromTTS != true {
                    let text = SessionStore.formatBubbleText(
                        urgency: .done,
                        basename: safeBasename,
                        badgeCount: effectiveBadgeCount,
                        language: snapshot.language,
                        maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
                    ) ?? (snapshot.language == .zh ? "完成" : "Done")
                    let hold = (resolvedActivity == .proud)
                        ? max(config.bubbleDurationSec, Self.proudHoldSec)
                        : config.bubbleDurationSec
                    let exp = state.phaseEnteredAt + hold
                    state.bubble = PetBubble(
                        text: text,
                        kind: .done,
                        isFromTTS: false,
                        wasStreamingTTS: false,
                        createdAt: (state.bubble?.kind == .done) ? (state.bubble?.createdAt ?? now) : now,
                        expiresAt: exp,
                        hardExpiresAt: max(exp, now + 1.0),
                        alpha: 1.0,
                        cwdBasename: safeBasename,
                        badgeLabel: badgeSpec?.label
                    )
                }
            } else if effectiveUrgency == .working {
                // Calm working posture: clear stale asking/done/failed bubbles while preserving active click/TTS bubbles.
                if let b = state.bubble, b.kind == .asking || b.kind == .waiting || b.kind == .done || b.kind == .failed {
                    state.bubble = nil
                }
                if var b = state.bubble {
                    b.cwdBasename = safeBasename
                    b.badgeLabel = badgeSpec?.label
                    state.bubble = b
                }
            } else {
                // Idle pinned entity: clear stale status bubbles while keeping active click/TTS/interaction bubbles.
                if let b = state.bubble, b.kind == .asking || b.kind == .waiting || b.kind == .done || b.kind == .failed {
                    state.bubble = nil
                }
            }

            // Preserve stationary animation when not displacing (stationary working -> .idle + explicit activity).
            if !wasEntering || state.isAnchored || !entityVisible {
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            } else if !state.isMoving {
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            }

            bots[desc.entityId] = state
            if wasExisting && !replaceSimulated {
                updatedEntityIds.append(desc.entityId)
            }
        }

        // Handle ephemeral onboarding guide pet (`stage-guide`): dismiss once any real entity appears or showcase ends.
        if let guide = bots[BotRegistry.onboardingGuideProfileId], guide.isEphemeralGuide {
            if !desiredEntityIds.isEmpty || (guide.recallShowcaseUntil.map { now >= $0 } ?? true) {
                bots.removeValue(forKey: BotRegistry.onboardingGuideProfileId)
            } else {
                var updatedGuide = guide
                updatedGuide.isVisibleOnStage = !globalSuppressed
                updatedGuide.visibilityReason = globalSuppressed ? globalReason : "recalled"
                bots[BotRegistry.onboardingGuideProfileId] = updatedGuide
            }
        }

        // Remove or exit previously projected entities that disappeared from the snapshot (e.g. `.external` removed).
        let staleProjectedIds = bots.keys.filter { botId in
            guard let st = bots[botId], st.isProjectedFromSnapshot, !st.isSimulated else { return false }
            return !desiredEntityIds.contains(botId)
        }
        for botId in staleProjectedIds {
            if let existing = bots[botId], existing.isDragging { continue }
            if immediateExit || bots[botId]?.isVisibleOnStage == false {
                clearInteractionsInvolving(botId: botId)
                bots.removeValue(forKey: botId)
                exitedEntityIds.append(botId)
            } else if bots[botId]?.phase != .leaving {
                beginLeaving(for: botId, now: now)
                if bots[botId]?.phase == .leaving {
                    exitedEntityIds.append(botId)
                }
            }
        }

        // Sync snapshot-owned interactions without clobbering asking or local non-snapshot interactions.
        syncSnapshotInteractions(
            liveSnapshotInteractions,
            orcaSplit: snapshot.orcaSplitNamedBots,
            projectedIds: descriptorIds,
            language: snapshot.language,
            now: now
        )

        isStageVisible = globalVisible
        stageVisibilityReason = globalReason
        unrecognizedHostHints = mergedHints

        return StageProjectionReport(
            visible: globalVisible,
            visibilityReason: globalReason,
            visibleEntityIds: visibleEntityIds,
            activeEntityIds: activeEntityIds,
            suppressedNestedEntityIds: suppressedNestedEntityIds,
            unrecognizedHostHints: mergedHints,
            enteredEntityIds: enteredEntityIds,
            updatedEntityIds: updatedEntityIds,
            exitedEntityIds: exitedEntityIds,
            soundAlerts: newlyEnqueuedAlerts
        )
    }

    private func expandSnapshotDescriptors(
        _ snapshot: Snapshot,
        ignoreSnapshotHidden: Bool
    ) -> [ProjectedEntityDescriptor] {
        let activeOrcaIds = WindowTrackerCore.activeOrcaSessionIds(in: snapshot)
        var out: [ProjectedEntityDescriptor] = []

        for harness in snapshot.harnesses {
            if harness.harness.isOrca && snapshot.orcaSplitNamedBots && !harness.namedBots.isEmpty {
                for bot in harness.namedBots {
                    let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(bot.botId)"
                    let winner = WindowTrackerCore.winningSession(in: bot.sessions, activeOnly: true)
                        ?? WindowTrackerCore.winningSession(in: bot.sessions, activeOnly: false)
                    let isLegacyMatchAllowed = !HarnessIdNormalizer.isHarnessOrAlias(bot.botId)
                    let isHidden = !ignoreSnapshotHidden && (
                        bot.hidden
                            || hiddenBots.contains(entityId)
                            || (isLegacyMatchAllowed && hiddenBots.contains(bot.botId))
                    )
                    let isPinned = harness.pinnedAlwaysVisible
                        || config.pinnedBots.contains(entityId)
                        || (isLegacyMatchAllowed && config.pinnedBots.contains(bot.botId))
                    out.append(ProjectedEntityDescriptor(
                        entityId: entityId,
                        target: .orcaBot(botId: bot.botId),
                        harness: .orca,
                        displayName: bot.displayName,
                        accentColorHex: bot.accentColorHex,
                        urgency: bot.urgency,
                        activity: bot.activity,
                        activeSessionCount: bot.sessions.filter { $0.urgency.isActive }.count,
                        badgeCount: bot.badgeCount,
                        winningSession: winner,
                        hostBinding: winner?.hostBinding ?? harness.hostBinding,
                        isPinned: isPinned,
                        isHidden: isHidden,
                        nestedAllSuppressed: false,
                        isConnected: harness.connection.isHandshakeVerified,
                        snapshotPeekEdge: bot.peekEdge
                    ))
                }
            } else {
                let rawSessions: [SessionSnapshot] = {
                    guard harness.harness.isOrca else { return harness.sessions }
                    var seen = Set<SessionKey>()
                    var combined: [SessionSnapshot] = []
                    for session in harness.sessions where seen.insert(session.key).inserted {
                        combined.append(session)
                    }
                    for session in harness.namedBots.flatMap({ $0.sessions }) where seen.insert(session.key).inserted {
                        combined.append(session)
                    }
                    return combined
                }()
                let nonNested = harness.harness.isOrca
                    ? rawSessions
                    : rawSessions.filter { !WindowTrackerCore.isNestedUnderOrca(session: $0, activeOrcaSessionIds: activeOrcaIds) }
                let nestedAllSuppressed = !harness.harness.isOrca && !rawSessions.isEmpty && nonNested.isEmpty
                let filteredAnyNested = !harness.harness.isOrca && nonNested.count < rawSessions.count

                let winner = WindowTrackerCore.winningSession(in: nonNested, activeOnly: true)
                    ?? WindowTrackerCore.winningSession(in: nonNested, activeOnly: false)
                let urgency: UrgencyLevel = filteredAnyNested ? (winner?.urgency ?? .idle) : harness.urgency
                let activity: BotActivityKind? = filteredAnyNested ? winner?.activity : harness.activity
                let activeCount: Int = filteredAnyNested
                    ? nonNested.filter { $0.urgency.isActive }.count
                    : harness.activeSessionCount
                let badgeCount: Int = filteredAnyNested
                    ? SessionAggregationPolicy.badgeCount(urgencies: nonNested.map(\.urgency))
                    : harness.badgeCount
                let hostBinding: HostBinding? = filteredAnyNested
                    ? winner?.hostBinding
                    : (winner?.hostBinding ?? harness.hostBinding)

                let entityId = harness.harness.rawValue
                let isHidden = !ignoreSnapshotHidden && (harness.hidden || hiddenBots.contains(entityId))
                let isPinned = harness.pinnedAlwaysVisible || config.pinnedBots.contains(entityId)
                let profile = registry.harnessProfile(for: harness.harness, config: config)

                out.append(ProjectedEntityDescriptor(
                    entityId: entityId,
                    target: .harness(harness.harness),
                    harness: harness.harness,
                    displayName: harness.displayName.isEmpty ? profile.displayName : harness.displayName,
                    accentColorHex: profile.accentColorHex,
                    urgency: urgency,
                    activity: activity,
                    activeSessionCount: activeCount,
                    badgeCount: badgeCount,
                    winningSession: winner,
                    hostBinding: hostBinding,
                    isPinned: isPinned,
                    isHidden: isHidden,
                    nestedAllSuppressed: nestedAllSuppressed,
                    isConnected: harness.connection.isHandshakeVerified,
                    snapshotPeekEdge: harness.peekEdge
                ))
            }
        }
        return out
    }

    private func resolveInteractionEntityId(_ raw: String, orcaSplit: Bool, projectedIds: Set<String>) -> String? {
        guard let norm = Self.normalizeEntityId(raw) else { return nil }
        if projectedIds.contains(norm) { return norm }
        if orcaSplit {
            let orcaPrefixed = "\(HarnessIdNormalizer.orcaEntityPrefix)\(norm)"
            if projectedIds.contains(orcaPrefixed) { return orcaPrefixed }
        } else if !HarnessIdNormalizer.isHarnessOrAlias(norm), projectedIds.contains(HarnessID.orca.rawValue) {
            return HarnessID.orca.rawValue
        }
        if HarnessIdNormalizer.orcaNamedBotSlug(from: norm) != nil, projectedIds.contains(HarnessID.orca.rawValue) {
            return HarnessID.orca.rawValue
        }
        return nil
    }

    private func isEntityHidden(entityId: String, snapshotHidden: Bool) -> Bool {
        if snapshotHidden || hiddenBots.contains(entityId) { return true }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: entityId),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           hiddenBots.contains(slug) {
            return true
        }
        return false
    }

    private func syncSnapshotInteractions(
        _ summaries: [InteractionSummary],
        orcaSplit: Bool,
        projectedIds: Set<String>,
        language: StageLanguage,
        now: Double
    ) {
        // Drop previous snapshot-owned interactions that vanished from the authoritative snapshot.
        let incomingIds = Set(summaries.map(\.id))
        let staleIds = activeInteractionsById.compactMap { ixId, record -> String? in
            guard record.interaction.source == "snapshot" else { return nil }
            return incomingIds.contains(ixId) ? nil : ixId
        }
        for ixId in staleIds {
            if let removed = activeInteractionsById.removeValue(forKey: ixId) {
                clearInteractionFields(ixId: ixId, ix: removed.interaction)
            }
        }

        guard config.interactionEffectsEnabled else { return }

        for item in summaries {
            guard let fromId = resolveInteractionEntityId(item.fromBot, orcaSplit: orcaSplit, projectedIds: projectedIds),
                  let toId = resolveInteractionEntityId(item.toBot, orcaSplit: orcaSplit, projectedIds: projectedIds),
                  fromId != toId else {
                continue
            }
            guard bots[fromId] != nil || bots[toId] != nil else { continue }
            if activeInteractionsById[item.id] != nil { continue }

            let interaction = StageInteraction(
                id: item.id,
                fromBot: fromId,
                toBot: toId,
                kind: item.kind,
                summary: item.summary,
                startedAt: Double(item.startedAtMs) / 1000.0,
                expiresAt: Double(item.expiresAtMs) / 1000.0,
                source: "snapshot"
            )
            applyInteractionChoreography(
                interaction: interaction,
                language: language,
                now: now,
                isFromSnapshot: true
            )
        }
    }

    // MARK: - Sound Alert Queue

    public func drainSoundAlerts() -> [SoundAlertEvent] {
        guard !pendingSoundAlerts.isEmpty else { return [] }
        let out = pendingSoundAlerts
        pendingSoundAlerts.removeAll(keepingCapacity: false)
        return out
    }

    private func enqueueSoundAlert(kind: SoundAlertKind, dedupeKey: String, botId: String, now: Double) {
        if emittedSoundKeys[dedupeKey] != nil {
            return
        }
        emittedSoundKeys[dedupeKey] = now
        pendingSoundAlerts.append(SoundAlertEvent(
            kind: kind,
            dedupeKey: dedupeKey,
            timestamp: Date(timeIntervalSince1970: now),
            botId: botId
        ))
    }

    // MARK: - Cross-Bot Interactions & Concurrent Collab Inference

    public func activeInteractions(now: Double = Date().timeIntervalSince1970) -> [StageInteraction] {
        activeInteractionsById.values
            .filter { now < $0.interaction.expiresAt }
            .map { $0.interaction }
            .sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                return lhs.id < rhs.id
            }
    }

    @discardableResult
    public func handleInteraction(
        fromBot rawFrom: String,
        toBot rawTo: String,
        fromDisplayName: String? = nil,
        toDisplayName: String? = nil,
        kind: BotInteractionKind,
        summary: String? = nil,
        source: String = "orca",
        durationSec: Double = StageStateMachine.interactionDefaultDurationSec,
        summon: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) -> StageInteraction? {
        guard config.interactionEffectsEnabled else { return nil }
        guard let fromId = Self.normalizeEntityId(rawFrom),
              let toId = Self.normalizeEntityId(rawTo),
              fromId != toId else {
            return nil
        }

        let fromHidden = hiddenBots.contains(fromId)
        let toHidden = hiddenBots.contains(toId)
        if fromHidden && toHidden {
            return nil
        }

        let origin = PetEventOrigin.parse(raw: source, defaultOrigin: .external)
        let cleanSource = PetEventOrigin.sanitizeSourceLabel(source, fallback: origin == .orca ? "orca" : "external")
        let cleanSummary = StageInteraction.sanitizeSummary(summary, maxLength: StageInteraction.maxSummaryLength)
        let dur = min(max(durationSec.isFinite ? durationSec : Self.interactionDefaultDurationSec, 3.0), 15.0)

        registry.registerRuntimeBot(id: fromId, displayName: fromDisplayName)
        registry.registerRuntimeBot(id: toId, displayName: toDisplayName)

        interactionSeq &+= 1
        let ixId = "ix-\(interactionSeq)-\(Int(now * 1000.0))"
        let interaction = StageInteraction(
            id: ixId,
            fromBot: fromId,
            toBot: toId,
            kind: kind,
            summary: cleanSummary,
            startedAt: now,
            expiresAt: now + dur,
            source: cleanSource
        )

        // Ensure participating non-hidden bots are present on stage when requested.
        if summon {
            if !fromHidden && bots[fromId] == nil {
                ensureBotSummonedForInteraction(botId: fromId, origin: origin, sourceLabel: cleanSource, now: now)
            }
            if !toHidden && bots[toId] == nil {
                ensureBotSummonedForInteraction(botId: toId, origin: origin, sourceLabel: cleanSource, now: now)
            }
        }

        guard bots[fromId] != nil || bots[toId] != nil else {
            return nil
        }

        return applyInteractionChoreography(
            interaction: interaction,
            language: config.language,
            now: now,
            isFromSnapshot: false
        )
    }

    @discardableResult
    private func applyInteractionChoreography(
        interaction: StageInteraction,
        language: StageLanguage,
        now: Double,
        isFromSnapshot: Bool
    ) -> StageInteraction {
        let fromId = interaction.fromBot
        let toId = interaction.toBot
        let ixId = interaction.id
        let kind = interaction.kind
        let dur = max(0.0, interaction.expiresAt - now)

        // Bring unanchored non-asking pair within comfortable viewing distance via smooth walking (no teleport).
        if var fromState = bots[fromId], var toState = bots[toId] {
            let fromProtected = Self.isProtectedAskingState(fromState)
            let toProtected = Self.isProtectedAskingState(toState)
            if !fromState.isAnchored && !toState.isAnchored
                && !fromState.isDragging && !toState.isDragging
                && !fromProtected && !toProtected {
                let bounds = SlotAllocator.horizontalBounds(stageWidth: stageWidth, spriteWidth: spriteWidth)
                let pair = SlotAllocator.interactionPairTargets(
                    fromX: fromState.targetX,
                    toX: toState.targetX,
                    bounds: bounds,
                    spriteWidth: spriteWidth,
                    maxSpacing: Self.maxInteractionPairSpacingPt
                )
                fromState.targetX = pair.fromX
                fromState.freeHomeX = pair.fromX
                toState.targetX = pair.toX
                toState.freeHomeX = pair.toX
            }

            let fromGlobalX = fromState.isAnchored ? fromState.anchoredX : fromState.targetX
            let toGlobalX = toState.isAnchored ? toState.anchoredX : toState.targetX
            if !fromProtected {
                fromState.facingOverride = (fromGlobalX <= toGlobalX)
            }
            if !toProtected {
                toState.facingOverride = (fromGlobalX > toGlobalX)
            }
            fromState.activeInteractionId = ixId
            toState.activeInteractionId = ixId
            if fromState.peekEdge != .none {
                fromState.peekRevealed = true
                fromState.peekAutoHideAfterAt = nil
            }
            if toState.peekEdge != .none {
                toState.peekRevealed = true
                toState.peekAutoHideAfterAt = nil
            }
            bots[fromId] = fromState
            bots[toId] = toState
        } else if var fromState = bots[fromId] {
            fromState.activeInteractionId = ixId
            if fromState.peekEdge != .none { fromState.peekRevealed = true }
            bots[fromId] = fromState
        } else if var toState = bots[toId] {
            toState.activeInteractionId = ixId
            if toState.peekEdge != .none { toState.peekRevealed = true }
            bots[toId] = toState
        }

        // Real interactions show concise from-bubble immediately and schedule restrained to-reply after 1.2s,
        // never overwriting asking, waiting reminder, or unexpired TTS bubbles.
        var replyDueAt: Double? = nil
        if kind != .collab && dur > 0.0 {
            if var fromState = bots[fromId], canShowInteractionBubble(on: fromState, now: now) {
                let text = interaction.summary.isEmpty ? kind.defaultFromLabel(language: language) : interaction.summary
                if !text.isEmpty {
                    let bubbleExp = min(interaction.expiresAt, now + dur)
                    fromState.bubble = PetBubble(
                        text: text,
                        kind: .interaction,
                        isFromTTS: false,
                        wasStreamingTTS: false,
                        source: interaction.source,
                        createdAt: now,
                        expiresAt: bubbleExp,
                        hardExpiresAt: bubbleExp,
                        alpha: 1.0,
                        cwdBasename: fromState.cwdBasename,
                        badgeLabel: fromState.badgeSpec?.label
                    )
                    bots[fromId] = fromState
                }
            }
            if let toState = bots[toId], !Self.isProtectedAskingState(toState), !isFromSnapshot {
                replyDueAt = now + Self.interactionReplyDelaySec
            }
        }

        activeInteractionsById[ixId] = ActiveInteractionRecord(
            interaction: interaction,
            replyDueAt: replyDueAt,
            replyDelivered: (kind == .collab) || (replyDueAt == nil)
        )
        return interaction
    }

    private func ensureBotSummonedForInteraction(
        botId: String,
        origin: PetEventOrigin,
        sourceLabel: String,
        now: Double
    ) {
        let profile = registry.profile(for: botId, config: config)
        let targetX = SlotAllocator.allocateSlot(
            for: botId,
            occupied: occupiedFreeTargets(),
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: config.dockEdge
        )
        let runtimePlacement = placements[botId].map { resolvedClampedPlacement(from: $0) }
        let peek = persistedPeekEdges[botId] ?? .none
        let state = StageBotState(
            botId: botId,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: .reviewing,
            x: targetX,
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
            animation: .waving,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            savedReminderBubble: nil,
            taskStartedAt: now,
            admittedAt: now,
            phaseEnteredAt: now,
            nextStrollAt: now + nextStrollPauseSec(for: botId),
            nextDutyWaveAt: nil,
            dutyWaveEndsAt: nil,
            activeTTSUtterance: nil,
            pendingMessage: nil,
            isSimulated: false,
            isResident: shouldBeResident(botId: botId),
            origin: origin,
            sourceLabel: sourceLabel,
            lastExternalHeartbeatAt: origin == .external ? now : nil,
            peekEdge: peek,
            peekRevealed: peek != .none
        )
        bots[botId] = state
    }

    private func canShowInteractionBubble(on state: StageBotState, now: Double) -> Bool {
        if Self.isProtectedAskingState(state) { return false }
        guard let bubble = state.bubble else { return true }
        if bubble.kind == .asking { return false }
        if bubble.kind == .waiting && !bubble.isFromTTS { return false }
        // Protect ANY active/unexpired TTS bubble (streaming AND non-streaming).
        if bubble.isFromTTS {
            if let exp = bubble.effectiveExpiresAt {
                if exp > now { return false }
            } else {
                return false
            }
        }
        return true
    }

    private func maybeTriggerInferredCollab(forStartingBot botB: String, now: Double) {
        guard (now - lastGlobalCollabAt) >= Self.collabGlobalCooldownSec else { return }
        guard bots[botB]?.activeInteractionId == nil else { return }

        let candidates = recentWorkEndByBot
            .filter { (otherId, endAt) in
                otherId != botB
                    && (now - endAt) >= 0.0
                    && (now - endAt) <= Self.collabPairWindowSec
                    && bots[otherId] != nil
                    && bots[otherId]?.activeInteractionId == nil
            }
            .sorted { $0.value > $1.value }

        guard let (botA, _) = candidates.first else { return }
        let pairKey = botA < botB ? "\(botA)|\(botB)" : "\(botB)|\(botA)"
        if let lastPair = lastPairCollabAt[pairKey], (now - lastPair) < Self.collabPairCooldownSec {
            return
        }

        if handleInteraction(
            fromBot: botA,
            toBot: botB,
            kind: .collab,
            summary: nil,
            source: "inferred",
            durationSec: Self.collabDurationSec,
            summon: false,
            now: now
        ) != nil {
            lastGlobalCollabAt = now
            lastPairCollabAt[pairKey] = now
        }
    }

    private func clearAllInteractions() {
        for (ixId, record) in activeInteractionsById {
            clearInteractionFields(ixId: ixId, ix: record.interaction)
        }
        activeInteractionsById.removeAll()
    }

    private func clearInteractionFields(ixId: String, ix: StageInteraction) {
        for botId in [ix.fromBot, ix.toBot] {
            guard var state = bots[botId], state.activeInteractionId == ixId else { continue }
            state.activeInteractionId = nil
            state.facingOverride = nil
            bots[botId] = state
        }
    }

    private func tickInteractions(now: Double) {
        guard !activeInteractionsById.isEmpty else { return }
        var expiredIds: [String] = []
        for ixId in Array(activeInteractionsById.keys) {
            guard var record = activeInteractionsById[ixId] else { continue }
            let ix = record.interaction
            if now >= ix.expiresAt {
                expiredIds.append(ixId)
                continue
            }
            if !record.replyDelivered, let dueAt = record.replyDueAt, now >= dueAt {
                record.replyDelivered = true
                activeInteractionsById[ixId] = record
                if ix.kind != .collab,
                   var toState = bots[ix.toBot],
                   canShowInteractionBubble(on: toState, now: now) {
                    let replyText = ix.kind.defaultToReplyLabel(language: config.language)
                    if !replyText.isEmpty {
                        let exp = min(ix.expiresAt, now + max(3.0, ix.expiresAt - now))
                        toState.bubble = PetBubble(
                            text: replyText,
                            kind: .interaction,
                            isFromTTS: false,
                            wasStreamingTTS: false,
                            source: ix.source,
                            createdAt: now,
                            expiresAt: exp,
                            hardExpiresAt: exp,
                            alpha: 1.0
                        )
                        bots[ix.toBot] = toState
                    }
                }
            }
        }
        for ixId in expiredIds {
            if let removed = activeInteractionsById.removeValue(forKey: ixId) {
                clearInteractionFields(ixId: ixId, ix: removed.interaction)
            }
        }
    }

    // MARK: - Edge-Peek State Machine

    public func setPeekEdge(botId rawBotId: String, edge: PeekEdge, now: Double) {
        guard let botId = Self.normalizeEntityId(rawBotId) else { return }
        if edge == .none {
            persistedPeekEdges.removeValue(forKey: botId)
        } else {
            persistedPeekEdges[botId] = edge
        }
        if var state = bots[botId] {
            state.peekEdge = edge
            state.peekHoverStartedAt = nil
            state.peekHoverEndedAt = nil
            if edge == .none {
                state.peekRevealed = false
                state.peekAutoHideAfterAt = nil
            } else if Self.isActiveWorkPhase(state.phase) || state.activeInteractionId != nil {
                state.peekRevealed = true
                state.peekAutoHideAfterAt = nil
            } else {
                state.peekRevealed = false
                state.peekAutoHideAfterAt = nil
            }
            bots[botId] = state
        }
        persistState()
    }

    public func setPeekHovered(botId rawBotId: String, hovered: Bool, now: Double) {
        guard let botId = Self.normalizeEntityId(rawBotId),
              var state = bots[botId],
              state.peekEdge != .none else { return }
        if hovered {
            if state.peekHoverStartedAt == nil {
                state.peekHoverStartedAt = now
            }
            state.peekHoverEndedAt = nil
            state.peekAutoHideAfterAt = nil
        } else {
            state.peekHoverStartedAt = nil
            if state.peekHoverEndedAt == nil {
                state.peekHoverEndedAt = now
            }
        }
        bots[botId] = state
    }

    private func tickPeekState(_ state: inout StageBotState, now: Double) {
        guard state.peekEdge != .none else { return }

        let mustStayRevealed = Self.isActiveWorkPhase(state.phase)
            || state.activity == .asking
            || state.activeInteractionId != nil
            || state.isDragging

        if mustStayRevealed {
            state.peekRevealed = true
            state.peekAutoHideAfterAt = nil
            state.peekHoverEndedAt = nil
            return
        }

        if let hoverStart = state.peekHoverStartedAt {
            if (now - hoverStart) >= Self.peekRevealDelaySec {
                state.peekRevealed = true
                state.peekHoverStartedAt = nil
            }
            return
        }

        if let hoverEnd = state.peekHoverEndedAt {
            if (now - hoverEnd) >= Self.peekHideDelaySec {
                state.peekRevealed = false
                state.peekHoverEndedAt = nil
                state.peekAutoHideAfterAt = nil
            }
            return
        }

        if let autoHideAt = state.peekAutoHideAfterAt, now >= autoHideAt {
            state.peekRevealed = false
            state.peekAutoHideAfterAt = nil
        }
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
            case .asking:
                handleAgentStatus(bot: botId, displayName: displayName, state: .asking, message: message, origin: .orca, sourceLabel: "orca", now: now)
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
            if Self.isProtectedAskingState(state) {
                // Never allow TTS bubbles to overwrite an active asking reminder.
                state.speechSuppressedByAsking = playing || state.speechSuppressedByAsking
                bots[botId] = state
                return utt
            }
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
                alpha: 1.0,
                cwdBasename: state.cwdBasename,
                badgeLabel: state.badgeSpec?.label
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
        guard let botId = Self.normalizeEntityId(rawBotId),
              var state = bots[botId] else { return }
        guard state.isHovered != hovering else { return }
        state.isHovered = hovering
        if hovering, var bubble = state.bubble, (bubble.kind == .waiting || bubble.kind == .asking) {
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
            pendingLeaveAfterInteraction: state.pendingLeaveAfterInteraction,
            peekEdge: state.peekEdge,
            peekRevealed: state.peekRevealed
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
        // Immediately stop edge-peek animation while dragging so anchor tracks cursor cleanly.
        state.peekEdge = .none
        state.peekRevealed = false
        state.peekHoverStartedAt = nil
        state.peekHoverEndedAt = nil
        state.peekAutoHideAfterAt = nil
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
            state.peekEdge = snap.peekEdge
            state.peekRevealed = snap.peekRevealed
            state.peekHoverStartedAt = nil
            state.peekHoverEndedAt = nil
        }
        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
        bots[botId] = state
    }

    public func endDrag(
        botId: String,
        screenCenterX: Double,
        screenBottomY: Double,
        now: Double,
        attachToOrca: Bool? = nil
    ) {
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
        let shouldAttachToOrca: Bool = {
            if let attachToOrca { return attachToOrca }
            if let harness = state.harness { return harness.isOrca }
            if let harness = HarnessIdNormalizer.normalize(botId) { return harness.isOrca }
            return true
        }()
        let rawPlacement = PetPlacement.fromDrop(
            screenCenterX: screenClamped.x,
            screenBottomY: screenClamped.y,
            orcaFrame: shouldAttachToOrca ? orcaAppKitFrame : nil,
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
        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
        bots[botId] = state
        persistState()
    }

    @discardableResult
    public func handlePetClicked(botId rawBotId: String, now: Double) -> PetClickResult? {
        guard let botId = Self.normalizeEntityId(rawBotId),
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
        guard let botId = Self.normalizeEntityId(rawBotId) else { return }
        placements.removeValue(forKey: botId)
        if var state = bots[botId] {
            state.placement = nil
            state.isDragging = false
            let slot = SlotAllocator.allocateSlot(
                for: botId,
                occupied: occupiedFreeTargets(excluding: botId),
                stageWidth: stageWidth,
                spriteWidth: spriteWidth,
                dockEdge: SlotAllocator.effectiveDockEdge(for: config.displayMode, configured: config.dockEdge)
            )
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            bots[botId] = state
        }
        persistState()
    }

    public func hideBot(botId rawBotId: String, now: Double) {
        guard let botId = Self.normalizeEntityId(rawBotId) else { return }
        hiddenBots.insert(botId)
        if let state = bots[botId], let utt = state.activeTTSUtterance {
            ttsMatcher.markConsumed(utt, now: now)
        }
        clearInteractionsInvolving(botId: botId)
        bots.removeValue(forKey: botId)
        persistState()
    }

    public func unhideBot(botId rawBotId: String, now: Double) {
        guard let botId = Self.normalizeEntityId(rawBotId) else { return }
        hiddenBots.remove(botId)
        persistState()
        reconcileResidentAndDutyBots(now: now)
    }

    public func showAllHiddenBots(now: Double) {
        hiddenBots.removeAll()
        persistState()
        reconcileResidentAndDutyBots(now: now)
    }

    /// Resets all custom pinned anchors and edge-peek states back to the safe smart-dock edge without altering hidden bots.
    public func resetPositions(now: Double) {
        placements.removeAll()
        persistedPeekEdges.removeAll()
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
            state.peekEdge = .none
            state.peekRevealed = false
            state.peekHoverStartedAt = nil
            state.peekHoverEndedAt = nil
            state.peekAutoHideAfterAt = nil
            state.freeHomeX = slot
            state.x = slot
            state.targetX = slot
            state.nextStrollAt = now + nextStrollPauseSec(for: botId)
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
        clearAllInteractions()
        bots.removeAll()
        ttsMatcher.clearAll()
        reconcileResidentAndDutyBots(now: now)
    }

    public func clearSimulatedBots(now: Double) {
        let simIds = bots.values.filter { $0.isSimulated }.map { $0.botId }
        for botId in simIds {
            clearInteractionsInvolving(botId: botId)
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
        if let resumedConfig = config.resumingIfPauseExpired(at: now) {
            config = resumedConfig
            if stageVisibilityReason == "paused" {
                if let lastSnapshot {
                    _ = applySnapshotInternal(
                        lastSnapshot,
                        displayDecision: (lastDisplayDecision?.reason == "paused") ? nil : lastDisplayDecision,
                        emitSoundAlerts: false,
                        immediateExit: false,
                        ignoreSnapshotHidden: false,
                        ignoreSnapshotRuntimeGate: true,
                        recallShowcaseIds: [],
                        recallShowcaseUntil: nil,
                        forceVisibleForRecall: false,
                        now: now
                    )
                } else {
                    isStageVisible = true
                    stageVisibilityReason = "resumed"
                    for botId in Array(bots.keys) {
                        guard var st = bots[botId] else { continue }
                        if !isEntityHidden(entityId: botId, snapshotHidden: false) {
                            st.isVisibleOnStage = true
                            st.visibilityReason = "resumed"
                        }
                        bots[botId] = st
                    }
                }
            }
        }

        // Expire global recall showcase window cleanly so follow/desktop visibility resumes automatically.
        if let recallEnd = recallVisibilityUntil, now >= recallEnd {
            recallVisibilityUntil = nil
            bots.removeValue(forKey: BotRegistry.onboardingGuideProfileId)
            if let lastSnapshot {
                _ = applySnapshotInternal(
                    lastSnapshot,
                    displayDecision: lastDisplayDecision,
                    emitSoundAlerts: false,
                    immediateExit: false,
                    ignoreSnapshotHidden: false,
                    ignoreSnapshotRuntimeGate: (lastSnapshot.runtimeState != .running && !config.paused && config.enabled),
                    recallShowcaseIds: [],
                    recallShowcaseUntil: nil,
                    forceVisibleForRecall: false,
                    now: now
                )
            }
        }

        let isPausedOrDisabled = (config.paused && config.isPaused(at: now))
            || (!config.enabled && !config.paused)
            || (!isStageVisible && (stageVisibilityReason == "paused" || stageVisibilityReason == "disabled"))
        if isPausedOrDisabled {
            for botId in Array(bots.keys) {
                guard var st = bots[botId] else { continue }
                if st.isMoving || st.lastDisplacementPt != 0.0 {
                    st.isMoving = false
                    st.lastDisplacementPt = 0.0
                    if !st.isDragging && st.phase == .working {
                        syncStationaryOrMovingAnimation(&st, deltaX: 0.0, now: now)
                    }
                    bots[botId] = st
                }
            }
            return !bots.isEmpty
        }

        ttsMatcher.prune(now: now)
        recentClickSpeechByBot = recentClickSpeechByBot.filter { now - $0.value.clickedAt < 15.0 }
        emittedSoundKeys = emittedSoundKeys.filter { now - $0.value < 600.0 }
        recentWorkEndByBot = recentWorkEndByBot.filter { now - $0.value < 30.0 }
        lastPairCollabAt = lastPairCollabAt.filter { now - $0.value < 600.0 }
        tickInteractions(now: now)

        if hasScopeContext && !config.showDiscoveredBots && config.appearanceScope != .all {
            pruneExpiredEngagements(now: now)
            dismissIneligibleBots(now: now)
        }

        var toRemove: [String] = []

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            state.isMoving = false
            state.lastDisplacementPt = 0.0

            // 1. Enforce bubble TTL, hover pause, waiting dimming, & TTS self-healing
            let bubbleExpired = enforceBubbleLifecycle(&state, dt: safeDt, now: now)

            // 1.5. Edge-peek hover reveal / tuck & post-done auto-hide
            tickPeekState(&state, now: now)

            // 1.6. Expire temporary post-recall showcase / ephemeral guide cleanly
            if let showcaseEnd = state.recallShowcaseUntil, now >= showcaseEnd {
                state.recallShowcaseUntil = nil
                if state.isEphemeralGuide {
                    toRemove.append(botId)
                    continue
                }
                if state.isProjectedFromSnapshot && state.urgency == .idle && !state.isPinned {
                    if !isUserInteractingWithBot(state, now: now) {
                        startLeaving(&state, now: now)
                    } else {
                        state.pendingLeaveAfterInteraction = true
                    }
                } else if !state.isProjectedFromSnapshot && !state.isResident && !Self.isActiveWorkPhase(state.phase) && config.dutyBot != botId && !state.isPinned {
                    if !isUserInteractingWithBot(state, now: now) {
                        startLeaving(&state, now: now)
                    } else {
                        state.pendingLeaveAfterInteraction = true
                    }
                }
            }

            // 2. While dragged, hold lifted pose and keep animation ticking smoothly
            if state.isDragging {
                setAnimation(&state, .jumping)
                state.preferredExtendedKey = nil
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
                    state.preferredExtendedKey = nil
                }
            }

            // 3.5. Resume deferred exit once drag & click interaction naturally finish
            if state.pendingLeaveAfterInteraction && !isUserInteractingWithBot(state, now: now) {
                if state.isProjectedFromSnapshot && state.urgency == .idle && !state.isPinned {
                    startLeaving(&state, now: now)
                } else {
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
            }

            // 4. Phase progression & calm movement (no locomotion unless actual displacement occurs on this tick)
            switch state.phase {
            case .entering(let next):
                if !state.isProjectedFromSnapshot,
                   state.origin == .external,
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
                    if abs(dx) <= StageAnimationPolicy.movementEpsilonPt || (safeDt > 0.0 && abs(dx) <= step) {
                        state.x = state.targetX
                        applySteadyPhase(&state, next: next, now: now)
                    } else if safeDt > 0.0 {
                        let moved = (dx > 0.0 ? step : -step)
                        state.x += moved
                        if !inClickReaction {
                            syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                        } else {
                            state.isMoving = true
                            state.lastDisplacementPt = abs(moved)
                        }
                    } else if !inClickReaction {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    }
                }

            case .working:
                // Anti-zombie TTL applies only to legacy non-Snapshot events (`SessionStore` owns all v2 TTLs).
                if !state.isProjectedFromSnapshot,
                   state.origin == .external,
                   let lastBeat = state.lastExternalHeartbeatAt,
                   (now - lastBeat) >= Self.externalActiveTTLSec,
                   !isUserInteractingWithBot(state, now: now) {
                    state.lastExternalHeartbeatAt = nil
                    finishTransientPhase(&state, now: now)
                    break
                }
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt)
                if !inClickReaction {
                    syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                } else if abs(moved) > StageAnimationPolicy.movementEpsilonPt {
                    state.isMoving = true
                    state.lastDisplacementPt = abs(moved)
                }

            case .waiting:
                if !state.isProjectedFromSnapshot,
                   state.origin == .external,
                   let lastBeat = state.lastExternalHeartbeatAt,
                   (now - lastBeat) >= Self.externalActiveTTLSec,
                   !isUserInteractingWithBot(state, now: now) {
                    state.lastExternalHeartbeatAt = nil
                    finishTransientPhase(&state, now: now)
                    break
                }
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt)
                if !inClickReaction {
                    syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                } else if abs(moved) > StageAnimationPolicy.movementEpsilonPt {
                    state.isMoving = true
                    state.lastDisplacementPt = abs(moved)
                }

            case .failed:
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt)
                if !inClickReaction {
                    syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                }
                if !state.isProjectedFromSnapshot {
                    let failedDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= Self.failedHoldSec))
                    if failedDone {
                        finishTransientPhase(&state, now: now)
                    }
                }

            case .reviewing:
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt)
                if !inClickReaction {
                    syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                }
                if !state.isProjectedFromSnapshot {
                    let minHold = (state.activity == .proud)
                        ? max(config.bubbleDurationSec, Self.proudHoldSec)
                        : config.bubbleDurationSec
                    let reviewDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= minHold))
                    if reviewDone {
                        finishTransientPhase(&state, now: now)
                    }
                }

            case .leaving:
                state.bubble = nil
                if state.isAnchored {
                    let dx = state.anchoredTargetX - state.anchoredX
                    let step = Self.leaveSpeedPtPerSec * safeDt
                    if abs(dx) <= StageAnimationPolicy.movementEpsilonPt || (safeDt > 0.0 && abs(dx) <= step) {
                        toRemove.append(botId)
                        continue
                    } else if safeDt > 0.0 {
                        let moved = (dx > 0.0 ? step : -step)
                        state.anchoredX += moved
                        syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                    } else {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    }
                } else {
                    let dx = state.targetX - state.x
                    let step = Self.leaveSpeedPtPerSec * safeDt
                    if abs(dx) <= StageAnimationPolicy.movementEpsilonPt || (safeDt > 0.0 && abs(dx) <= step) {
                        toRemove.append(botId)
                        continue
                    } else if safeDt > 0.0 {
                        let moved = (dx > 0.0 ? step : -step)
                        state.x += moved
                        syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
                    } else {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
            clearInteractionsInvolving(botId: botId)
            bots.removeValue(forKey: botId)
        }

        if !toRemove.isEmpty && lastSnapshot == nil {
            reconcileResidentAndDutyBots(now: now)
        }

        return !bots.isEmpty
    }

    // MARK: - Bubble Watchdog, Hover Pause & Reminder Protection

    private func clearInteractionsInvolving(botId: String) {
        let matched = activeInteractionsById.filter { $0.value.interaction.fromBot == botId || $0.value.interaction.toBot == botId }
        for (ixId, record) in matched {
            activeInteractionsById.removeValue(forKey: ixId)
            clearInteractionFields(ixId: ixId, ix: record.interaction)
        }
    }

    private func preserveWaitingReminderIfNeeded(_ state: inout StageBotState) {
        if state.phase == .waiting,
           let cur = state.bubble,
           (cur.kind == .waiting || cur.kind == .asking),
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
        } else if bubble.kind != .waiting && bubble.kind != .asking && bubble.expiresAt == nil {
            bubble.expiresAt = bubble.hardExpiresAt
        }

        // Asking reminders stay full opacity permanently until replaced/answered.
        // Waiting reminder bubbles gently dim after 20s to stay unobtrusive, restoring full clarity on hover.
        guard let effectiveExpiry = bubble.effectiveExpiresAt else {
            if bubble.kind == .asking {
                bubble.alpha = 1.0
            } else if bubble.kind == .waiting {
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
                    if dt <= 0.0 {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else if abs(dx) <= step {
                        state.anchoredX = state.anchoredTargetX
                        state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else {
                        let moved = (dx > 0 ? step : -step)
                        state.anchoredX += moved
                        syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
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
                    syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
                    if dt <= 0.0 {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else if abs(dx) <= step {
                        state.x = state.targetX
                        state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else {
                        let moved = (dx > 0 ? step : -step)
                        state.x += moved
                        syncStationaryOrMovingAnimation(&state, deltaX: moved, now: now)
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
                    syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    return
                }
            }
        }

        if inClickReaction { return }

        if let waveEnd = state.dutyWaveEndsAt {
            if now >= waveEnd {
                state.dutyWaveEndsAt = nil
                state.nextDutyWaveAt = now + 28.0
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            } else {
                setAnimation(&state, .waving)
                state.preferredExtendedKey = nil
            }
        } else {
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            if let nextWave = state.nextDutyWaveAt, now >= nextWave {
                state.dutyWaveEndsAt = now + 1.15
                setAnimation(&state, .waving)
                state.preferredExtendedKey = nil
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
            isResident: true,
            peekEdge: persistedPeekEdges[profile.id] ?? .none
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
        if state?.activeInteractionId != nil {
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

    private func enterOrTransition(
        botId: String,
        to target: SteadyPhase,
        message: String?,
        isSimulated: Bool,
        initialActivity: BotActivityKind? = nil,
        initialHostApp: String? = nil,
        now: Double
    ) {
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
                existing.isMoving = false
                existing.lastDisplacementPt = 0.0
                existing.preferredExtendedKey = nil
                setAnimation(&existing, .idle)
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
        let startX = SlotAllocator.offscreenEntryX(targetX: targetX, stageWidth: stageWidth, spriteWidth: spriteWidth)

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
            animation: .idle,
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
            isResident: shouldBeResident(botId: botId),
            activity: initialActivity,
            peekEdge: persistedPeekEdges[botId] ?? .none,
            peekRevealed: (persistedPeekEdges[botId] ?? .none) != .none && (target == .working || target == .waiting),
            hostApp: initialHostApp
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
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            let isAsking = (state.activity == .asking)
            let kind: BubbleKind = isAsking ? .asking : .waiting
            let fallback = nextRotatedStatusMessage(kind: kind, botId: state.botId)
            let text = state.pendingMessage ?? fallback
            let waitingBubble = PetBubble(
                text: text,
                kind: kind,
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
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)

            let matchedTTS = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now)
            let baseHold = min(TTSMatcher.maxDynamicHardTTLSec, matchedTTS?.durationSec ?? config.bubbleDurationSec)
            let hold = (state.activity == .proud) ? max(baseHold, Self.proudHoldSec) : baseHold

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
            state.activity = nil
            state.toolCallsInTurn = 0
            state.bubble = nil
            state.savedReminderBubble = nil
            state.activeTTSUtterance = nil
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 22.0
            if state.peekEdge != .none && state.peekAutoHideAfterAt == nil {
                state.peekAutoHideAfterAt = now + Self.peekAutoHideAfterDoneSec
            }
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)

        case .roaming:
            state.phase = .roaming
            state.activity = nil
            state.toolCallsInTurn = 0
            state.savedReminderBubble = nil
            state.taskStartedAt = nil
            state.dutyWaveEndsAt = nil
            state.nextDutyWaveAt = now + 22.0
            state.nextStrollAt = now + nextStrollPauseSec(for: state.botId)
            if state.peekEdge != .none && state.peekAutoHideAfterAt == nil {
                state.peekAutoHideAfterAt = now + Self.peekAutoHideAfterDoneSec
            }
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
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
                if Self.isProtectedAskingState(state) {
                    if utt.isPlaying {
                        state.speechSuppressedByAsking = true
                        bots[botId] = state
                    }
                    break
                }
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
                        alpha: 1.0,
                        cwdBasename: state.cwdBasename,
                        badgeLabel: state.badgeSpec?.label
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
        clearInteractionsInvolving(botId: state.botId)
        state.phase = .leaving
        state.phaseEnteredAt = now
        state.pendingLeaveAfterInteraction = false
        state.peekHoverStartedAt = nil
        state.peekHoverEndedAt = nil
        state.bubble = nil
        state.savedReminderBubble = nil
        state.taskStartedAt = nil
        state.activeTTSUtterance = nil
        state.facingOverride = nil
        state.isMoving = false
        state.lastDisplacementPt = 0.0
        state.preferredExtendedKey = nil
        if state.isAnchored {
            let frame = PetGeometry.bestScreenFrame(for: CGPoint(x: state.anchoredX, y: state.anchoredY), frames: screenFrames)
            let goLeft = (state.anchoredX - Double(frame.minX)) <= (Double(frame.maxX) - state.anchoredX)
            let exitStep = 68.0
            state.anchoredTargetX = goLeft ? (state.anchoredX - exitStep) : (state.anchoredX + exitStep)
            setAnimation(&state, .idle)
        } else {
            state.targetX = SlotAllocator.offscreenExitX(currentX: state.x, stageWidth: stageWidth, spriteWidth: spriteWidth)
            setAnimation(&state, .idle)
        }
    }

    private func stepSteadyHorizontalDisplacement(
        _ state: inout StageBotState,
        speedPtPerSec: Double,
        dt: Double
    ) -> Double {
        guard !state.isAnchored, !state.isDragging, dt > 0.0 else {
            return 0.0
        }
        let dx = state.targetX - state.x
        guard abs(dx) > StageAnimationPolicy.movementEpsilonPt else {
            state.x = state.targetX
            return 0.0
        }
        let step = speedPtPerSec * dt
        if abs(dx) <= step {
            state.x = state.targetX
            return 0.0
        }
        let moved = (dx > 0.0 ? step : -step)
        state.x += moved
        return moved
    }

    private func syncStationaryOrMovingAnimation(
        _ state: inout StageBotState,
        deltaX: Double,
        now: Double
    ) {
        let inClickReaction: Bool = {
            guard let end = state.clickReactionEndsAt else { return false }
            return now < end
        }()
        let clickElapsed = state.clickReactionStartedAt.map { max(0.0, now - $0) } ?? 0.0
        let selection = StageAnimationPolicy.resolve(
            phase: state.phase,
            activity: state.activity,
            deltaX: deltaX,
            isDragging: state.isDragging,
            inClickReaction: inClickReaction,
            clickElapsed: clickElapsed,
            clickHopDurationSec: Self.clickHopDurationSec,
            inDutyWave: (state.dutyWaveEndsAt.map { now < $0 } ?? false)
        )
        setAnimation(&state, selection.baseAnimation)
        state.preferredExtendedKey = selection.preferredExtendedKey
        state.isMoving = selection.movement.isMoving
        state.lastDisplacementPt = selection.movement.isMoving ? abs(deltaX) : 0.0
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
            hiddenBots: Array(hiddenBots).sorted(),
            peekEdges: persistedPeekEdges
        ))
    }
}
