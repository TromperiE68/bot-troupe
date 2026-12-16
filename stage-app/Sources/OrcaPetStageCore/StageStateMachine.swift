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
}

public struct PetBubble: Equatable, Sendable {
    public var text: String
    public var kind: BubbleKind
    public var isFromTTS: Bool
    public var source: String?
    public var ttsDedupKey: String?
    public var createdAt: Double
    public var expiresAt: Double?
    public var alpha: Double

    public init(
        text: String,
        kind: BubbleKind,
        isFromTTS: Bool,
        source: String? = nil,
        ttsDedupKey: String? = nil,
        createdAt: Double,
        expiresAt: Double? = nil,
        alpha: Double = 1.0
    ) {
        self.text = text
        self.kind = kind
        self.isFromTTS = isFromTTS
        self.source = source
        self.ttsDedupKey = ttsDedupKey
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.alpha = alpha
    }
}

public enum SteadyPhase: String, Equatable, Sendable {
    case working
    case waiting
    case failed
    case reviewing
    case duty
}

public enum BotStagePhase: Equatable, Sendable {
    case entering(next: SteadyPhase)
    case working
    case waiting
    case failed
    case reviewing
    case leaving
    case duty

    public var label: String {
        switch self {
        case .entering(let next): return "entering(\(next.rawValue))"
        case .working: return "working"
        case .waiting: return "waiting"
        case .failed: return "failed"
        case .reviewing: return "reviewing"
        case .leaving: return "leaving"
        case .duty: return "duty"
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
        case .leaving: return nil
        }
    }
}

public struct StageBotState: Equatable, Sendable {
    public let botId: String
    public var displayName: String
    public var accentColorHex: String
    public var phase: BotStagePhase
    public var x: Double
    public var targetX: Double
    public var animation: PetAnimationName
    public var frameIndex: Int
    public var frameElapsed: Double
    public var bubble: PetBubble?
    public var taskStartedAt: Double?
    public var phaseEnteredAt: Double
    public var nextDutyWaveAt: Double?
    public var dutyWaveEndsAt: Double?
    public var activeTTSUtterance: TTSUtterance?
    public var pendingMessage: String?
    public var isSimulated: Bool

    public func jsonObject(petPackId: String? = nil) -> [String: Any] {
        [
            "bot": botId,
            "display_name": displayName,
            "displayName": displayName,
            "accent_color": accentColorHex,
            "accentColor": accentColorHex,
            "pet_pack_id": petPackId as Any? ?? NSNull(),
            "phase": phase.label,
            "x": (x * 10.0).rounded() / 10.0,
            "target_x": (targetX * 10.0).rounded() / 10.0,
            "animation": animation.rawValue,
            "frame_index": frameIndex,
            "bubble_text": bubble?.text as Any? ?? NSNull(),
            "bubble_kind": bubble?.kind.rawValue as Any? ?? NSNull(),
            "bubble_from_tts": bubble?.isFromTTS ?? false,
            "bubble_source": bubble?.source as Any? ?? NSNull(),
            "bubble_alpha": bubble.map { ($0.alpha * 100.0).rounded() / 100.0 } as Any? ?? NSNull()
        ]
    }
}

public final class StageStateMachine: @unchecked Sendable {
    public static let enterSpeedPtPerSec: Double = 185.0
    public static let leaveSpeedPtPerSec: Double = 195.0
    public static let bubbleFadeOutSec: Double = 0.6
    public static let failedHoldSec: Double = 5.0
    public static let ttsPostPlayHoldSec: Double = 2.5
    public static let maxReviewHoldSec: Double = 16.0
    public static let lateTTSUpgradeWindowSec: Double = 6.0

    public private(set) var config: StageConfig
    public private(set) var stageWidth: Double
    public private(set) var bots: [String: StageBotState] = [:]
    public let registry: BotRegistry
    public let ttsMatcher: TTSMatcher
    public private(set) var focusedBot: String?

    private var frameDurationsProvider: (String, PetAnimationName) -> [Double]

