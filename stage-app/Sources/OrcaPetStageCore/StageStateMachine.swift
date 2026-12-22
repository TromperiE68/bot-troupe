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
    /// `true` when this bubble is an agent-authored persona line (`bubble_source: "agent_say"`).
    public var isAgentSay: Bool
    /// `true` while the agent_say countdown is suspended waiting for the turn's `done`/`failed` event.
    public var isAgentSayPendingDone: Bool
    /// Event id that produced this agent_say line (identity for change detection / release watchdog).
    public var agentSayEventId: String?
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
        isAgentSay: Bool = false,
        isAgentSayPendingDone: Bool = false,
        agentSayEventId: String? = nil,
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
        self.isAgentSay = isAgentSay
        self.isAgentSayPendingDone = isAgentSayPendingDone
        self.agentSayEventId = agentSayEventId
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
    public var locomotionGait: StageLocomotionGait = .stationary
    public var locomotionStateEnteredAt: Double = 0.0
    public var idleCalmSince: Double? = nil
    public var interactionRole: InteractionRole? = nil
    public var interactionCue: StageInteractionChoreographyCue? = nil
    public var speechSuppressedByAsking: Bool = false
    public var preferredExtendedKey: String? = nil
    /// Non-nil strictly during the brief post-recall showcase window (never persisted, not a session TTL).
    public var recallShowcaseUntil: Double? = nil
    /// True strictly for the ephemeral onboarding guide pet (`stage-guide`); never registered or persisted.
    public var isEphemeralGuide: Bool = false
    /// P0-1: `true` when `urgency == .asking` came from non-asking `waiting`/`blocked` (renders Row 6 `waiting` instead of Row 14 `asking`).
    public var isWaitingOnly: Bool = false
    /// Goal 3: Timestamp until which incoming `working` events must NOT replace the receiver's interaction pose/bubble.
    public var interactionProtectionUntil: Double? = nil
    /// P1-6: Effective click hop duration synced to the active skin's `jumping` frame total duration.
    public var effectiveClickHopDurationSec: Double = StageStateMachine.clickHopDurationSec
    /// P1-1: Per-idle-period one-shot latch guaranteeing `transition_sleep_in` plays cleanly once when crossing 45s.
    public var sleepInTransitionPlayed: Bool = false
    /// Goal 2: Sanitized winning session summary line for bubble display.
    public var winningSummary: String? = nil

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
            "locomotion_gait": locomotionGait.rawValue,
            "interaction_role": interactionRole?.rawValue as Any? ?? NSNull(),
            "interaction_phase": interactionCue?.phase.rawValue as Any? ?? NSNull(),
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
            "bubble_is_agent_say": bubble?.isAgentSay ?? false,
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
    public static let walkSpeedPtPerSec: Double = 48.0
    public static let enterSpeedPtPerSec: Double = 175.0
    public static let leaveSpeedPtPerSec: Double = 185.0
    public static let collabMoveSpeedPtPerSec: Double = 135.0
    public static let strollSpeedPtPerSec: Double = 48.0
    public static let walkToRunDistancePt: Double = 120.0
    public static let runToWalkDistancePt: Double = 85.0
    public static let minLocomotionHoldSec: Double = 0.35
    public static let arrivalEpsilonPt: Double = 0.75
    public static let activityMinDisplaySec: Double = 1.0
    public static let activityHoldAfterClearSec: Double = 5.0
    public static let idleAutoThinkingWindowSec: Double = 7.0
    public static let idleAutoRunningWindowSec: Double = 4.0
    public static let idleAutoTailRestSec: Double = 1.0
    public static let idleAutoRestWindowSec: Double = 3.0
    public static let idleAutoLeadRestSec: Double = 2.0
    public static let dozeAfterIdleSec: Double = 45.0
    public static let sleepAfterIdleSec: Double = 120.0
    public static let transitionPulseDurationSec: Double = 0.45
    public static let maxQueuedInteractionsPerBot: Int = 4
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
    public static let interactionReplyProgressThreshold: Double = 0.66
    public static let interactionReceiverProtectionSec: Double = 2.8
    public static let maxInteractionPairSpacingPt: Double = 240.0
    public static let collabDurationSec: Double = 4.5
    public static let collabPairWindowSec: Double = 4.0
    public static let collabGlobalCooldownSec: Double = 120.0
    public static let collabPairCooldownSec: Double = 300.0
    public static let peekRevealDelaySec: Double = 0.15
    public static let peekHideDelaySec: Double = 0.30
    public static let peekAutoHideAfterDoneSec: Double = 10.0
    public static let ttsPostPlayHoldSec: Double = 4.0
    public static let clickSpeechRenewHoldSec: Double = 1.5
    public static let maxReviewHoldSec: Double = 14.0
    public static let maxBubbleHardTTLSec: Double = 14.0
    /// Watchdog cap for a suspended `agent_say` bubble while the turn is still working (abnormal-disconnect release).
    public static let agentSayPendingSafetyCapSec: Double = 120.0
    /// Minimum post-`done` dwell for an `agent_say` bubble (aligned with the finished-output settle point).
    public static let agentSayDoneMinDwellSec: Double = 8.0
    /// Default dwell for a standalone `agent_say` (no active working turn / no following `done`).
    public static let agentSayStandaloneDwellSec: Double = 8.0
    public static let externalActiveTTLSec: Double = 20.0 * 60.0
    public static let lateTTSUpgradeWindowSec: Double = 6.0
    public static let clickBubbleDurationSec: Double = 4.2
    public static let clickReactionDurationSec: Double = 1.61
    public static let clickHopDurationSec: Double = 0.77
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
    public private(set) var behaviorPolicy: StageBehaviorRuntimePolicy = .init()
    private var lingerTracker = StageBotLingerTracker()
    private var hasScopeContext: Bool = false
    private var lastOrcaSplitNamedBots: Bool? = nil
    private var recallVisibilityUntil: Double? = nil
    private var activeAskingSessionByEntity: [String: (sessionKey: SessionKey, turnId: String?, dedupeKey: String)] = [:]
    private var lastProjectedUrgencyByEntity: [String: UrgencyLevel] = [:]

    private let stateStore: PetStateStore?
    private var frameDurationsProvider: (String, PetAnimationName) -> [Double]
    private var extendedFrameDurationsProvider: (String, String) -> [Double]? = { _, _ in nil }
    private var shouldLoopProvider: (String, PetAnimationName, String?) -> Bool = { _, _, _ in true }
    private var hasExtendedAnimationProvider: (String, String?) -> Bool = { _, _ in false }
    private var strollCounter: UInt64 = 0
    private var messageRotationCounter: UInt64 = 0
    private var dragRollbacks: [String: DragRollbackSnapshot] = [:]
    private var recentClickSpeechByBot: [String: [(phrase: String, clickedAt: Double)]] = [:]
    private static let maxRecentClickEntriesPerBot: Int = 8
    private static let recentClickEchoWindowSec: Double = 15.0
    private var activeInteractionsById: [String: ActiveInteractionRecord] = [:]
    private var pendingInteractionsByBot: [String: [StageInteraction]] = [:]
    private var snapshotInteractionIds = Set<String>()
    private var scheduledReplyInteractionIds: Set<String> = []
    private var displayedActivityByBot: [String: (activity: BotActivityKind?, changedAt: Double)] = [:]
    private var activityHoldByBot: [String: (activity: BotActivityKind, holdUntil: Double)] = [:]
    private var transitionPulseByBot: [String: (key: String, endsAt: Double)] = [:]
    private var interactionSeq: UInt64 = 0
    private var pendingSoundAlerts: [SoundAlertEvent] = []
    private var emittedSoundKeys: [String: Double] = [:]
    private var askingEpisodeByBot: [String: String] = [:]
    private var soundEpisodeSeq: UInt64 = 0
    private var recentWorkEndByBot: [String: Double] = [:]
    /// Last released (safety-capped or expired) `agent_say` bubble identity per bot, preventing the
    /// same summary from re-appearing while its winning session is stuck in `working`.
    private var releasedAgentSayByBot: [String: String] = [:]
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
        self.behaviorPolicy = StageBehaviorRuntimePolicy.fromConfig(config)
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

    public func setExtendedFrameDurationsProvider(_ provider: @escaping (String, String) -> [Double]?) {
        self.extendedFrameDurationsProvider = provider
    }

    public func setShouldLoopProvider(_ provider: @escaping (String, PetAnimationName, String?) -> Bool) {
        self.shouldLoopProvider = provider
    }

    public func setHasExtendedAnimationProvider(_ provider: @escaping (String, String?) -> Bool) {
        self.hasExtendedAnimationProvider = provider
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

    /// Returns `nil` when running horizontally so static office poses never mix with running sprites,
    /// while preserving matching `walking-right`/`walking-left` keys during `.walking` gait.
    public func preferredExtendedKey(for botId: String) -> String? {
        guard let state = bots[botId] else { return nil }
        if state.isMoving {
            return state.locomotionGait == .walking ? state.preferredExtendedKey : nil
        }
        return state.preferredExtendedKey ?? state.activity?.rawValue
    }

    /// Resolves the activity kind to display (including periodic `idle`/`thinking` alternation when working without an explicit tool activity).
    public func displayActivity(for botId: String, now: Double = Date().timeIntervalSince1970) -> BotActivityKind? {
        guard let state = bots[botId] else { return nil }
        return resolvedDisplayActivity(for: state, now: now)
    }

    private static func isHoldableWorkActivity(_ activity: BotActivityKind) -> Bool {
        switch activity {
        case .thinking, .reading, .coding, .running, .running_cmd, .searching, .compacting:
            return true
        case .asking, .proud:
            return false
        }
    }

    private func resolvedDisplayActivity(for state: StageBotState, now: Double) -> BotActivityKind? {
        let isHighPriorityInterrupt = state.isDragging
            || Self.isProtectedAskingState(state)
            || state.activity == .asking
            || state.activity == .proud
            || state.phase == .failed
            || state.phase == .leaving
            || state.activeInteractionId != nil
            || (state.clickReactionEndsAt.map { now < $0 } ?? false)

        if isHighPriorityInterrupt {
            activityHoldByBot.removeValue(forKey: state.botId)
            displayedActivityByBot[state.botId] = (state.activity, now)
            return state.activity
        }

        let candidate: BotActivityKind? = {
            if let explicit = state.activity {
                if state.phase == .working && Self.isHoldableWorkActivity(explicit) {
                    activityHoldByBot[state.botId] = (explicit, now + Self.activityHoldAfterClearSec)
                }
                return explicit
            }
            if state.phase == .working,
               let held = activityHoldByBot[state.botId] {
                if now < held.holdUntil {
                    return held.activity
                }
                activityHoldByBot.removeValue(forKey: state.botId)
            }
            if state.phase == .working, !state.isMoving {
                let elapsed = max(0.0, now - state.phaseEnteredAt)
                let cycle = Self.idleAutoLeadRestSec
                    + Self.idleAutoThinkingWindowSec
                    + Self.idleAutoRunningWindowSec
                    + Self.idleAutoTailRestSec
                let pos = elapsed.truncatingRemainder(dividingBy: cycle)
                // 14s cycle: [0, 2) idle, [2, 9) thinking (7.0s), [9, 13) running (4.0s), [13, 14) idle (total rest 3.0s).
                if pos >= Self.idleAutoLeadRestSec
                    && pos < Self.idleAutoLeadRestSec + Self.idleAutoThinkingWindowSec {
                    return .thinking
                }
                if pos >= Self.idleAutoLeadRestSec + Self.idleAutoThinkingWindowSec
                    && pos < Self.idleAutoLeadRestSec + Self.idleAutoThinkingWindowSec + Self.idleAutoRunningWindowSec {
                    return .running
                }
                return nil
            }
            return nil
        }()

        let bypassDebounce = (state.phase != .working) || (state.activity != nil)
        if bypassDebounce {
            displayedActivityByBot[state.botId] = (candidate, now)
            return candidate
        }

        guard let last = displayedActivityByBot[state.botId] else {
            displayedActivityByBot[state.botId] = (candidate, now)
            return candidate
        }
        if last.activity == candidate {
            return candidate
        }
        if (now - last.changedAt) < Self.activityMinDisplaySec {
            return last.activity
        }
        displayedActivityByBot[state.botId] = (candidate, now)
        return candidate
    }

    public func queuedInteractions(for botId: String) -> [StageInteraction] {
        guard let norm = Self.normalizeEntityId(botId) else { return [] }
        return pendingInteractionsByBot[norm] ?? []
    }

    public func secondaryMotionProfile(
        for botId: String,
        reduceMotion: Bool = false,
        now: Double = Date().timeIntervalSince1970
    ) -> StageSecondaryMotionProfile {
        guard let state = bots[botId] else { return .neutral }
        let activityLevel = config.animationActivity
        if activityLevel.isStaticOff {
            return .neutral
        }
        let idleDur = state.idleCalmSince.map { max(0.0, now - $0) } ?? 0.0
        let cadence = max(0.25, activityLevel.cadenceScale)
        let raw = StageSecondaryMotionProfile.resolve(
            phase: state.phase,
            activity: resolvedDisplayActivity(for: state, now: now),
            gait: state.locomotionGait,
            idleDurationSec: idleDur,
            interactionRole: state.interactionRole,
            interactionPhase: state.interactionCue?.phase,
            reduceMotion: reduceMotion,
            now: now * cadence,
            isWaitingOnly: state.isWaitingOnly
        )
        let amp = activityLevel.motionAmplitudeScale
        guard amp < 0.999 else { return raw }
        return StageSecondaryMotionProfile(
            bobY: raw.bobY * amp,
            breathScaleX: 1.0 + (raw.breathScaleX - 1.0) * amp,
            breathScaleY: 1.0 + (raw.breathScaleY - 1.0) * amp,
            tiltRad: raw.tiltRad * amp,
            sparkKind: raw.sparkKind,
            particleKind: raw.particleKind,
            isDozing: raw.isDozing,
            isSleeping: raw.isSleeping
        )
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

    /// Candidate TTS matcher bot identifiers for a stage entity id.
    /// Split named bots (`orcaSplitNamedBots`) live under canonical `"orca:<slug>"` entity keys while
    /// the TTS daemon / CLI / MCP reports the bare `<slug>` (or, for legacy flat entities, the reverse),
    /// so every `TTSMatcher` lookup must consider both representations.
    public static func ttsBotAliases(for entityId: String) -> [String] {
        var aliases: [String] = []
        let trimmed = entityId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let normalized = normalizeEntityId(trimmed), !aliases.contains(normalized) {
            aliases.append(normalized)
        } else if !trimmed.isEmpty, !aliases.contains(trimmed) {
            aliases.append(trimmed)
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: trimmed),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           !aliases.contains(slug) {
            aliases.append(slug)
        }
        // Legacy flat slug entity id ("sakiko") still matches canonical TTS bot ids ("orca:sakiko").
        if !trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix),
           let slug = BotIdNormalizer.normalize(trimmed),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           !HarnessIdNormalizer.isHarnessOrAlias(trimmed) {
            let canonical = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
            if !aliases.contains(canonical) {
                aliases.append(canonical)
            }
            if !aliases.contains(slug) {
                aliases.append(slug)
            }
        }
        return aliases
    }

    /// Alias-aware `TTSMatcher.isPlaying` lookup for a stage entity id.
    private func isTTSPlaying(botId: String, now: Double) -> Bool {
        for alias in Self.ttsBotAliases(for: botId) where ttsMatcher.isPlaying(botId: alias, now: now) {
            return true
        }
        return false
    }

    /// Alias-aware `TTSMatcher.bestUtterance` lookup for a stage entity id.
    private func bestTTSUtterance(botId: String, taskStartedAt: Double?, now: Double) -> TTSUtterance? {
        for alias in Self.ttsBotAliases(for: botId) {
            if let utt = ttsMatcher.bestUtterance(for: alias, taskStartedAt: taskStartedAt, now: now) {
                return utt
            }
        }
        return nil
    }

    /// Anchored hard deadline for a live TTS utterance.
    /// `TTSMatcher.firstSeenAt(for:)` prefers the actual audio-start anchor once playback begins,
    /// so bubbles created during synthesizing must be re-anchored to the playing deadline instead
    /// of keeping the earlier synthesizing-era hard cap.
    private func anchoredTTSHardEnd(for utt: TTSUtterance, phaseCapBase: Double? = nil, now: Double) -> Double {
        let firstSeen = ttsMatcher.firstSeenAt(for: utt.dedupKey) ?? now
        let hardTTL = max(utt.effectiveHardTTLSec, ttsMatcher.hardTTL(for: utt.dedupKey))
        let anchored = firstSeen + hardTTL
        if let phaseCapBase {
            let capBase = max(phaseCapBase, firstSeen)
            return min(anchored, capBase + max(Self.maxReviewHoldSec, hardTTL))
        }
        return anchored
    }

    private func anchoredTTSHardEnd(dedupKey: String, fallbackFirstSeen: Double, phaseCapBase: Double? = nil) -> Double {
        let firstSeen = ttsMatcher.firstSeenAt(for: dedupKey) ?? fallbackFirstSeen
        let hardTTL = ttsMatcher.hardTTL(for: dedupKey)
        let anchored = firstSeen + hardTTL
        if let phaseCapBase {
            let capBase = max(phaseCapBase, firstSeen)
            return min(anchored, capBase + max(Self.maxReviewHoldSec, hardTTL))
        }
        return anchored
    }

    /// Refreshes an existing live-TTS bubble's hard cap to the current anchored deadline.
    private func refreshAnchoredTTSHardExpiry(_ bubble: inout PetBubble, phaseCapBase: Double? = nil) {
        guard bubble.isFromTTS, bubble.wasStreamingTTS, let key = bubble.ttsDedupKey else { return }
        let hardEnd = anchoredTTSHardEnd(
            dedupKey: key,
            fallbackFirstSeen: bubble.createdAt,
            phaseCapBase: phaseCapBase
        )
        if hardEnd > bubble.hardExpiresAt {
            bubble.hardExpiresAt = hardEnd
        }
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
        if config.animationActivity.isStaticOff {
            return bots.values.contains { $0.isVisibleOnStage && $0.isDragging }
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
            if let pulse = transitionPulseByBot[state.botId], now < pulse.endsAt { return true }
            switch state.phase {
            case .entering, .leaving:
                return true
            case .working, .waiting, .failed, .reviewing, .roaming, .duty:
                if state.isAnchored {
                    if abs(state.anchoredTargetX - state.anchoredX) > 1.0 && !Self.isProtectedAskingState(state) {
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
        behaviorPolicy = StageBehaviorRuntimePolicy.fromConfig(next)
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
            if var rawPlacement = rawPlacement(for: botId) {
                rawPlacement.roamRadius = next.roamRadiusPt
                placements[botId] = rawPlacement
                state.placement = resolvedClampedPlacement(from: rawPlacement)
            }
            bots[botId] = state
        }

        if !next.interactionEffectsEnabled {
            clearAllInteractions()
        }

        if next.animationActivity.isStaticOff {
            for botId in Array(bots.keys) {
                guard var state = bots[botId], !state.isDragging else { continue }
                state.isMoving = false
                state.lastDisplacementPt = 0.0
                state.locomotionGait = .stationary
                state.targetX = state.x
                state.anchoredTargetX = state.anchoredX
                state.clickReactionStartedAt = nil
                state.clickReactionEndsAt = nil
                state.dutyWaveEndsAt = nil
                state.frameIndex = 0
                state.frameElapsed = 0.0
                if case .entering(let nextPhase) = state.phase {
                    applySteadyPhase(&state, next: nextPhase, now: now)
                } else if state.phase != .leaving {
                    syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                }
                state.frameIndex = 0
                state.frameElapsed = 0.0
                bots[botId] = state
            }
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

    /// Explicitly overrides runtime behavior policy (used by tests or when external config updates policy).
    public func updateBehaviorPolicy(_ policy: StageBehaviorRuntimePolicy) {
        behaviorPolicy = policy
    }

    /// Resolves a persisted placement for `entityId`, checking canonical `"orca:<slug>"` first
    /// and falling back to an unambiguous non-harness legacy flat `<slug>` key from pre-v0.5.0 state files.
    public func rawPlacement(for entityId: String) -> PetPlacement? {
        if let direct = placements[entityId] {
            return direct
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: entityId),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = placements[slug] {
            return legacy
        }
        return nil
    }

    private func resolvedPeekEdge(for entityId: String) -> PeekEdge? {
        if let direct = persistedPeekEdges[entityId] {
            return direct
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: entityId),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = persistedPeekEdges[slug] {
            return legacy
        }
        return nil
    }

    public func resetAllProjectionState(now: Double) {
        clearAllInteractions()
        bots.removeAll()
        activityHoldByBot.removeAll()
        lingerTracker.clearAll()
        ttsMatcher.clearAll()
        dragRollbacks.removeAll()
        activeAskingSessionByEntity.removeAll()
        lastProjectedUrgencyByEntity.removeAll()
        emittedSoundKeys.removeAll()
        pendingSoundAlerts.removeAll()
        askingEpisodeByBot.removeAll()
        recentWorkEndByBot.removeAll()
        recentClickSpeechByBot.removeAll()
        releasedAgentSayByBot.removeAll()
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
        var summonedForInteractionIds = Set<String>()
        var interactionReferencedIds = Set<String>()
        for ix in liveSnapshotInteractions {
            let fromId: String? = resolveInteractionEntityId(ix.fromBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds) ?? {
                guard let candidate = canonicalInteractionEntityId(ix.fromBot, orcaSplit: snapshot.orcaSplitNamedBots),
                      !isEntityHidden(entityId: candidate, snapshotHidden: false) else {
                    return nil
                }
                return candidate
            }()
            let toId: String? = resolveInteractionEntityId(ix.toBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds) ?? {
                guard let candidate = canonicalInteractionEntityId(ix.toBot, orcaSplit: snapshot.orcaSplitNamedBots),
                      !isEntityHidden(entityId: candidate, snapshotHidden: false) else {
                    return nil
                }
                return candidate
            }()
            if let f = fromId, let t = toId, f != t {
                interactionReferencedIds.insert(f)
                interactionReferencedIds.insert(t)
                if !descriptorIds.contains(f) { summonedForInteractionIds.insert(f) }
                if !descriptorIds.contains(t) { summonedForInteractionIds.insert(t) }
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
                let isExplicitAskingDesc = desc.winningSession.map { $0.state == .asking || desc.activity == .asking } ?? true
                if desc.urgency == .asking && isExplicitAskingDesc {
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
                lingerTracker.clear(entityId: desc.entityId)
                if let existing = bots[desc.entityId], !existing.isDragging {
                    clearInteractionsInvolving(botId: desc.entityId)
                    bots.removeValue(forKey: desc.entityId)
                    exitedEntityIds.append(desc.entityId)
                }
                continue
            }

            if isNestedSuppressed {
                lingerTracker.clear(entityId: desc.entityId)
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
            if immediateExit {
                lingerTracker.clear(entityId: desc.entityId)
            }
            // Agent-output settle alignment: when this turn carries an `agent_say` persona bubble,
            // the pet must linger at least as long as the bubble's post-`done` dwell so the pet
            // never exits before the settled bubble finishes its full display window.
            let baseLingerSeconds = behaviorPolicy.effectiveLingerSeconds(for: desc.entityId)
            let hasAgentSayBubble: Bool = {
                if let winner = effectiveWinner,
                   winner.bubbleSource == .agentSay,
                   winner.summary?.isEmpty == false {
                    return true
                }
                return bots[desc.entityId]?.bubble?.isAgentSay == true
            }()
            let effectiveLingerSeconds = hasAgentSayBubble
                ? max(baseLingerSeconds, Self.agentSayDoneMinDwellSec)
                : baseLingerSeconds
            let lingerDecision: StageBotLingerTracker.Decision = immediateExit
                ? .none
                : lingerTracker.evaluate(
                    entityId: desc.entityId,
                    urgency: effectiveUrgency,
                    lingerSeconds: effectiveLingerSeconds,
                    isHidden: desc.isHidden,
                    now: now
                )
            let isLingering: Bool = {
                if case .lingering = lingerDecision { return true }
                return false
            }()
            let suppressTerminalForExpiredLinger = (lingerDecision == .forceImmediateExit)
            let isPresent: Bool = {
                if desc.isPinned || shouldStayForInteraction || isInRecallShowcase {
                    return true
                }
                if suppressTerminalForExpiredLinger && (effectiveUrgency == .done || effectiveUrgency == .failed || effectiveUrgency == .idle) {
                    return false
                }
                return effectiveUrgency.isActive || isLingering
            }()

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
                } else if isLingering && !entityDecision.visible && entityDecision.reason == "idle" && globalVisible {
                    entityVisible = isPresent && !globalSuppressed
                    entityReason = "lingering"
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
            let isExplicitAsking: Bool = {
                if effectiveUrgency != .asking { return false }
                if let winner = effectiveWinner {
                    return winner.state == .asking || effectiveActivity == .asking
                }
                return true
            }()
            let isWaitingOnly = (effectiveUrgency == .asking && !isExplicitAsking)
            let badgeSpec = SessionBadgeSpec.from(
                count: effectiveBadgeCount,
                hasAsking: effectiveUrgency == .asking
            )
            let resolvedActivity: BotActivityKind? = {
                if isExplicitAsking { return .asking }
                if isWaitingOnly { return nil }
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
                let runtimePlacement = rawPlacement(for: desc.entityId).map { resolvedClampedPlacement(from: $0) }
                let peek = resolvedPeekEdge(for: desc.entityId) ?? desc.snapshotPeekEdge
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
            state.isWaitingOnly = isWaitingOnly
            state.winningSummary = effectiveWinner?.summary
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
                let homeChanged = abs(state.freeHomeX - targetSlot) > 1.0
                state.freeHomeX = targetSlot
                if state.activeInteractionId == nil {
                    let isStrollCapableSteady = (state.phase == .roaming || state.phase == .working || state.phase == .waiting)
                    if !wasExisting || replaceSimulated || homeChanged || !isStrollCapableSteady {
                        state.targetX = targetSlot
                    }
                }
            }

            // Transition phase cleanly without restarting entry walk or overwriting `asking`.
            let inInteractionProtection = state.interactionProtectionUntil.map { now < $0 } ?? false
            if effectiveUrgency == .asking || effectiveUrgency == .failed {
                state.interactionProtectionUntil = nil
            }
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
                    let wasCalm = (prevPhase == .roaming || prevPhase == .duty)
                    let wokeFromDoze = state.idleCalmSince.map { (now - $0) >= Self.dozeAfterIdleSec } ?? false
                    state.idleCalmSince = nil
                    state.sleepInTransitionPlayed = false
                    state.dutyWaveEndsAt = nil
                    state.phase = .working
                    state.savedReminderBubble = nil
                    if !inInteractionProtection && state.activeInteractionId == nil {
                        if wokeFromDoze {
                            let dur = transitionDurationSec(for: desc.entityId, key: "transition_wake_up")
                            transitionPulseByBot[desc.entityId] = ("transition_wake_up", now + dur)
                        } else if wasExisting && wasCalm && (resolvedActivity == nil || resolvedActivity == .thinking) {
                            let dur = transitionDurationSec(for: desc.entityId, key: "transition_work_in")
                            transitionPulseByBot[desc.entityId] = ("transition_work_in", now + dur)
                        }
                    }
                    if prevStateUrgency != .working || state.taskStartedAt == nil {
                        state.taskStartedAt = now
                        state.phaseEnteredAt = now
                    }
                case .waiting:
                    state.idleCalmSince = nil
                    state.sleepInTransitionPlayed = false
                    state.dutyWaveEndsAt = nil
                    state.phase = .waiting
                    if effectiveUrgency == .asking && state.activeInteractionId == nil && state.isAnchored {
                        state.anchoredTargetX = state.anchoredX
                    }
                    if prevStateUrgency != .asking {
                        state.phaseEnteredAt = now
                    }
                case .failed:
                    state.idleCalmSince = nil
                    state.sleepInTransitionPlayed = false
                    state.dutyWaveEndsAt = nil
                    state.phase = .failed
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .failed {
                        state.phaseEnteredAt = now
                    }
                case .reviewing:
                    activityHoldByBot.removeValue(forKey: desc.entityId)
                    state.idleCalmSince = nil
                    state.sleepInTransitionPlayed = false
                    state.dutyWaveEndsAt = nil
                    state.phase = .reviewing
                    state.savedReminderBubble = nil
                    if prevStateUrgency != .done {
                        state.phaseEnteredAt = now
                    }
                case .roaming, .duty:
                    activityHoldByBot.removeValue(forKey: desc.entityId)
                    if prevPhase == .working || prevPhase == .reviewing {
                        let dur = transitionDurationSec(for: desc.entityId, key: "transition_work_out")
                        transitionPulseByBot[desc.entityId] = ("transition_work_out", now + dur)
                    }
                    if state.idleCalmSince == nil {
                        state.idleCalmSince = now
                        state.sleepInTransitionPlayed = false
                    }
                    state.phase = .roaming
                    if state.isPinned && state.nextDutyWaveAt == nil {
                        state.nextDutyWaveAt = now + 22.0
                    }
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
            let isTTSPlayingNow = isTTSPlaying(botId: state.botId, now: now)
                || (state.bubble?.isFromTTS == true && (state.bubble?.effectiveExpiresAt ?? 0.0) > now)
            state.speechSuppressedByAsking = (effectiveUrgency == .asking && !isWaitingOnly) && isTTSPlayingNow

            // `agent_say` persona bubble inputs from the winning session summary latch.
            let winnerAgentSayEventId = effectiveWinner?.summaryEventId ?? effectiveWinner?.lastEventId
            let winnerAgentSayHoldsUntilDone = effectiveWinner?.agentSayHoldUntilDone ?? false
            let agentSayText: String? = (effectiveWinner?.bubbleSource == .agentSay)
                ? BubbleLineSanitizer.sanitize(
                    effectiveWinner?.summary,
                    maxLength: BubbleLineSanitizer.agentSayMaxLength
                )
                : nil
            let agentSaySettleDwell = max(config.bubbleDurationSec, Self.agentSayDoneMinDwellSec)

            if effectiveUrgency == .asking {
                let bubbleKind: BubbleKind = isWaitingOnly ? .waiting : .asking
                let defaultWaitText = isWaitingOnly
                    ? (snapshot.language == .zh ? "等待响应中" : "Waiting")
                    : (snapshot.language == .zh ? "等你确认" : "Needs you")
                let text = SessionStore.formatBubbleText(
                    urgency: .asking,
                    basename: safeBasename,
                    badgeCount: effectiveBadgeCount,
                    language: snapshot.language,
                    maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength,
                    summary: effectiveWinner?.summary,
                    state: effectiveWinner?.state,
                    activity: resolvedActivity,
                    seed: effectiveWinner?.lastEventId
                ) ?? defaultWaitText
                if state.bubble?.source == "pet-click" {
                    // User click stays briefly visible; `.asking` / `.waiting` reminder is saved for automatic restoration.
                    state.savedReminderBubble = PetBubble(
                        text: text,
                        kind: bubbleKind,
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
                    let preservedCreated = (state.bubble?.kind == bubbleKind) ? (state.bubble?.createdAt ?? now) : now
                    state.bubble = PetBubble(
                        text: text,
                        kind: bubbleKind,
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
                if var existing = state.bubble, existing.isAgentSay {
                    if existing.isAgentSayPendingDone {
                        let exp = now + agentSaySettleDwell
                        existing.expiresAt = exp
                        existing.hardExpiresAt = exp
                        existing.isAgentSayPendingDone = false
                    }
                    existing.cwdBasename = safeBasename
                    existing.badgeLabel = badgeSpec?.label
                    state.bubble = existing
                } else if state.bubble?.source != "pet-click" && !isTTSPlayingNow {
                    let text = SessionStore.formatBubbleText(
                        urgency: .failed,
                        basename: safeBasename,
                        badgeCount: effectiveBadgeCount,
                        language: snapshot.language,
                        maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength,
                        summary: effectiveWinner?.summary,
                        state: effectiveWinner?.state,
                        activity: resolvedActivity,
                        seed: effectiveWinner?.lastEventId
                    ) ?? (snapshot.language == .zh ? "这边卡住了，看一眼？" : "Hit a snag here")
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
                if var existing = state.bubble, existing.isAgentSay {
                    // Agent finished: NEVER overwrite the persona line with the generic done text.
                    // Start the settle countdown from this `done` arrival (`now`) and keep it stable.
                    if existing.isAgentSayPendingDone {
                        let exp = now + agentSaySettleDwell
                        existing.expiresAt = exp
                        existing.hardExpiresAt = exp
                        existing.isAgentSayPendingDone = false
                        if let id = existing.agentSayEventId, releasedAgentSayByBot[state.botId] == id {
                            releasedAgentSayByBot.removeValue(forKey: state.botId)
                        }
                    }
                    existing.cwdBasename = safeBasename
                    existing.badgeLabel = badgeSpec?.label
                    state.bubble = existing
                } else if let sayText = agentSayText,
                          !isTTSPlayingNow,
                          state.bubble?.kind != .interaction,
                          state.bubble?.isFromTTS != true {
                    // Latch survived a safety release (or bubble was cleared): settle a fresh post-done bubble.
                    let exp = now + agentSaySettleDwell
                    state.bubble = PetBubble(
                        text: sayText,
                        kind: .chat,
                        isFromTTS: false,
                        isAgentSay: true,
                        isAgentSayPendingDone: false,
                        agentSayEventId: winnerAgentSayEventId,
                        source: "agent_say",
                        createdAt: now,
                        expiresAt: exp,
                        hardExpiresAt: exp,
                        alpha: 1.0,
                        cwdBasename: safeBasename,
                        badgeLabel: badgeSpec?.label
                    )
                    if let id = winnerAgentSayEventId, releasedAgentSayByBot[state.botId] == id {
                        releasedAgentSayByBot.removeValue(forKey: state.botId)
                    }
                } else if state.bubble?.source != "pet-click" && !isTTSPlayingNow && state.bubble?.kind != .interaction {
                    let text = SessionStore.formatBubbleText(
                        urgency: .done,
                        basename: safeBasename,
                        badgeCount: effectiveBadgeCount,
                        language: snapshot.language,
                        maxBasenameLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength,
                        summary: effectiveWinner?.summary,
                        state: effectiveWinner?.state,
                        activity: resolvedActivity,
                        seed: effectiveWinner?.lastEventId
                    ) ?? (snapshot.language == .zh ? "这一轮搞定了" : "All wrapped up")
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
                let existingAgentSay = state.bubble?.isAgentSay == true
                    && state.bubble?.agentSayEventId == winnerAgentSayEventId
                    && (agentSayText == nil || state.bubble?.text == agentSayText)
                if let sayText = agentSayText, winnerAgentSayHoldsUntilDone {
                    // Primary persona bubble during the whole working turn: countdown suspended until `done`.
                    if existingAgentSay, var bubble = state.bubble {
                        bubble.isAgentSayPendingDone = true
                        bubble.cwdBasename = safeBasename
                        bubble.badgeLabel = badgeSpec?.label
                        state.bubble = bubble
                    } else if releasedAgentSayByBot[state.botId] != winnerAgentSayEventId {
                        let cap = now + Self.agentSayPendingSafetyCapSec
                        state.bubble = PetBubble(
                            text: sayText,
                            kind: .chat,
                            isFromTTS: false,
                            isAgentSay: true,
                            isAgentSayPendingDone: true,
                            agentSayEventId: winnerAgentSayEventId,
                            source: "agent_say",
                            createdAt: now,
                            expiresAt: nil,
                            hardExpiresAt: cap,
                            alpha: 1.0,
                            cwdBasename: safeBasename,
                            badgeLabel: badgeSpec?.label
                        )
                        state.activeTTSUtterance = nil
                        if let id = winnerAgentSayEventId, releasedAgentSayByBot[state.botId] == id {
                            releasedAgentSayByBot.removeValue(forKey: state.botId)
                        }
                    }
                } else if let sayText = agentSayText, !winnerAgentSayHoldsUntilDone {
                    // Standalone agent_say (no active turn to wait for): fixed default dwell.
                    if !existingAgentSay, releasedAgentSayByBot[state.botId] != winnerAgentSayEventId {
                        let exp = now + Self.agentSayStandaloneDwellSec
                        state.bubble = PetBubble(
                            text: sayText,
                            kind: .chat,
                            isFromTTS: false,
                            isAgentSay: true,
                            isAgentSayPendingDone: false,
                            agentSayEventId: winnerAgentSayEventId,
                            source: "agent_say",
                            createdAt: now,
                            expiresAt: exp,
                            hardExpiresAt: exp,
                            alpha: 1.0,
                            cwdBasename: safeBasename,
                            badgeLabel: badgeSpec?.label
                        )
                    }
                } else if state.bubble?.isAgentSay == true {
                    // Keep a live persona bubble until its own expiry/release; just refresh metadata.
                    if var b = state.bubble {
                        b.cwdBasename = safeBasename
                        b.badgeLabel = badgeSpec?.label
                        state.bubble = b
                    }
                } else {
                    // Calm working posture: clear stale asking/done/failed bubbles while preserving active click/TTS
                    // and receiver interaction reply bubbles during the 2.8s protection window.
                    if let b = state.bubble, b.kind == .asking || b.kind == .waiting || b.kind == .done || b.kind == .failed {
                        state.bubble = nil
                    }
                    if !inInteractionProtection && state.activeInteractionId == nil, state.bubble?.kind == .interaction {
                        state.bubble = nil
                    }
                    if var b = state.bubble {
                        b.cwdBasename = safeBasename
                        b.badgeLabel = badgeSpec?.label
                        state.bubble = b
                    }
                }
            } else {
                // Idle pinned entity: clear stale status bubbles while keeping active click/TTS/interaction bubbles.
                if let b = state.bubble, b.kind == .asking || b.kind == .waiting || b.kind == .done || b.kind == .failed {
                    state.bubble = nil
                }
            }

            // Never force `deltaX: 0.0` (frame-0 reset / idle flicker) while actively moving or with remaining displacement.
            // `tick()` owns locomotion-to-stationary transitions, except immediate drag/asking freezes.
            let remainingDisp: Double = state.isAnchored
                ? abs(state.anchoredTargetX - state.anchoredX)
                : abs(state.targetX - state.x)
            let isActivelyDisplacing = state.isMoving || remainingDisp > StageAnimationPolicy.movementEpsilonPt
            if state.isDragging || Self.isProtectedAskingState(state) {
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            } else if !isActivelyDisplacing {
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            }

            bots[desc.entityId] = state
            if let prevUrgency, prevUrgency.isActive && !effectiveUrgency.isActive {
                recentWorkEndByBot[desc.entityId] = now
            } else if effectiveUrgency.isActive && prevUrgency?.isActive != true && config.interactionEffectsEnabled && !globalSuppressed {
                maybeTriggerInferredCollab(forStartingBot: desc.entityId, now: now)
            }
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

        // Enforce unique-Bot `maxVisiblePets` cap across ALL visible projected bots (active + lingering + leaving)
        // so on-screen windows NEVER exceed `maxVisiblePets` during enter/swap/exit transitions or cause overlap.
        if !globalSuppressed && !forceVisibleForRecall {
            let cap = behaviorPolicy.maxVisiblePets
            let visibleProjectedIds = bots.values
                .filter { $0.isProjectedFromSnapshot && $0.isVisibleOnStage }
                .map(\.botId)
            if visibleProjectedIds.count > cap {
                // First immediately retire any `.leaving` bots so an exiting walk-off never creates an extra window.
                let leavingVisibleIds = visibleProjectedIds
                    .filter { bots[$0]?.phase == .leaving && bots[$0]?.isDragging != true }
                    .sorted()
                var remainingCount = visibleProjectedIds.count
                for leavingId in leavingVisibleIds where remainingCount > cap {
                    clearInteractionsInvolving(botId: leavingId)
                    bots.removeValue(forKey: leavingId)
                    visibleEntityIds.removeAll { $0 == leavingId }
                    remainingCount -= 1
                }

                // If still over cap after retiring leaving bots, select deterministically via unique-Bot priority.
                let stillVisibleIds = bots.values
                    .filter { $0.isProjectedFromSnapshot && $0.isVisibleOnStage }
                    .map(\.botId)
                if stillVisibleIds.count > cap {
                    let candidates: [StageUniqueBotCapResolver.Candidate] = stillVisibleIds.compactMap { id in
                        guard let st = bots[id], st.isVisibleOnStage else { return nil }
                        return StageUniqueBotCapResolver.Candidate(
                            entityId: id,
                            urgency: st.urgency,
                            keepVisibleWhileWorking: behaviorPolicy.effectiveKeepVisibleWhileWorking(for: id),
                            isPinned: st.isPinned,
                            latestOccurredAtMs: Int64((st.admittedAt * 1000.0).rounded())
                        )
                    }
                    let allowed = StageUniqueBotCapResolver.selectVisibleEntityIds(
                        from: candidates,
                        maxVisiblePets: cap
                    )
                    visibleEntityIds = visibleEntityIds.filter { allowed.contains($0) }
                    for id in stillVisibleIds where !allowed.contains(id) {
                        if var st = bots[id], st.isProjectedFromSnapshot, st.isVisibleOnStage {
                            st.isVisibleOnStage = false
                            st.visibilityReason = "max_visible_pets_cap"
                            bots[id] = st
                        }
                    }
                }
            }
        }

        // Summon missing non-hidden bots needed by active snapshot interactions temporarily.
        if !summonedForInteractionIds.isEmpty && config.interactionEffectsEnabled {
            let isDesktopMode = (config.displayMode == .desktop)
            let visibleProjectedSet = Set(visibleEntityIds)
            let explicitlyHiddenInDecision = Set(
                (displayDecision?.entities ?? []).filter { !$0.visible }.map(\.entityId)
            )
            let canSummonPair = (displayDecision == nil) || (displayDecision?.windowDecision.orcaFrontmost == true)
            let resolvedLivePairs: [(from: String, to: String)] = liveSnapshotInteractions.compactMap { ix in
                let f = resolveInteractionEntityId(ix.fromBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds)
                    ?? canonicalInteractionEntityId(ix.fromBot, orcaSplit: snapshot.orcaSplitNamedBots)
                let t = resolveInteractionEntityId(ix.toBot, orcaSplit: snapshot.orcaSplitNamedBots, projectedIds: descriptorIds)
                    ?? canonicalInteractionEntityId(ix.toBot, orcaSplit: snapshot.orcaSplitNamedBots)
                guard let f, let t, f != t else { return nil }
                return (f, t)
            }
            for entityId in summonedForInteractionIds.sorted() {
                let hasVisiblePartner = resolvedLivePairs.contains { pair in
                    (pair.from == entityId && visibleProjectedSet.contains(pair.to))
                        || (pair.to == entityId && visibleProjectedSet.contains(pair.from))
                }
                let hasUnhiddenSummonedPartner = resolvedLivePairs.contains { pair in
                    let partner = (pair.from == entityId) ? pair.to : ((pair.to == entityId) ? pair.from : nil)
                    guard let partner else { return false }
                    return summonedForInteractionIds.contains(partner) && !explicitlyHiddenInDecision.contains(partner)
                }
                let shouldShowSummoned = !globalSuppressed && globalVisible
                    && (isDesktopMode || hasVisiblePartner || (canSummonPair && hasUnhiddenSummonedPartner))
                let summonedReason = shouldShowSummoned
                    ? "interaction"
                    : (globalSuppressed ? globalReason : (!globalVisible ? globalReason : "partner_hidden"))
                if var existing = bots[entityId] {
                    existing.isVisibleOnStage = shouldShowSummoned
                    existing.visibilityReason = summonedReason
                    bots[entityId] = existing
                } else {
                    ensureBotSummonedForInteraction(
                        botId: entityId,
                        origin: .orca,
                        sourceLabel: "orca",
                        now: now
                    )
                    if var summoned = bots[entityId] {
                        summoned.isVisibleOnStage = shouldShowSummoned
                        summoned.visibilityReason = summonedReason
                        bots[entityId] = summoned
                    }
                    enteredEntityIds.append(entityId)
                }
            }
        }

        // Sync snapshot-owned interactions without clobbering asking or local non-snapshot interactions.
        syncSnapshotInteractions(
            liveSnapshotInteractions,
            orcaSplit: snapshot.orcaSplitNamedBots,
            projectedIds: descriptorIds.union(summonedForInteractionIds),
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

    private func canonicalInteractionEntityId(_ raw: String, orcaSplit: Bool) -> String? {
        guard let norm = Self.normalizeEntityId(raw) else { return nil }
        if HarnessIdNormalizer.isHarnessOrAlias(norm) {
            return norm
        }
        if norm.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            return orcaSplit ? norm : HarnessID.orca.rawValue
        }
        return orcaSplit ? "\(HarnessIdNormalizer.orcaEntityPrefix)\(norm)" : HarnessID.orca.rawValue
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
        let staleIds = snapshotInteractionIds.subtracting(incomingIds)
        for key in Array(pendingInteractionsByBot.keys) {
            pendingInteractionsByBot[key]?.removeAll { staleIds.contains($0.id) }
            if pendingInteractionsByBot[key]?.isEmpty == true { pendingInteractionsByBot.removeValue(forKey: key) }
        }
        snapshotInteractionIds = incomingIds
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
            if isInteractionQueued(id: item.id) { continue }

            let interaction = StageInteraction(
                id: item.id,
                fromBot: fromId,
                toBot: toId,
                kind: item.kind,
                summary: item.summary,
                replySummary: item.replySummary,
                startedAt: Double(item.startedAtMs) / 1000.0,
                expiresAt: Double(item.expiresAtMs) / 1000.0,
                source: item.source
            )
            applyInteractionChoreography(
                interaction: interaction,
                language: language,
                now: now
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
        replySummary: String? = nil,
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
        let cleanReplySummary = BubbleLineSanitizer.sanitize(replySummary, maxLength: StageInteraction.maxReplySummaryLength) ?? ""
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
            replySummary: cleanReplySummary,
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
            now: now
        )
    }

    private func isInteractionQueued(id: String) -> Bool {
        for queue in pendingInteractionsByBot.values {
            if queue.contains(where: { $0.id == id }) {
                return true
            }
        }
        return false
    }

    private func pruneQueuedInteractions(now: Double) {
        for key in Array(pendingInteractionsByBot.keys) {
            let filtered = (pendingInteractionsByBot[key] ?? []).filter { now < $0.expiresAt }
            if filtered.isEmpty {
                pendingInteractionsByBot.removeValue(forKey: key)
            } else {
                pendingInteractionsByBot[key] = filtered
            }
        }
    }

    private func enqueuePendingInteraction(_ interaction: StageInteraction, for botId: String, now: Double) {
        var queue = (pendingInteractionsByBot[botId] ?? []).filter { now < $0.expiresAt }
        if queue.contains(where: { $0.id == interaction.id || ($0.fromBot == interaction.fromBot && $0.toBot == interaction.toBot && $0.kind == interaction.kind) }) {
            pendingInteractionsByBot[botId] = queue
            return
        }
        if queue.count >= Self.maxQueuedInteractionsPerBot {
            queue.removeFirst(queue.count - Self.maxQueuedInteractionsPerBot + 1)
        }
        queue.append(interaction)
        pendingInteractionsByBot[botId] = queue
    }

    private func drainQueuedInteractions(now: Double) {
        pruneQueuedInteractions(now: now)
        guard !pendingInteractionsByBot.isEmpty else { return }

        var candidates: [StageInteraction] = []
        var seenIds = Set<String>()
        for queue in pendingInteractionsByBot.values {
            for item in queue where seenIds.insert(item.id).inserted {
                candidates.append(item)
            }
        }
        candidates.sort { $0.startedAt < $1.startedAt }

        for item in candidates {
            let fromBusy = (bots[item.fromBot]?.activeInteractionId != nil)
            let toBusy = (bots[item.toBot]?.activeInteractionId != nil)
            guard !fromBusy && !toBusy else { continue }
            guard bots[item.fromBot] != nil || bots[item.toBot] != nil else { continue }

            for key in Array(pendingInteractionsByBot.keys) {
                let remaining = (pendingInteractionsByBot[key] ?? []).filter { $0.id != item.id }
                if remaining.isEmpty {
                    pendingInteractionsByBot.removeValue(forKey: key)
                } else {
                    pendingInteractionsByBot[key] = remaining
                }
            }

            let duration = min(max(item.expiresAt - item.startedAt, 3.0), 15.0)
            let rebased = StageInteraction(
                id: item.id,
                fromBot: item.fromBot,
                toBot: item.toBot,
                kind: item.kind,
                summary: item.summary,
                replySummary: item.replySummary,
                startedAt: now,
                expiresAt: now + duration,
                source: item.source
            )
            applyInteractionChoreography(
                interaction: snapshotInteractionIds.contains(item.id) ? item : rebased,
                language: config.language,
                now: now
            )
        }
    }

    @discardableResult
    private func applyInteractionChoreography(
        interaction: StageInteraction,
        language: StageLanguage,
        now: Double
    ) -> StageInteraction {
        let fromId = interaction.fromBot
        let toId = interaction.toBot
        let ixId = interaction.id
        let kind = interaction.kind
        let dur = max(0.0, interaction.expiresAt - now)

        // A timing guess must never hold a participant needed by a real event.
        if interaction.source != "inferred" {
            for botId in [fromId, toId] {
                guard let id = bots[botId]?.activeInteractionId,
                      let guess = activeInteractionsById[id]?.interaction, guess.source == "inferred" else { continue }
                activeInteractionsById.removeValue(forKey: id)
                clearInteractionFields(ixId: id, ix: guess)
            }
        }

        // Single-pet exclusive interaction lock: queue concurrent interactions cleanly instead of clobbering.
        let fromBusy = bots[fromId]?.activeInteractionId.map { $0 != ixId } ?? false
        let toBusy = bots[toId]?.activeInteractionId.map { $0 != ixId } ?? false
        if fromBusy || toBusy {
            if fromBusy {
                enqueuePendingInteraction(interaction, for: fromId, now: now)
            }
            if toBusy {
                enqueuePendingInteraction(interaction, for: toId, now: now)
            }
            return interaction
        }

        // Register interaction record before syncing animations so `syncStationaryOrMovingAnimation`
        // immediately resolves `activeInteractionKind` (`handoff`, `dispatch`, `worker_done`, etc.).
        var replyDueAt: Double? = nil
        if kind != .collab && dur > 0.0,
           let toState = bots[toId],
           !Self.isProtectedAskingState(toState),
           !interaction.replySummary.isEmpty,
           !scheduledReplyInteractionIds.contains(ixId) {
            scheduledReplyInteractionIds.insert(ixId)
            replyDueAt = now + (dur * Self.interactionReplyProgressThreshold)
        }
        activeInteractionsById[ixId] = ActiveInteractionRecord(
            interaction: interaction,
            replyDueAt: replyDueAt,
            replyDelivered: (kind == .collab) || (replyDueAt == nil)
        )

        let senderCue = StageInteractionChoreographyCue.resolve(kind: kind, role: .sender, progress: 0.0)
        let receiverCue = StageInteractionChoreographyCue.resolve(kind: kind, role: .receiver, progress: 0.0)

        // Bring pair within comfortable viewing distance via smooth walking (no teleport).
        // Anchored bots only nudge temporarily within their own `roamRadius` without mutating persisted `anchorX`.
        if var fromState = bots[fromId], var toState = bots[toId] {
            let fromProtected = Self.isProtectedAskingState(fromState)
            let toProtected = Self.isProtectedAskingState(toState)
            let orcaMinX = Double(orcaAppKitFrame?.minX ?? 0.0)
            let fromGlobalNow = fromState.isAnchored ? fromState.anchoredX : (orcaMinX + fromState.targetX)
            let toGlobalNow = toState.isAnchored ? toState.anchoredX : (orcaMinX + toState.targetX)
            let fromIsLeft = (fromGlobalNow < toGlobalNow) || (fromGlobalNow == toGlobalNow && fromId < toId)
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
            } else {
                let targetSep = max(spriteWidth * 1.35, 130.0)
                let anchoredRange: (PetPlacement) -> (lo: Double, hi: Double) = { placement in
                    let boundingRect: CGRect = (placement.isRelativeToOrca == true ? self.orcaAppKitFrame : nil)
                        ?? PetGeometry.bestScreenFrame(for: CGPoint(x: placement.anchorX, y: placement.anchorY), frames: self.screenFrames)
                    return PetGeometry.anchoredHorizontalRange(
                        anchorX: placement.anchorX,
                        roamRadius: placement.roamRadius,
                        spriteWidth: self.spriteWidth,
                        visibleFrame: boundingRect
                    )
                }

                let fromMovable = fromState.placement != nil && !fromState.isDragging && !fromProtected
                let toMovable = toState.placement != nil && !toState.isDragging && !toProtected

                if fromState.isAnchored && toState.isAnchored && fromMovable && toMovable,
                   let fromPlacement = fromState.placement,
                   let toPlacement = toState.placement {
                    let leftNow = fromIsLeft ? fromGlobalNow : toGlobalNow
                    let rightNow = fromIsLeft ? toGlobalNow : fromGlobalNow
                    let leftRange = anchoredRange(fromIsLeft ? fromPlacement : toPlacement)
                    let rightRange = anchoredRange(fromIsLeft ? toPlacement : fromPlacement)
                    let mid = (leftNow + rightNow) * 0.5
                    var leftTarget = min(max(mid - targetSep * 0.5, leftRange.lo), leftRange.hi)
                    var rightTarget = min(max(mid + targetSep * 0.5, rightRange.lo), rightRange.hi)

                    if rightTarget - leftTarget < targetSep {
                        let deficit = targetSep - (rightTarget - leftTarget)
                        let rightRoom = max(0.0, rightRange.hi - rightTarget)
                        let shiftR = min(deficit, rightRoom)
                        rightTarget += shiftR
                        let rem = deficit - shiftR
                        if rem > 0.0 {
                            let leftRoom = max(0.0, leftTarget - leftRange.lo)
                            leftTarget -= min(rem, leftRoom)
                        }
                    }

                    let minAllowedSep = min(targetSep, max(0.0, rightNow - leftNow))
                    if rightTarget - leftTarget < minAllowedSep {
                        leftTarget = leftNow
                        rightTarget = rightNow
                    }

                    if fromIsLeft {
                        fromState.anchoredTargetX = leftTarget
                        toState.anchoredTargetX = rightTarget
                    } else {
                        toState.anchoredTargetX = leftTarget
                        fromState.anchoredTargetX = rightTarget
                    }
                } else {
                    if let fromPlacement = fromState.placement, fromMovable {
                        let range = anchoredRange(fromPlacement)
                        let minAllowedSep = min(targetSep, max(0.0, abs(toGlobalNow - fromGlobalNow)))
                        if fromIsLeft {
                            let upper = min(range.hi, toGlobalNow - minAllowedSep)
                            if upper >= range.lo {
                                fromState.anchoredTargetX = min(max(toGlobalNow - targetSep, range.lo), upper)
                            } else {
                                fromState.anchoredTargetX = fromGlobalNow
                            }
                        } else {
                            let lower = max(range.lo, toGlobalNow + minAllowedSep)
                            if lower <= range.hi {
                                fromState.anchoredTargetX = min(max(toGlobalNow + targetSep, lower), range.hi)
                            } else {
                                fromState.anchoredTargetX = fromGlobalNow
                            }
                        }
                    }
                    if let toPlacement = toState.placement, toMovable {
                        let range = anchoredRange(toPlacement)
                        let minAllowedSep = min(targetSep, max(0.0, abs(fromGlobalNow - toGlobalNow)))
                        if !fromIsLeft {
                            let upper = min(range.hi, fromGlobalNow - minAllowedSep)
                            if upper >= range.lo {
                                toState.anchoredTargetX = min(max(fromGlobalNow - targetSep, range.lo), upper)
                            } else {
                                toState.anchoredTargetX = toGlobalNow
                            }
                        } else {
                            let lower = max(range.lo, fromGlobalNow + minAllowedSep)
                            if lower <= range.hi {
                                toState.anchoredTargetX = min(max(fromGlobalNow + targetSep, lower), range.hi)
                            } else {
                                toState.anchoredTargetX = toGlobalNow
                            }
                        }
                    }
                }
            }

            if !fromProtected {
                fromState.facingOverride = fromIsLeft
            }
            if !toProtected {
                toState.facingOverride = !fromIsLeft
            }
            fromState.activeInteractionId = ixId
            fromState.interactionRole = .sender
            fromState.interactionCue = senderCue
            fromState.idleCalmSince = nil
            fromState.sleepInTransitionPlayed = false
            fromState.dutyWaveEndsAt = nil
            transitionPulseByBot.removeValue(forKey: fromId)
            activityHoldByBot.removeValue(forKey: fromId)
            toState.activeInteractionId = ixId
            toState.interactionRole = .receiver
            toState.interactionCue = receiverCue
            toState.idleCalmSince = nil
            toState.sleepInTransitionPlayed = false
            toState.dutyWaveEndsAt = nil
            transitionPulseByBot.removeValue(forKey: toId)
            toState.interactionProtectionUntil = max(toState.interactionProtectionUntil ?? 0.0, interaction.expiresAt)
            activityHoldByBot.removeValue(forKey: toId)
            if fromState.peekEdge != .none {
                fromState.peekRevealed = true
                fromState.peekAutoHideAfterAt = nil
            }
            if toState.peekEdge != .none {
                toState.peekRevealed = true
                toState.peekAutoHideAfterAt = nil
            }
            if !fromState.isMoving {
                syncStationaryOrMovingAnimation(&fromState, deltaX: 0.0, now: now)
            }
            if !toState.isMoving {
                syncStationaryOrMovingAnimation(&toState, deltaX: 0.0, now: now)
            }
            bots[fromId] = fromState
            bots[toId] = toState
        } else if var fromState = bots[fromId] {
            fromState.activeInteractionId = ixId
            fromState.interactionRole = .sender
            fromState.interactionCue = senderCue
            fromState.idleCalmSince = nil
            fromState.sleepInTransitionPlayed = false
            fromState.dutyWaveEndsAt = nil
            transitionPulseByBot.removeValue(forKey: fromId)
            activityHoldByBot.removeValue(forKey: fromId)
            if fromState.peekEdge != .none { fromState.peekRevealed = true }
            if !fromState.isMoving {
                syncStationaryOrMovingAnimation(&fromState, deltaX: 0.0, now: now)
            }
            bots[fromId] = fromState
        } else if var toState = bots[toId] {
            toState.activeInteractionId = ixId
            toState.interactionRole = .receiver
            toState.interactionCue = receiverCue
            toState.idleCalmSince = nil
            toState.sleepInTransitionPlayed = false
            toState.dutyWaveEndsAt = nil
            transitionPulseByBot.removeValue(forKey: toId)
            toState.interactionProtectionUntil = max(toState.interactionProtectionUntil ?? 0.0, interaction.expiresAt)
            activityHoldByBot.removeValue(forKey: toId)
            if toState.peekEdge != .none { toState.peekRevealed = true }
            if !toState.isMoving {
                syncStationaryOrMovingAnimation(&toState, deltaX: 0.0, now: now)
            }
            bots[toId] = toState
        }

        // Real interactions show concise from-bubble immediately and schedule only supplied reply text at p ≈ 0.66,
        // never overwriting asking, waiting reminder, or unexpired TTS bubbles.
        if kind != .collab && dur > 0.0 {
            if var fromState = bots[fromId], canShowInteractionBubble(on: fromState, now: now) {
                let text = interaction.summary.isEmpty ? kind.naturalFromLabel(language: language, seed: interaction.id) : interaction.summary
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
        }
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
        guard pendingInteractionsByBot.isEmpty else { return }
        guard (now - lastGlobalCollabAt) >= Self.collabGlobalCooldownSec else { return }
        guard bots[botB]?.activeInteractionId == nil else { return }

        let candidates = recentWorkEndByBot
            .filter { (otherId, endAt) in
                otherId != botB
                    && (now - endAt) >= 0.0
                    && (now - endAt) <= Self.collabPairWindowSec
                    && bots[otherId]?.isVisibleOnStage == true
                    && bots[otherId]?.activeInteractionId == nil
                    && !(bots[otherId].map { Self.isProtectedAskingState($0) } ?? false)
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
        pendingInteractionsByBot.removeAll()
        scheduledReplyInteractionIds.removeAll()
        snapshotInteractionIds.removeAll()
    }

    private func clearInteractionFields(ixId: String, ix: StageInteraction) {
        scheduledReplyInteractionIds.remove(ixId)
        for botId in [ix.fromBot, ix.toBot] {
            guard var state = bots[botId], state.activeInteractionId == ixId else { continue }
            state.activeInteractionId = nil
            state.interactionRole = nil
            state.interactionCue = nil
            state.facingOverride = nil
            if let placement = state.placement, state.phase != .roaming && state.phase != .duty {
                state.anchoredTargetX = Self.isProtectedAskingState(state)
                    ? state.anchoredX
                    : placement.anchorX
            }
            bots[botId] = state
        }
    }

    private func tickInteractions(now: Double) {
        pruneQueuedInteractions(now: now)
        var expiredIds: [String] = []
        for ixId in Array(activeInteractionsById.keys) {
            guard var record = activeInteractionsById[ixId] else { continue }
            let ix = record.interaction
            if now >= ix.expiresAt {
                expiredIds.append(ixId)
                continue
            }
            let totalDur = max(0.001, ix.expiresAt - ix.startedAt)
            let progress = min(max((now - ix.startedAt) / totalDur, 0.0), 1.0)
            if var fromState = bots[ix.fromBot], fromState.activeInteractionId == ixId {
                fromState.interactionRole = .sender
                fromState.interactionCue = StageInteractionChoreographyCue.resolve(kind: ix.kind, role: .sender, progress: progress)
                if !fromState.isMoving {
                    syncStationaryOrMovingAnimation(&fromState, deltaX: 0.0, now: now)
                }
                bots[ix.fromBot] = fromState
            }
            if var toState = bots[ix.toBot], toState.activeInteractionId == ixId {
                toState.interactionRole = .receiver
                toState.interactionCue = StageInteractionChoreographyCue.resolve(kind: ix.kind, role: .receiver, progress: progress)
                if !toState.isMoving {
                    syncStationaryOrMovingAnimation(&toState, deltaX: 0.0, now: now)
                }
                bots[ix.toBot] = toState
            }
            let replyReady = (progress >= Self.interactionReplyProgressThreshold)
                || (record.replyDueAt.map { now >= $0 } ?? false)
            if !record.replyDelivered, replyReady {
                record.replyDelivered = true
                activeInteractionsById[ixId] = record
                if ix.kind != .collab, var toState = bots[ix.toBot] {
                    let protectionEnd = now + Self.interactionReceiverProtectionSec
                    toState.interactionProtectionUntil = max(toState.interactionProtectionUntil ?? 0.0, protectionEnd)
                    if canShowInteractionBubble(on: toState, now: now) {
                        let replyText = ix.replySummary
                        if !replyText.isEmpty {
                            let exp = max(ix.expiresAt, protectionEnd)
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
                        }
                    }
                    bots[ix.toBot] = toState
                }
            }
        }
        for ixId in expiredIds {
            if let removed = activeInteractionsById.removeValue(forKey: ixId) {
                clearInteractionFields(ixId: ixId, ix: removed.interaction)
            }
        }
        if !expiredIds.isEmpty || activeInteractionsById.isEmpty {
            drainQueuedInteractions(now: now)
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
        state.interactionProtectionUntil = nil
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
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: botId),
           !HarnessIdNormalizer.isHarnessOrAlias(slug) {
            placements.removeValue(forKey: slug)
        }
        let runtimePlacement = resolvedClampedPlacement(from: rawPlacement)

        state.isDragging = false
        state.dragStartedAt = nil
        state.lastDropAt = now
        state.placement = runtimePlacement
        state.anchoredX = runtimePlacement.anchorX
        state.anchoredTargetX = runtimePlacement.anchorX
        state.anchoredY = runtimePlacement.anchorY
        state.nextStrollAt = now + max(6.0, activeStrollPauseSec(for: botId))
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
            var history = (recentClickSpeechByBot[botId] ?? []).filter { now - $0.clickedAt < Self.recentClickEchoWindowSec }
            history.append((phrase: phrase, clickedAt: now))
            if history.count > Self.maxRecentClickEntriesPerBot {
                history.removeFirst(history.count - Self.maxRecentClickEntriesPerBot)
            }
            recentClickSpeechByBot[botId] = history
        }

        if allowVisual {
            if !config.animationActivity.isStaticOff {
                let hopDur = clickHopDuration(for: botId)
                let waveDur = clickWaveDuration(for: botId)
                state.effectiveClickHopDurationSec = hopDur
                state.clickReactionStartedAt = now
                state.clickReactionEndsAt = now + hopDur + waveDur
                state.interactionProtectionUntil = nil
                setAnimation(&state, .jumping)
            }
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
        activityHoldByBot.removeAll()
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

        let expiredLingerIds = lingerTracker.pruneExpired(now: now)
        for botId in expiredLingerIds {
            guard let bot = bots[botId],
                  !bot.isDragging,
                  !bot.isPinned,
                  bot.urgency != .working,
                  bot.urgency != .asking,
                  bot.phase != .leaving else {
                continue
            }
            if !isUserInteractingWithBot(bot, now: now) {
                beginLeaving(for: botId, now: now)
            } else {
                var deferred = bot
                deferred.pendingLeaveAfterInteraction = true
                bots[botId] = deferred
            }
        }

        ttsMatcher.prune(now: now)
        recentClickSpeechByBot = recentClickSpeechByBot.compactMapValues { entries in
            let kept = entries.filter { now - $0.clickedAt < Self.recentClickEchoWindowSec }
            return kept.isEmpty ? nil : kept
        }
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

            // 2.5. Animation Activity = Off (Static): freeze completely in place without roaming,
            // hopping, click-reaction jumps, or frame stepping while preserving bubbles & phase lifecycle.
            if config.animationActivity.isStaticOff {
                state.clickReactionStartedAt = nil
                state.clickReactionEndsAt = nil
                state.dutyWaveEndsAt = nil
                state.isMoving = false
                state.lastDisplacementPt = 0.0
                state.locomotionGait = .stationary
                state.targetX = state.x
                state.anchoredTargetX = state.anchoredX

                if state.pendingLeaveAfterInteraction && !isUserInteractingWithBot(state, now: now) {
                    if state.isProjectedFromSnapshot && state.urgency == .idle && !state.isPinned {
                        toRemove.append(botId)
                        continue
                    }
                    state.pendingLeaveAfterInteraction = false
                }

                switch state.phase {
                case .entering(let next):
                    if !state.isAnchored {
                        state.x = state.targetX
                    }
                    applySteadyPhase(&state, next: next, now: now)
                case .leaving:
                    state.bubble = nil
                    toRemove.append(botId)
                    continue
                case .failed:
                    if !state.isProjectedFromSnapshot {
                        let failedDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= Self.failedHoldSec))
                        if failedDone {
                            finishTransientPhase(&state, now: now)
                        }
                    }
                case .reviewing:
                    if !state.isProjectedFromSnapshot && state.activeInteractionId == nil {
                        let lingerHold = behaviorPolicy.effectiveLingerSeconds(for: botId)
                        let minHold = (state.activity == .proud)
                            ? max(config.bubbleDurationSec, Self.proudHoldSec)
                            : (state.isResident ? config.bubbleDurationSec : min(config.bubbleDurationSec, max(lingerHold, 1.0)))
                        let reviewDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= minHold))
                        if reviewDone {
                            finishTransientPhase(&state, now: now)
                        }
                    }
                default:
                    break
                }

                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                state.frameIndex = 0
                state.frameElapsed = 0.0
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
                    setAnimation(&state, elapsed < state.effectiveClickHopDurationSec ? .jumping : .waving)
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
                    let remaining = abs(dx)
                    if remaining <= Self.arrivalEpsilonPt {
                        state.x = state.targetX
                        state.locomotionGait = .stationary
                        applySteadyPhase(&state, next: next, now: now)
                    } else if safeDt > 0.0 {
                        let gait = resolveLocomotionGait(
                            for: &state,
                            remainingDistance: remaining,
                            allowRun: true,
                            now: now
                        )
                        let speed: Double = {
                            if gait == .walking {
                                let t = min(max(remaining / Self.runToWalkDistancePt, 0.0), 1.0)
                                return Self.walkSpeedPtPerSec + (Self.enterSpeedPtPerSec - Self.walkSpeedPtPerSec) * t
                            }
                            return Self.enterSpeedPtPerSec
                        }()
                        let step = speed * safeDt
                        let moved: Double
                        if remaining <= step {
                            state.x = state.targetX
                            moved = dx
                        } else {
                            moved = (dx > 0.0 ? step : -step)
                            state.x += moved
                        }
                        if !inClickReaction {
                            let animDelta = abs(moved) > StageAnimationPolicy.movementEpsilonPt ? moved : (dx > 0.0 ? 1.0 : -1.0)
                            syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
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
                if state.activeInteractionId == nil && !state.isDragging && !Self.isProtectedAskingState(state) {
                    tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: true, activeWorkRhythm: true)
                } else {
                    let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt, now: now)
                    if !inClickReaction {
                        let rem = state.isAnchored ? abs(state.anchoredTargetX - state.anchoredX) : abs(state.targetX - state.x)
                        let animDelta: Double = {
                            if abs(moved) > StageAnimationPolicy.movementEpsilonPt { return moved }
                            if safeDt > 0.0 && rem > Self.arrivalEpsilonPt && (state.activeInteractionId != nil) {
                                let d = state.isAnchored ? (state.anchoredTargetX - state.anchoredX) : (state.targetX - state.x)
                                return d > 0.0 ? 1.0 : -1.0
                            }
                            return 0.0
                        }()
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    } else if abs(moved) > StageAnimationPolicy.movementEpsilonPt || (safeDt > 0.0 && state.locomotionGait != .stationary) {
                        state.isMoving = true
                        state.lastDisplacementPt = abs(moved)
                    }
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
                if state.activeInteractionId == nil && !state.isDragging && !Self.isProtectedAskingState(state) {
                    tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: true, activeWorkRhythm: true)
                } else {
                    let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt, now: now)
                    if !inClickReaction {
                        let rem = state.isAnchored ? abs(state.anchoredTargetX - state.anchoredX) : abs(state.targetX - state.x)
                        let animDelta: Double = {
                            if abs(moved) > StageAnimationPolicy.movementEpsilonPt { return moved }
                            if safeDt > 0.0 && rem > Self.arrivalEpsilonPt && (state.activeInteractionId != nil) {
                                let d = state.isAnchored ? (state.anchoredTargetX - state.anchoredX) : (state.targetX - state.x)
                                return d > 0.0 ? 1.0 : -1.0
                            }
                            return 0.0
                        }()
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    } else if abs(moved) > StageAnimationPolicy.movementEpsilonPt || (safeDt > 0.0 && state.locomotionGait != .stationary) {
                        state.isMoving = true
                        state.lastDisplacementPt = abs(moved)
                    }
                }

            case .failed:
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt, now: now)
                if !inClickReaction {
                    let rem = state.isAnchored ? abs(state.anchoredTargetX - state.anchoredX) : abs(state.targetX - state.x)
                    let animDelta: Double = {
                        if abs(moved) > StageAnimationPolicy.movementEpsilonPt { return moved }
                        if safeDt > 0.0 && rem > Self.arrivalEpsilonPt && !Self.isProtectedAskingState(state) {
                            let d = state.isAnchored ? (state.anchoredTargetX - state.anchoredX) : (state.targetX - state.x)
                            return d > 0.0 ? 1.0 : -1.0
                        }
                        return 0.0
                    }()
                    syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                }
                if !state.isProjectedFromSnapshot {
                    let failedDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= Self.failedHoldSec))
                    if failedDone {
                        finishTransientPhase(&state, now: now)
                    }
                }

            case .reviewing:
                let moved = stepSteadyHorizontalDisplacement(&state, speedPtPerSec: Self.collabMoveSpeedPtPerSec, dt: safeDt, now: now)
                if !inClickReaction {
                    let rem = state.isAnchored ? abs(state.anchoredTargetX - state.anchoredX) : abs(state.targetX - state.x)
                    let animDelta: Double = {
                        if abs(moved) > StageAnimationPolicy.movementEpsilonPt { return moved }
                        if safeDt > 0.0 && rem > Self.arrivalEpsilonPt && !Self.isProtectedAskingState(state) {
                            let d = state.isAnchored ? (state.anchoredTargetX - state.anchoredX) : (state.targetX - state.x)
                            return d > 0.0 ? 1.0 : -1.0
                        }
                        return 0.0
                    }()
                    syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                }
                if !state.isProjectedFromSnapshot && state.activeInteractionId == nil {
                    let lingerHold = behaviorPolicy.effectiveLingerSeconds(for: botId)
                    let minHold = (state.activity == .proud)
                        ? max(config.bubbleDurationSec, Self.proudHoldSec)
                        : (state.isResident ? config.bubbleDurationSec : min(config.bubbleDurationSec, max(lingerHold, 1.0)))
                    let reviewDone = bubbleExpired || (state.bubble == nil && (now - state.phaseEnteredAt >= minHold))
                    if reviewDone {
                        finishTransientPhase(&state, now: now)
                    }
                }

            case .leaving:
                state.bubble = nil
                if state.isAnchored {
                    let dx = state.anchoredTargetX - state.anchoredX
                    let remaining = abs(dx)
                    if remaining <= Self.arrivalEpsilonPt {
                        toRemove.append(botId)
                        continue
                    } else if safeDt > 0.0 {
                        let gait = resolveLocomotionGait(
                            for: &state,
                            remainingDistance: remaining,
                            allowRun: true,
                            now: now
                        )
                        let speed: Double = {
                            if gait == .walking {
                                let t = min(max(remaining / Self.runToWalkDistancePt, 0.0), 1.0)
                                return Self.walkSpeedPtPerSec + (Self.leaveSpeedPtPerSec - Self.walkSpeedPtPerSec) * t
                            }
                            return Self.leaveSpeedPtPerSec
                        }()
                        let step = speed * safeDt
                        if remaining <= step {
                            toRemove.append(botId)
                            continue
                        }
                        let moved = (dx > 0.0 ? step : -step)
                        state.anchoredX += moved
                        let animDelta = abs(moved) > StageAnimationPolicy.movementEpsilonPt ? moved : (dx > 0.0 ? 1.0 : -1.0)
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    } else {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    }
                } else {
                    let dx = state.targetX - state.x
                    let remaining = abs(dx)
                    if remaining <= Self.arrivalEpsilonPt {
                        toRemove.append(botId)
                        continue
                    } else if safeDt > 0.0 {
                        let gait = resolveLocomotionGait(
                            for: &state,
                            remainingDistance: remaining,
                            allowRun: true,
                            now: now
                        )
                        let speed: Double = {
                            if gait == .walking {
                                let t = min(max(remaining / Self.runToWalkDistancePt, 0.0), 1.0)
                                return Self.walkSpeedPtPerSec + (Self.leaveSpeedPtPerSec - Self.walkSpeedPtPerSec) * t
                            }
                            return Self.leaveSpeedPtPerSec
                        }()
                        let step = speed * safeDt
                        if remaining <= step {
                            toRemove.append(botId)
                            continue
                        }
                        let moved = (dx > 0.0 ? step : -step)
                        state.x += moved
                        let animDelta = abs(moved) > StageAnimationPolicy.movementEpsilonPt ? moved : (dx > 0.0 ? 1.0 : -1.0)
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    } else {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    }
                }

            case .duty:
                if state.idleCalmSince == nil {
                    state.idleCalmSince = now
                    state.sleepInTransitionPlayed = false
                }
                let idleDur = state.idleCalmSince.map { max(0.0, now - $0) } ?? 0.0
                let isDozingOrSleeping = idleDur >= Self.dozeAfterIdleSec
                if isDozingOrSleeping
                    && !state.sleepInTransitionPlayed
                    && transitionPulseByBot[botId] == nil
                    && state.activeInteractionId == nil
                    && !inClickReaction
                    && !state.isMoving {
                    state.sleepInTransitionPlayed = true
                    let dur = transitionDurationSec(for: botId, key: "transition_sleep_in")
                    transitionPulseByBot[botId] = ("transition_sleep_in", now + dur)
                }
                if isDozingOrSleeping {
                    state.dutyWaveEndsAt = nil
                }
                tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: state.isAnchored && !isDozingOrSleeping)

            case .roaming:
                if state.idleCalmSince == nil {
                    state.idleCalmSince = now
                    state.sleepInTransitionPlayed = false
                }
                let idleDur = state.idleCalmSince.map { max(0.0, now - $0) } ?? 0.0
                let isDozingOrSleeping = idleDur >= Self.dozeAfterIdleSec
                if isDozingOrSleeping
                    && !state.sleepInTransitionPlayed
                    && transitionPulseByBot[botId] == nil
                    && state.activeInteractionId == nil
                    && !inClickReaction
                    && !state.isMoving {
                    state.sleepInTransitionPlayed = true
                    let dur = transitionDurationSec(for: botId, key: "transition_sleep_in")
                    transitionPulseByBot[botId] = ("transition_sleep_in", now + dur)
                }
                if isDozingOrSleeping {
                    state.dutyWaveEndsAt = nil
                }
                tickGentleStrollOrWave(&state, dt: safeDt, now: now, inClickReaction: inClickReaction, allowStroll: !isDozingOrSleeping)
            }

            advanceAnimationFrame(&state, dt: safeDt)
            bots[botId] = state
        }

        for botId in toRemove {
            clearInteractionsInvolving(botId: botId)
            pendingInteractionsByBot.removeValue(forKey: botId)
            displayedActivityByBot.removeValue(forKey: botId)
            activityHoldByBot.removeValue(forKey: botId)
            transitionPulseByBot.removeValue(forKey: botId)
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

        // Re-anchor live TTS bubbles created during synthesizing to the audio-start deadline once
        // playback begins, so the old first-seen cap never truncates playback or the post-play hold.
        refreshAnchoredTTSHardExpiry(
            &bubble,
            phaseCapBase: state.phase == .reviewing ? state.phaseEnteredAt : nil
        )

        // Pause bubble countdown while hovering (still strictly bounded by immutable hardExpiresAt)
        if state.isHovered && dt > 0.0, let curExp = bubble.expiresAt {
            bubble.expiresAt = min(bubble.hardExpiresAt, curExp + dt)
        }

        // Only apply `ttsPostPlayHoldSec` wind-down to bubbles that actually streamed live TTS audio;
        // fixed-duration bubbles (`playing: false`, demo, `/bubble`) keep their full configured `expiresAt`.
        if bubble.isFromTTS && bubble.wasStreamingTTS {
            let stillPlaying = isTTSPlaying(botId: state.botId, now: now)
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
            if bubble.isAgentSay {
                releasedAgentSayByBot[state.botId] = bubble.agentSayEventId ?? bubble.text
            }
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
        allowStroll: Bool,
        activeWorkRhythm: Bool = false
    ) {
        let pauseFor: (String) -> Double = { botId in
            activeWorkRhythm ? self.activeStrollPauseSec(for: botId) : self.nextStrollPauseSec(for: botId)
        }
        let pauseMult = config.animationActivity.isStaticOff ? 1.0 : config.animationActivity.strollPauseMultiplier
        let maxPauseCap = (activeWorkRhythm ? 16.0 : 50.0) * pauseMult
        if allowStroll && !config.animationActivity.isStaticOff {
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
                let inDropBuffer = state.lastDropAt.map { (now - $0) < 6.0 } ?? false
                if state.nextStrollAt - now > maxPauseCap && !inDropBuffer {
                    state.nextStrollAt = now + pauseFor(state.botId)
                }
                if abs(dx) > Self.arrivalEpsilonPt && !inClickReaction {
                    if dt <= 0.0 {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else {
                        _ = resolveLocomotionGait(for: &state, remainingDistance: abs(dx), allowRun: false, now: now)
                        let moved: Double
                        if abs(dx) <= step {
                            state.anchoredX = state.anchoredTargetX
                            state.nextStrollAt = now + pauseFor(state.botId)
                            moved = dx
                        } else {
                            moved = (dx > 0 ? step : -step)
                            state.anchoredX += moved
                        }
                        let animDelta = abs(moved) > StageAnimationPolicy.movementEpsilonPt ? moved : (dx > 0.0 ? 1.0 : -1.0)
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    }
                    return
                } else if abs(dx) <= Self.arrivalEpsilonPt && state.locomotionGait != .stationary {
                    state.anchoredX = state.anchoredTargetX
                    state.locomotionGait = .stationary
                    state.locomotionStateEnteredAt = now
                }
                if now >= state.nextStrollAt && !inClickReaction && (range.hi - range.lo) >= 16.0 {
                    state.anchoredTargetX = pickStrollTarget(
                        for: state,
                        current: state.anchoredX,
                        lo: range.lo,
                        hi: range.hi
                    )
                    state.nextStrollAt = now + pauseFor(state.botId)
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
                let inDropBuffer = state.lastDropAt.map { (now - $0) < 6.0 } ?? false
                if state.nextStrollAt - now > maxPauseCap && !inDropBuffer {
                    state.nextStrollAt = now + pauseFor(state.botId)
                }
                if abs(dx) > Self.arrivalEpsilonPt && !inClickReaction {
                    if dt <= 0.0 {
                        syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    } else {
                        _ = resolveLocomotionGait(for: &state, remainingDistance: abs(dx), allowRun: false, now: now)
                        let moved: Double
                        if abs(dx) <= step {
                            state.x = state.targetX
                            state.nextStrollAt = now + pauseFor(state.botId)
                            moved = dx
                        } else {
                            moved = (dx > 0 ? step : -step)
                            state.x += moved
                        }
                        let animDelta = abs(moved) > StageAnimationPolicy.movementEpsilonPt ? moved : (dx > 0.0 ? 1.0 : -1.0)
                        syncStationaryOrMovingAnimation(&state, deltaX: animDelta, now: now, actualDisplacementPt: abs(moved))
                    }
                    return
                } else if abs(dx) <= Self.arrivalEpsilonPt && state.locomotionGait != .stationary {
                    state.x = state.targetX
                    state.locomotionGait = .stationary
                    state.locomotionStateEnteredAt = now
                }
                if now >= state.nextStrollAt && !inClickReaction && (localHi - localLo) >= 16.0 {
                    state.targetX = pickStrollTarget(
                        for: state,
                        current: state.x,
                        lo: localLo,
                        hi: localHi
                    )
                    state.nextStrollAt = now + pauseFor(state.botId)
                    syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
                    return
                }
            }
        }

        if inClickReaction { return }

        let idleDur = state.idleCalmSince.map { max(0.0, now - $0) } ?? 0.0
        let isAwakeResident = (idleDur < Self.dozeAfterIdleSec)
            && (state.phase == .duty || (state.phase == .roaming && (state.isResident || state.isPinned)))
        if !isAwakeResident {
            state.dutyWaveEndsAt = nil
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            return
        }

        if let waveEnd = state.dutyWaveEndsAt {
            if now >= waveEnd {
                state.dutyWaveEndsAt = nil
                let wavePause = 28.0 * (config.animationActivity.isStaticOff ? 1.0 : config.animationActivity.strollPauseMultiplier)
                state.nextDutyWaveAt = now + wavePause
                syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            } else {
                setAnimation(&state, .waving)
                state.preferredExtendedKey = nil
            }
        } else {
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)
            if let nextWave = state.nextDutyWaveAt, now >= nextWave {
                let waveDur = clickWaveDuration(for: state.botId)
                state.dutyWaveEndsAt = now + waveDur
                setAnimation(&state, .waving)
                state.preferredExtendedKey = nil
            }
        }
    }

    /// Picks a calm stroll destination within `[lo, hi]` without bot-to-bot avoidance.
    private func pickStrollTarget(
        for state: StageBotState,
        current: Double,
        lo: Double,
        hi: Double
    ) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(state.botId)|stroll|\(strollCounter)")
        let frac = Double(hash % 1000) / 999.0
        var candidate = (lo + (hi - lo) * frac).rounded()
        if abs(candidate - current) < 10.0 {
            let mid = (lo + hi) * 0.5
            candidate = (current <= mid ? hi : lo).rounded()
        }
        return min(max(candidate, lo), hi)
    }

    private func nextStrollPauseSec(for botId: String) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(botId)|pause|\(strollCounter)")
        let base = 18.0 + Double(hash % 161) / 10.0 // 18.0s – 34.0s base (~22.5s – 42.5s at default medium)
        let mult = config.animationActivity.isStaticOff ? 1.85 : config.animationActivity.strollPauseMultiplier
        return base * mult
    }

    private func activeStrollPauseSec(for botId: String) -> Double {
        strollCounter &+= 1
        let hash = StableHash.fnv1a64("\(botId)|active-pause|\(strollCounter)")
        let base = 9.0 + Double(hash % 111) / 10.0 // 9.0s – 20.0s base (~11.3s – 25.0s at default medium)
        let mult = config.animationActivity.isStaticOff ? 1.85 : config.animationActivity.strollPauseMultiplier
        return base * mult
    }

    private func advanceAnimationFrame(_ state: inout StageBotState, dt: Double) {
        if config.animationActivity.isStaticOff {
            state.frameIndex = 0
            state.frameElapsed = 0.0
            return
        }
        let durations = frameDurationsProvider(state.botId, state.animation)
        guard !durations.isEmpty else { return }
        let extKey: String? = state.isMoving
            ? (state.locomotionGait == .walking ? state.preferredExtendedKey : nil)
            : (state.preferredExtendedKey ?? state.activity?.rawValue)
        let loops = shouldLoopProvider(state.botId, state.animation, extKey)
        let lastIndex = durations.count - 1
        if !loops && state.frameIndex >= lastIndex {
            state.frameIndex = lastIndex
            state.frameElapsed = 0.0
            return
        }
        let hasNativeWalkExt = (state.locomotionGait == .walking)
            && hasExtendedAnimationProvider(state.botId, extKey)
        let gaitScale: Double = hasNativeWalkExt ? 1.0 : max(0.25, state.locomotionGait.frameDurationScale)
        let activityScale: Double = state.isMoving ? 1.0 : max(0.5, config.animationActivity.frameDurationScale)
        let scale: Double = gaitScale * activityScale
        state.frameElapsed += dt
        var safety = 0
        while safety < 8 {
            let idx = loops ? (state.frameIndex % durations.count) : min(max(0, state.frameIndex), lastIndex)
            let dur = max(0.03, durations[idx] * scale)
            if state.frameElapsed >= dur {
                state.frameElapsed -= dur
                if !loops && idx >= lastIndex {
                    state.frameIndex = lastIndex
                    state.frameElapsed = 0.0
                    break
                }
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
            guard var state = bots[botId], !state.isDragging, let raw = rawPlacement(for: botId) else { continue }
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
            if !state.isVisibleOnStage || state.phase == .leaving || state.isAnchored { continue }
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
        if isTTSPlaying(botId: botId, now: now) || state?.bubble?.isFromTTS == true {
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
                if !isTTSPlaying(botId: botId, now: now) {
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
            if let utt = bestTTSUtterance(botId: state.botId, taskStartedAt: state.taskStartedAt, now: now),
                utt.isPlaying {
                let hardEnd = anchoredTTSHardEnd(for: utt, now: now)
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
            activityHoldByBot.removeValue(forKey: state.botId)
            state.phase = .reviewing
            state.savedReminderBubble = nil
            syncStationaryOrMovingAnimation(&state, deltaX: 0.0, now: now)

            let matchedTTS = bestTTSUtterance(botId: state.botId, taskStartedAt: state.taskStartedAt, now: now)
            let baseHold = min(TTSMatcher.maxDynamicHardTTLSec, matchedTTS?.durationSec ?? config.bubbleDurationSec)
            let hold = (state.activity == .proud) ? max(baseHold, Self.proudHoldSec) : baseHold

            if let utt = matchedTTS {
                let hardEnd = anchoredTTSHardEnd(for: utt, phaseCapBase: state.phaseEnteredAt, now: now)
                if hardEnd > now {
                    state.activeTTSUtterance = utt
                    if var existingBubble = state.bubble, existingBubble.isFromTTS, existingBubble.ttsDedupKey == utt.dedupKey {
                        existingBubble.hardExpiresAt = max(existingBubble.hardExpiresAt, hardEnd)
                        if utt.isPlaying || utt.isPushed {
                            existingBubble.expiresAt = max(existingBubble.expiresAt ?? now, min(existingBubble.hardExpiresAt, now + hold))
                        } else if let cur = existingBubble.expiresAt {
                            existingBubble.expiresAt = min(cur, existingBubble.hardExpiresAt)
                        } else {
                            existingBubble.expiresAt = existingBubble.hardExpiresAt
                        }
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
                if let key = existingBubble.ttsDedupKey {
                    let anchoredHardEnd = anchoredTTSHardEnd(
                        dedupKey: key,
                        fallbackFirstSeen: existingBubble.createdAt,
                        phaseCapBase: state.phaseEnteredAt
                    )
                    existingBubble.hardExpiresAt = max(existingBubble.hardExpiresAt, anchoredHardEnd)
                }
                if let cur = existingBubble.expiresAt {
                    existingBubble.expiresAt = min(cur, existingBubble.hardExpiresAt)
                } else {
                    existingBubble.expiresAt = existingBubble.hardExpiresAt
                }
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
            activityHoldByBot.removeValue(forKey: state.botId)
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
            activityHoldByBot.removeValue(forKey: state.botId)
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

    private static func isExplicitClickSource(_ source: String) -> Bool {
        let lower = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "pet-click" || lower == "user_click"
    }

    private static func isAmbiguousTTSEchoSource(_ source: String) -> Bool {
        let lower = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "tts" || lower == "http"
    }

    private static func isSameClickEntity(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let lSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: lhs) ?? lhs
        let rSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: rhs) ?? rhs
        return lSlug == rSlug
    }

    private func normalizedClickPhrase(_ raw: String) -> String {
        TTSMatcher.normalizeDisplayText(raw, wasPreview: false)
    }

    private func hasRecentClickPhrase(for botId: String, matching rawText: String, now: Double) -> Bool {
        let needle = normalizedClickPhrase(rawText)
        guard !needle.isEmpty else { return false }
        for (recordedBotId, entries) in recentClickSpeechByBot where Self.isSameClickEntity(recordedBotId, botId) {
            if entries.contains(where: { (now - $0.clickedAt) < Self.recentClickEchoWindowSec && normalizedClickPhrase($0.phrase) == needle }) {
                return true
            }
        }
        return false
    }

    private func isCrossBotDroppedClickEcho(_ utt: TTSUtterance, targetBotId: String, now: Double) -> Bool {
        guard Self.isAmbiguousTTSEchoSource(utt.source) else { return false }
        let needle = normalizedClickPhrase(utt.text)
        guard !needle.isEmpty else { return false }
        // Never suppress a bot whose own recent click used the same text.
        if hasRecentClickPhrase(for: targetBotId, matching: needle, now: now) {
            return false
        }
        for (recordedBotId, entries) in recentClickSpeechByBot where !Self.isSameClickEntity(recordedBotId, targetBotId) {
            if entries.contains(where: { (now - $0.clickedAt) < Self.recentClickEchoWindowSec && normalizedClickPhrase($0.phrase) == needle }) {
                return true
            }
        }
        return false
    }

    private func syncTTSIntoActiveBots(now: Double, preferredDurationByBot: [String: Double] = [:]) {
        // On-demand appearance when an eligible absent bot actively starts speaking via TTS.
        // Never summon a third-party/fallback bot when the playing utterance originates from a pet click
        // (including external TTS daemons that drop `source="user_click"` / `"pet-click"` or fall back to a `default_bot`),
        // while keeping distinct non-click sources (e.g. `mcp:<bot>`, `orca`, `bubble`) unaffected even on identical text.
        if let playingUtt = ttsMatcher.currentPlaying,
           playingUtt.isPlaying,
           !Self.isExplicitClickSource(playingUtt.source) {
            let summonBotId: String = {
                if !playingUtt.botId.contains(":"),
                   !HarnessIdNormalizer.isHarnessOrAlias(playingUtt.botId),
                   lastSnapshot?.orcaSplitNamedBots == true {
                    return "\(HarnessIdNormalizer.orcaEntityPrefix)\(playingUtt.botId)"
                }
                return playingUtt.botId
            }()
            let summonAliases = Self.ttsBotAliases(for: playingUtt.botId)
            let hasExistingBot = bots[summonBotId] != nil
                || summonAliases.contains(where: { bots[$0] != nil })
            let isHidden = summonAliases.contains(where: { isEntityHidden(entityId: $0, snapshotHidden: false) })
            if !isCrossBotDroppedClickEcho(playingUtt, targetBotId: summonBotId, now: now),
               !isHidden,
               !hasExistingBot,
               isBotEligibleForScope(playingUtt.botId, now: now),
               bestTTSUtterance(botId: playingUtt.botId, taskStartedAt: nil, now: now)?.dedupKey == playingUtt.dedupKey {
                let firstSeen = ttsMatcher.firstSeenAt(for: playingUtt.dedupKey) ?? now
                let hardEnd = firstSeen + playingUtt.effectiveHardTTLSec
                if hardEnd > now {
                    enterOrTransition(botId: summonBotId, to: .reviewing, message: playingUtt.text, isSimulated: false, now: now)
                }
            }
        }

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let utt: TTSUtterance? = bestTTSUtterance(
                botId: botId,
                taskStartedAt: state.taskStartedAt,
                now: now
            )
            guard let utt else {
                continue
            }

            // Click-speech synchronization: renew active click bubble while speaking, suppress duplicate
            // or cross-bot fallback click echoes (including `user_click` and dropped-source echoes).
            if Self.isExplicitClickSource(utt.source) {
                if var curBubble = state.bubble,
                   curBubble.source == "pet-click",
                   hasRecentClickPhrase(for: botId, matching: utt.text, now: now) {
                    if utt.isPlaying || utt.isSynthesizing {
                        let renewed = min(curBubble.hardExpiresAt, now + Self.clickSpeechRenewHoldSec)
                        curBubble.expiresAt = max(curBubble.expiresAt ?? renewed, renewed)
                        state.bubble = curBubble
                        bots[botId] = state
                    }
                    continue
                }
                ttsMatcher.markConsumed(utt, now: now)
                continue
            }
            if isCrossBotDroppedClickEcho(utt, targetBotId: botId, now: now) {
                ttsMatcher.markConsumed(utt, now: now)
                continue
            }

            let hardTTL = utt.effectiveHardTTLSec
            let hardEnd = anchoredTTSHardEnd(for: utt, now: now)
            guard hardEnd > now else {
                ttsMatcher.markConsumed(utt, now: now)
                continue
            }

            // Optional TTS + `agent_say` mutual exclusion:
            // - Same line: treat the persona bubble as already showing it (no stacked duplicate subtitle).
            // - Suspended persona bubble: never let TTS hijack the primary bubble before the turn finishes.
            if let agentSayBubble = state.bubble, agentSayBubble.isAgentSay {
                let sayNorm = normalizedClickPhrase(agentSayBubble.text)
                let uttNorm = normalizedClickPhrase(utt.text)
                if !sayNorm.isEmpty, sayNorm == uttNorm {
                    ttsMatcher.markConsumed(utt, now: now)
                    continue
                }
                if agentSayBubble.isAgentSayPendingDone {
                    continue
                }
            }

            let hold = min(hardTTL, preferredDurationByBot[botId] ?? utt.durationSec ?? config.bubbleDurationSec)

            // Same-dedupKey renewal (e.g. synthesizing -> playing): re-anchor the existing bubble's
            // hard cap to the playing deadline instead of leaving the earlier synthesizing-era cap.
            if var existingBubble = state.bubble,
               existingBubble.isFromTTS,
               existingBubble.ttsDedupKey == utt.dedupKey {
                let anchoredHardEnd = state.phase == .reviewing
                    ? anchoredTTSHardEnd(for: utt, phaseCapBase: state.phaseEnteredAt, now: now)
                    : hardEnd
                existingBubble.hardExpiresAt = max(existingBubble.hardExpiresAt, anchoredHardEnd)
                existingBubble.wasStreamingTTS = existingBubble.wasStreamingTTS || utt.isPlaying
                if utt.isPlaying || utt.isPushed {
                    existingBubble.expiresAt = max(existingBubble.expiresAt ?? now, min(existingBubble.hardExpiresAt, now + hold))
                } else if let cur = existingBubble.expiresAt {
                    existingBubble.expiresAt = min(cur, existingBubble.hardExpiresAt)
                } else {
                    existingBubble.expiresAt = existingBubble.hardExpiresAt
                }
                existingBubble.alpha = 1.0
                state.bubble = existingBubble
                state.activeTTSUtterance = utt
                bots[botId] = state
            }

            switch state.phase {
            case .working, .entering(next: .working), .entering(next: .reviewing), .entering(next: .roaming), .entering(next: .duty):
                if Self.isProtectedAskingState(state) {
                    if utt.isPlaying {
                        state.speechSuppressedByAsking = true
                        bots[botId] = state
                    }
                    break
                }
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
                let isAgentSaySettled = state.bubble?.isAgentSay == true
                if (state.bubble?.isFromTTS != true && withinUpgradeWindow && !isAgentSaySettled)
                    || (isDifferentTTS && (utt.isPlaying || utt.isPushed)) {
                    let cappedHard = anchoredTTSHardEnd(for: utt, phaseCapBase: state.phaseEnteredAt, now: now)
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

    private func resolveLocomotionGait(
        for state: inout StageBotState,
        remainingDistance: Double,
        allowRun: Bool,
        now: Double
    ) -> StageLocomotionGait {
        if remainingDistance <= Self.arrivalEpsilonPt {
            state.locomotionGait = .stationary
            state.locomotionStateEnteredAt = now
            return .stationary
        }
        let desired: StageLocomotionGait = {
            if !allowRun {
                return .walking
            }
            switch state.locomotionGait {
            case .running:
                return remainingDistance < Self.runToWalkDistancePt ? .walking : .running
            case .walking:
                return remainingDistance > Self.walkToRunDistancePt ? .running : .walking
            case .stationary:
                return remainingDistance > Self.walkToRunDistancePt ? .running : .walking
            }
        }()
        if state.locomotionGait != .stationary
            && desired != state.locomotionGait
            && (now - state.locomotionStateEnteredAt) < Self.minLocomotionHoldSec {
            return state.locomotionGait
        }
        if desired != state.locomotionGait {
            state.locomotionGait = desired
            state.locomotionStateEnteredAt = now
        }
        return state.locomotionGait
    }

    private func stepSteadyHorizontalDisplacement(
        _ state: inout StageBotState,
        speedPtPerSec: Double,
        dt: Double,
        now: Double = Date().timeIntervalSince1970
    ) -> Double {
        guard !state.isDragging, dt > 0.0 else {
            return 0.0
        }
        if state.isAnchored {
            let allowReturnToAnchor = (state.phase == .reviewing || state.phase == .failed)
                && !Self.isProtectedAskingState(state)
            guard state.activeInteractionId != nil || allowReturnToAnchor else { return 0.0 }
            let dx = state.anchoredTargetX - state.anchoredX
            let remaining = abs(dx)
            guard remaining > Self.arrivalEpsilonPt else {
                state.anchoredX = state.anchoredTargetX
                if state.locomotionGait != .stationary {
                    state.locomotionGait = .stationary
                    state.locomotionStateEnteredAt = now
                }
                return 0.0
            }
            let allowRun = (state.activeInteractionId != nil)
            let gait = resolveLocomotionGait(for: &state, remainingDistance: remaining, allowRun: allowRun, now: now)
            let speed = (gait == .walking) ? Self.walkSpeedPtPerSec : speedPtPerSec
            let step = speed * dt
            if remaining <= step {
                state.anchoredX = state.anchoredTargetX
                return dx
            }
            let moved = (dx > 0.0 ? step : -step)
            state.anchoredX += moved
            return moved
        }
        let dx = state.targetX - state.x
        let remaining = abs(dx)
        guard remaining > Self.arrivalEpsilonPt else {
            state.x = state.targetX
            if state.locomotionGait != .stationary {
                state.locomotionGait = .stationary
                state.locomotionStateEnteredAt = now
            }
            return 0.0
        }
        let allowRun = (state.activeInteractionId != nil)
        let gait = resolveLocomotionGait(for: &state, remainingDistance: remaining, allowRun: allowRun, now: now)
        let speed = (gait == .walking) ? Self.walkSpeedPtPerSec : speedPtPerSec
        let step = speed * dt
        if remaining <= step {
            state.x = state.targetX
            return dx
        }
        let moved = (dx > 0.0 ? step : -step)
        state.x += moved
        return moved
    }

    private func transitionDurationSec(for botId: String, key: String) -> Double {
        if let durs = extendedFrameDurationsProvider(botId, key), !durs.isEmpty {
            let sum = durs.filter { $0.isFinite && $0 > 0.0 }.reduce(0.0, +)
            if sum > 0.0 {
                return min(max(sum, 0.12), 3.0)
            }
        }
        switch key {
        case "transition_work_in": return 0.36
        case "transition_work_out": return 0.60
        case "transition_sleep_in": return 0.90
        case "transition_wake_up": return 0.47
        default: return Self.transitionPulseDurationSec
        }
    }

    private func clickHopDuration(for botId: String) -> Double {
        let durs = frameDurationsProvider(botId, .jumping)
        let sum = durs.filter { $0.isFinite && $0 > 0.0 }.reduce(0.0, +)
        if sum > 0.0 {
            return min(max(sum, 0.20), 2.0)
        }
        return Self.clickHopDurationSec
    }

    private func clickWaveDuration(for botId: String) -> Double {
        let durs = frameDurationsProvider(botId, .waving)
        let sum = durs.filter { $0.isFinite && $0 > 0.0 }.reduce(0.0, +)
        if sum > 0.0 {
            return min(max(sum, 0.20), 2.0)
        }
        return 0.84
    }

    private func syncStationaryOrMovingAnimation(
        _ state: inout StageBotState,
        deltaX: Double,
        now: Double,
        actualDisplacementPt: Double? = nil
    ) {
        let inClickReaction: Bool = {
            guard let end = state.clickReactionEndsAt else { return false }
            return now < end
        }()
        let clickElapsed = state.clickReactionStartedAt.map { max(0.0, now - $0) } ?? 0.0
        let ixKind = state.activeInteractionId.flatMap { activeInteractionsById[$0]?.interaction.kind }
        let idleDur = state.idleCalmSince.map { max(0.0, now - $0) } ?? 0.0
        let activeTxKey: String? = {
            guard let pulse = transitionPulseByBot[state.botId] else { return nil }
            if now >= pulse.endsAt {
                transitionPulseByBot.removeValue(forKey: state.botId)
                return nil
            }
            return pulse.key
        }()
        let selection = StageAnimationPolicy.resolve(
            phase: state.phase,
            activity: resolvedDisplayActivity(for: state, now: now),
            deltaX: deltaX,
            isDragging: state.isDragging,
            inClickReaction: inClickReaction,
            clickElapsed: clickElapsed,
            clickHopDurationSec: state.effectiveClickHopDurationSec,
            inDutyWave: (state.dutyWaveEndsAt.map { now < $0 } ?? false),
            activeInteractionKind: ixKind,
            interactionRole: state.interactionRole,
            interactionPhase: state.interactionCue?.phase,
            gait: state.locomotionGait,
            isDozing: idleDur >= Self.dozeAfterIdleSec && idleDur < Self.sleepAfterIdleSec,
            isSleeping: idleDur >= Self.sleepAfterIdleSec,
            transitionExtendedKey: activeTxKey
        )
        let previousBase = state.animation
        let previousExt = state.preferredExtendedKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        let nextExt = selection.preferredExtendedKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        let isSameDirectionWalkRunSwitch: Bool = {
            guard previousBase == selection.baseAnimation, selection.baseAnimation.isLocomotion else { return false }
            let expectedWalkKey = (selection.baseAnimation == .runningRight) ? "walking_right" : "walking_left"
            let prevOk = (previousExt == nil || previousExt == expectedWalkKey)
            let nextOk = (nextExt == nil || nextExt == expectedWalkKey)
            return prevOk && nextOk
        }()
        setAnimation(&state, selection.baseAnimation)
        if previousBase == selection.baseAnimation && previousExt != nextExt && !isSameDirectionWalkRunSwitch {
            state.frameIndex = 0
            state.frameElapsed = 0.0
        }
        state.preferredExtendedKey = selection.preferredExtendedKey
        state.isMoving = selection.movement.isMoving
        state.locomotionGait = selection.gait
        state.lastDisplacementPt = selection.movement.isMoving ? abs(actualDisplacementPt ?? deltaX) : 0.0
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