    public init(
        config: StageConfig = .default,
        stageWidth: Double = 960.0,
        registry: BotRegistry = BotRegistry(scanImmediately: false),
        ttsMatcher: TTSMatcher = TTSMatcher(),
        frameDurationsProvider: @escaping (String, PetAnimationName) -> [Double] = { _, anim in
            StageStateMachine.defaultDurations(for: anim)
        }
    ) {
        self.config = config
        self.stageWidth = max(320.0, stageWidth)
        self.registry = registry
        self.ttsMatcher = ttsMatcher
        self.frameDurationsProvider = frameDurationsProvider
        reconcileDutyBot(now: Date().timeIntervalSince1970)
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

    public func updateConfig(_ next: StageConfig, now: Double) {
        let oldDuty = config.dutyBot
        config = next
        // Refresh display metadata (e.g. updated accent colors) for active bots
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            let profile = registry.profile(for: botId, config: config)
            state.displayName = profile.displayName
            state.accentColorHex = profile.accentColorHex
            bots[botId] = state
        }
        if oldDuty != next.dutyBot {
            if let oldDuty, let state = bots[oldDuty], state.phase == .duty || state.phase == .entering(next: .duty) {
                beginLeaving(for: oldDuty, now: now)
            }
            reconcileDutyBot(now: now)
        }
        reclampAllSlots()
    }

    public func updateStageWidth(_ width: Double) {
        let clamped = max(320.0, width)
        guard abs(clamped - stageWidth) >= 1.0 else { return }
        stageWidth = clamped
        reclampAllSlots()
    }

    public func handleWorkspaceChanged(bot rawBotId: String?, displayName: String? = nil) {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else {
            focusedBot = nil
            return
        }
        registry.registerRuntimeBot(id: botId, displayName: displayName)
        focusedBot = botId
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
        registry.registerRuntimeBot(id: botId, displayName: displayName)

        let effectiveState: AgentEventState
        if state == .done && outcome?.lowercased() == "failure" {
            effectiveState = .failed
        } else {
            effectiveState = state
        }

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
                case .duty, .entering(next: .duty):
                    break
                default:
                    if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                        enterOrTransition(botId: botId, to: .duty, message: nil, isSimulated: false, now: now)
                    } else {
                        beginLeaving(for: botId, now: now)
                    }
                }
            }
        }
        reconcileDutyBot(now: now)
        return botId
    }

    public func handleSync(
        entries: [(bot: String, displayName: String?, state: AgentEventState, message: String?)],
        focusedBot rawFocused: String? = nil,
        now: Double
    ) {
        if let normalizedFocus = BotIdNormalizer.normalize(rawFocused) {
            self.focusedBot = normalizedFocus
        }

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
                case .working, .entering(next: .working):
                    handleAgentStatus(bot: botId, state: .done, message: nil, now: now)
                case .waiting, .entering(next: .waiting):
                    beginLeaving(for: botId, now: now)
                default:
                    break
                }
            }
        }
        reconcileDutyBot(now: now)
    }

    public func handleTTSStatus(_ payload: TTSStatusPayload, now: Double) {
        ttsMatcher.ingest(status: payload, now: now)
        syncTTSIntoActiveBots(now: now)
    }

    /// Standard external speech/notification bubble API (`POST /bubble`).
    /// Attaches smoothly to an active bot on stage, or brings an absent bot onto stage to display the cloud.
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
        isSimulated: Bool = false,
        now: Double
    ) -> TTSUtterance? {
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return nil }
        registry.registerRuntimeBot(id: botId, displayName: displayName)

        let hold = StageConfig.clampBubbleDuration(durationSec ?? config.bubbleDurationSec)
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

        if bots[botId] != nil {
            syncTTSIntoActiveBots(now: now, preferredDurationByBot: [botId: hold])
        } else if summonIfAbsent {
            enterOrTransition(botId: botId, to: .reviewing, message: utt.text, isSimulated: isSimulated, now: now)
            if var state = bots[botId], var bubble = state.bubble {
                bubble.expiresAt = now + hold
                state.bubble = bubble
                bots[botId] = state
            }
        }
        return utt
    }

    public func clearAll(now: Double) {
        bots.removeAll()
        ttsMatcher.clearAll()
        reconcileDutyBot(now: now)
    }

    public func simulateDemo(now: Double) {
        bots.removeAll()
        let demoList = registry.demoProfiles(config: config)
        guard !demoList.isEmpty else { return }

        // 1. First bot working (running)
        let first = demoList[0]
        handleAgentStatus(bot: first.id, displayName: first.displayName, state: .working, isSimulated: true, now: now)

        // 2. Second bot done with speech bubble (review)
        if demoList.count >= 2 {
            let second = demoList[1]
            let speechText = config.language == .zh
                ? "构建已完成，全部测试通过，舞台和像素消息云已就绪！"
                : "Build finished and all tests are green! Ready for review."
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

        // 3. Third bot done with standard status fallback (review)
        if demoList.count >= 3 {
            let third = demoList[2]
            handleAgentStatus(bot: third.id, displayName: third.displayName, state: .done, isSimulated: true, now: now)
        }
    }

    /// Advances movement, animations, bubble fade-out, and walk-out.
    /// Returns `true` if the stage still has active visuals to draw.
    @discardableResult
    public func tick(dt: Double, now: Double) -> Bool {
        let safeDt = min(max(dt, 0.0), 0.2)
        ttsMatcher.prune(now: now)

        var toRemove: [String] = []

        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }

            switch state.phase {
            case .entering(let next):
                let dx = state.targetX - state.x
                let step = Self.enterSpeedPtPerSec * safeDt
                if abs(dx) <= step {
                    state.x = state.targetX
                    applySteadyPhase(&state, next: next, now: now)
                } else {
                    state.x += (dx > 0 ? step : -step)
                    let desiredAnim: PetAnimationName = dx > 0 ? .runningRight : .runningLeft
                    setAnimation(&state, desiredAnim)
                }

            case .working:
                setAnimation(&state, .running)
                if let bubble = state.bubble, let expires = bubble.expiresAt, now >= expires {
                    state.bubble = nil
                } else if var bubble = state.bubble {
                    bubble.alpha = 1.0
                    state.bubble = bubble
                }

            case .waiting:
                setAnimation(&state, .waiting)

            case .failed:
                setAnimation(&state, .failed)
                if let expires = state.bubble?.expiresAt {
                    updateBubbleAlpha(&state, expiresAt: expires, now: now)
                    if now >= expires {
                        startLeaving(&state, now: now)
                    }
                } else if now - state.phaseEnteredAt >= Self.failedHoldSec {
                    startLeaving(&state, now: now)
                }

            case .reviewing:
                setAnimation(&state, .review)
                if ttsMatcher.isPlaying(botId: botId, now: now), var bubble = state.bubble {
                    let maxEnd = state.phaseEnteredAt + Self.maxReviewHoldSec
                    let extended = min(maxEnd, now + Self.ttsPostPlayHoldSec)
                    if let curExp = bubble.expiresAt {
                        bubble.expiresAt = max(curExp, extended)
                    } else {
                        bubble.expiresAt = extended
                    }
                    state.bubble = bubble
                }

                if let expires = state.bubble?.expiresAt {
                    updateBubbleAlpha(&state, expiresAt: expires, now: now)
                    if now >= expires {
                        if let utt = state.activeTTSUtterance {
                            ttsMatcher.markConsumed(utt, now: now)
                        }
                        if config.dutyBot == botId && !hasNonDutyActiveBots(excluding: botId) {
                            state.bubble = nil
                            state.activeTTSUtterance = nil
                            applySteadyPhase(&state, next: .duty, now: now)
                        } else {
                            startLeaving(&state, now: now)
                        }
                    }
                } else if now - state.phaseEnteredAt >= config.bubbleDurationSec {
                    startLeaving(&state, now: now)
                }

            case .leaving:
                state.bubble = nil
                let dx = state.targetX - state.x
                let step = Self.leaveSpeedPtPerSec * safeDt
                if abs(dx) <= step {
                    toRemove.append(botId)
                    continue
                } else {
                    state.x += (dx > 0 ? step : -step)
                    let desiredAnim: PetAnimationName = dx > 0 ? .runningRight : .runningLeft
                    setAnimation(&state, desiredAnim)
                }

            case .duty:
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

            let durations = frameDurationsProvider(botId, state.animation)
            if !durations.isEmpty {
                state.frameElapsed += safeDt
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

            bots[botId] = state
        }

        for botId in toRemove {
            bots.removeValue(forKey: botId)
        }

        if !toRemove.isEmpty {
            reconcileDutyBot(now: now)
        }

        return !bots.isEmpty
    }

    // MARK: - Internal helpers

    private func occupiedTargets(excluding: String? = nil) -> [String: Double] {
        var map: [String: Double] = [:]
        for (botId, state) in bots {
            if botId == excluding { continue }
            if state.phase == .leaving { continue }
            map[botId] = state.targetX
        }
        return map
    }

    private func hasNonDutyActiveBots(excluding: String? = nil) -> Bool {
        for (botId, state) in bots {
            if botId == excluding { continue }
            switch state.phase {
            case .duty, .entering(next: .duty), .leaving:
                continue
            default:
                return true
            }
        }
        return false
    }

    private func reconcileDutyBot(now: Double) {
        guard let dutyId = config.dutyBot else { return }
        if bots.isEmpty {
            enterOrTransition(botId: dutyId, to: .duty, message: nil, isSimulated: false, now: now)
        }
    }

    private func enterOrTransition(botId: String, to target: SteadyPhase, message: String?, isSimulated: Bool, now: Double) {
        let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMsg = (cleanMsg?.isEmpty == false) ? cleanMsg : nil
        let profile = registry.profile(for: botId, config: config)

        if var existing = bots[botId] {
            existing.displayName = profile.displayName
            existing.accentColorHex = profile.accentColorHex
            existing.pendingMessage = effectiveMsg
            existing.isSimulated = isSimulated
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
                    occupied: occupiedTargets(excluding: botId),
                    stageWidth: stageWidth,
                    spriteWidth: spriteWidth
                )
                existing.targetX = newSlot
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

        let targetX = SlotAllocator.allocateSlot(
            for: botId,
            occupied: occupiedTargets(),
            stageWidth: stageWidth,
            spriteWidth: spriteWidth
        )
        let offscreenMargin = spriteWidth * 0.5 + 14.0
        let distLeft = targetX
        let distRight = stageWidth - targetX
        let startX: Double = (distLeft <= distRight) ? -offscreenMargin : (stageWidth + offscreenMargin)
        let entryAnim: PetAnimationName = (startX < targetX) ? .runningRight : .runningLeft

        let botState = StageBotState(
            botId: botId,
            displayName: profile.displayName,
            accentColorHex: profile.accentColorHex,
            phase: .entering(next: target),
            x: startX,
            targetX: targetX,
            animation: entryAnim,
            frameIndex: 0,
            frameElapsed: 0.0,
            bubble: nil,
            taskStartedAt: (target == .working || target == .reviewing) ? now : nil,
            phaseEnteredAt: now,
            nextDutyWaveAt: nil,
            dutyWaveEndsAt: nil,
            activeTTSUtterance: nil,
            pendingMessage: effectiveMsg,
            isSimulated: isSimulated
        )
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
                state.activeTTSUtterance = utt
                state.bubble = PetBubble(
                    text: utt.text,
                    kind: .tts,
                    isFromTTS: true,
                    source: utt.source,
                    ttsDedupKey: utt.dedupKey,
                    createdAt: now,
                    expiresAt: nil,
                    alpha: 1.0
                )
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
                alpha: 1.0
            )

        case .failed:
            state.phase = .failed
            setAnimation(&state, .failed)
            let fallback = config.statusMessages.message(for: .failed, botId: state.botId, language: config.language)
            let text = state.pendingMessage ?? fallback
            state.bubble = PetBubble(
                text: text,
                kind: .failed,
                isFromTTS: false,
                createdAt: now,
                expiresAt: now + Self.failedHoldSec,
                alpha: 1.0
            )

        case .reviewing:
            state.phase = .reviewing
            setAnimation(&state, .review)

            let matchedTTS = ttsMatcher.bestUtterance(for: state.botId, taskStartedAt: state.taskStartedAt, now: now)
            let hold = matchedTTS?.durationSec ?? config.bubbleDurationSec

            if let utt = matchedTTS {
                state.activeTTSUtterance = utt
                if var existingBubble = state.bubble, existingBubble.isFromTTS, existingBubble.ttsDedupKey == utt.dedupKey {
                    existingBubble.expiresAt = now + hold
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
                        expiresAt: now + hold,
                        alpha: 1.0
                    )
                }
            } else if var existingBubble = state.bubble, existingBubble.isFromTTS {
                existingBubble.expiresAt = now + hold
                existingBubble.alpha = 1.0
                state.bubble = existingBubble
            } else {
                let fallback = config.statusMessages.message(for: .done, botId: state.botId, language: config.language)
                let text = state.pendingMessage ?? fallback
                state.bubble = PetBubble(
                    text: text,
                    kind: .done,
                    isFromTTS: false,
                    createdAt: now,
                    expiresAt: now + hold,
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
        }
    }

    private func syncTTSIntoActiveBots(now: Double, preferredDurationByBot: [String: Double] = [:]) {
        for botId in Array(bots.keys) {
            guard var state = bots[botId] else { continue }
            guard let utt = ttsMatcher.bestUtterance(for: botId, taskStartedAt: state.taskStartedAt, now: now) else {
                continue
            }

            let hold = preferredDurationByBot[botId] ?? utt.durationSec ?? config.bubbleDurationSec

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
                            expiresAt: utt.isPlaying ? nil : (now + hold),
                            alpha: 1.0
                        )
                        bots[botId] = state
                    }
                }

            case .reviewing:
                let withinUpgradeWindow = (now - state.phaseEnteredAt) <= Self.lateTTSUpgradeWindowSec
                let isDifferentTTS = state.bubble?.ttsDedupKey != utt.dedupKey
                if (state.bubble?.isFromTTS != true && withinUpgradeWindow) || (isDifferentTTS && (utt.isPlaying || utt.isPushed)) {
                    state.activeTTSUtterance = utt
                    let maxEnd = state.phaseEnteredAt + Self.maxReviewHoldSec
                    let refreshedExpiry = min(maxEnd, now + hold)
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        source: utt.source,
                        ttsDedupKey: utt.dedupKey,
                        createdAt: now,
                        expiresAt: refreshedExpiry,
                        alpha: 1.0
                    )
                    bots[botId] = state
                }

            case .duty, .waiting:
                if utt.isPushed && state.bubble?.ttsDedupKey != utt.dedupKey {
                    state.activeTTSUtterance = utt
                    state.bubble = PetBubble(
                        text: utt.text,
                        kind: .tts,
                        isFromTTS: true,
                        source: utt.source,
                        ttsDedupKey: utt.dedupKey,
                        createdAt: now,
                        expiresAt: now + hold,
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
        startLeaving(&state, now: now)
        bots[botId] = state
    }

    private func startLeaving(_ state: inout StageBotState, now: Double) {
        state.phase = .leaving
        state.phaseEnteredAt = now
        state.bubble = nil
        state.taskStartedAt = nil
        state.activeTTSUtterance = nil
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

    private func updateBubbleAlpha(_ state: inout StageBotState, expiresAt: Double, now: Double) {
        guard var bubble = state.bubble else { return }
        let remaining = expiresAt - now
        if remaining <= Self.bubbleFadeOutSec {
            bubble.alpha = max(0.0, min(1.0, remaining / Self.bubbleFadeOutSec))
        } else {
            bubble.alpha = 1.0
        }
        state.bubble = bubble
    }

    private func setAnimation(_ state: inout StageBotState, _ next: PetAnimationName) {
        guard state.animation != next else { return }
        state.animation = next
        state.frameIndex = 0
        state.frameElapsed = 0.0
    }

    private func reclampAllSlots() {
        let currentOccupied = occupiedTargets()
        let clamped = SlotAllocator.reclampSlots(
            occupied: currentOccupied,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth
        )
        for (botId, newX) in clamped {
            guard var state = bots[botId] else { continue }
            if state.phase != .leaving {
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
}
