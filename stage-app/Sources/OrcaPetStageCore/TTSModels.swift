import Darwin
import Foundation

public struct TTSUtterance: Equatable, Sendable {
    public let botId: String
    public let text: String
    public let source: String
    public let groupId: String?
    public let chunkIndex: Int?
    public let at: Double
    public let audioStartedAt: Double?
    public let isPlaying: Bool
    public let isSynthesizing: Bool
    public let isPushed: Bool
    public let durationSec: Double?

    public var isBotMCP: Bool {
        source.lowercased().hasPrefix("mcp:")
    }

    /// Stable utterance key that stays identical across repeated status polls for the same spoken chunk,
    /// while distinguishing chunk 0, 1, 2... of multi-chunk long responses so later chunks are never swallowed.
    public var dedupKey: String {
        if let groupId, !groupId.isEmpty {
            if let chunkIndex {
                return "\(botId)|\(groupId)#\(chunkIndex)"
            }
            return "\(botId)|\(groupId)"
        }
        if let chunkIndex {
            return "\(botId)|chunk:\(chunkIndex)|text:\(text.prefix(48))"
        }
        return "\(botId)|text:\(text.prefix(64))"
    }

    /// Dynamic hard TTL upper bound: honors `duration_s` (`max(14, min(duration + 4, 45))`) when reported by daemon.
    public var effectiveHardTTLSec: Double {
        if let d = durationSec, d.isFinite, d > 0 {
            return max(TTSMatcher.hardUtteranceTTLSec, min(d + 4.0, TTSMatcher.maxDynamicHardTTLSec))
        }
        return TTSMatcher.hardUtteranceTTLSec
    }

    public init(
        botId: String,
        text: String,
        source: String,
        groupId: String?,
        chunkIndex: Int? = nil,
        at: Double,
        audioStartedAt: Double? = nil,
        isPlaying: Bool,
        isSynthesizing: Bool = false,
        isPushed: Bool = false,
        durationSec: Double? = nil
    ) {
        self.botId = StageStateMachine.normalizeEntityId(botId) ?? BotIdNormalizer.normalize(botId) ?? botId.lowercased()
        self.text = text
        self.source = source
        self.groupId = groupId
        self.chunkIndex = chunkIndex
        self.at = at
        self.audioStartedAt = audioStartedAt
        self.isPlaying = isPlaying
        self.isSynthesizing = isSynthesizing
        self.isPushed = isPushed
        self.durationSec = durationSec
    }

    public func jsonObject() -> [String: Any] {
        var dict: [String: Any] = [
            "bot": botId,
            "text": text,
            "source": source,
            "group_id": groupId as Any? ?? NSNull(),
            "at": at,
            "is_playing": isPlaying,
            "is_synthesizing": isSynthesizing,
            "is_pushed": isPushed
        ]
        if let chunkIndex { dict["chunk_index"] = chunkIndex }
        if let audioStartedAt { dict["audio_started_at"] = audioStartedAt }
        if let durationSec { dict["duration_s"] = durationSec }
        return dict
    }
}

public struct TTSRawItem: Decodable, Sendable {
    public let bot: String?
    public let text: String?
    public let textPreview: String?
    public let source: String?
    public let groupId: String?
    public let chunkIndex: Int?
    public let at: Double?
    public let audioStartedAt: Double?
    public let durationS: Double?
    public let state: String?
    public let synthesizing: Bool?

    enum CodingKeys: String, CodingKey {
        case bot
        case text
        case textPreview = "text_preview"
        case source
        case groupId = "group_id"
        case chunkIndex = "chunk_index"
        case at
        case audioStartedAt = "audio_started_at"
        case durationS = "duration_s"
        case state
        case synthesizing
    }

    public init(
        bot: String?,
        text: String? = nil,
        textPreview: String? = nil,
        source: String? = nil,
        groupId: String? = nil,
        chunkIndex: Int? = nil,
        at: Double? = nil,
        audioStartedAt: Double? = nil,
        durationS: Double? = nil,
        state: String? = nil,
        synthesizing: Bool? = nil
    ) {
        self.bot = bot
        self.text = text
        self.textPreview = textPreview
        self.source = source
        self.groupId = groupId
        self.chunkIndex = chunkIndex
        self.at = at
        self.audioStartedAt = audioStartedAt
        self.durationS = durationS
        self.state = state
        self.synthesizing = synthesizing
    }

    public var resolvedText: String? {
        let preferred = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty {
            return TTSMatcher.normalizeDisplayText(preferred, wasPreview: false)
        }
        let fallback = (textPreview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallback.isEmpty {
            return TTSMatcher.normalizeDisplayText(fallback, wasPreview: true)
        }
        return nil
    }
}

public struct TTSStatusPayload: Decodable, Sendable {
    public let status: String?
    public let playing: Bool?
    public let synthesizing: Bool?
    public let state: String?
    public let current: TTSRawItem?
    public let recent: [TTSRawItem]?

    public init(
        status: String? = "ok",
        playing: Bool? = false,
        synthesizing: Bool? = false,
        state: String? = nil,
        current: TTSRawItem? = nil,
        recent: [TTSRawItem]? = []
    ) {
        self.status = status
        self.playing = playing
        self.synthesizing = synthesizing
        self.state = state
        self.current = current
        self.recent = recent
    }
}

public final class TTSMatcher: @unchecked Sendable {
    public static let recentWindowSec: Double = 35.0
    public static let maxBubbleChars: Int = 96
    /// Base hard upper bound (seconds) any single TTS utterance may stay active/playing
    /// from the moment playback started. Prevents frozen bubbles on stale status polls.
    public static let hardUtteranceTTLSec: Double = 14.0
    /// Extended hard upper bound when `duration_s` is reported by the TTS daemon for long single chunks.
    public static let maxDynamicHardTTLSec: Double = 45.0

    public private(set) var daemonOnline: Bool = false
    public private(set) var isPlayingAny: Bool = false
    public private(set) var currentPlaying: TTSUtterance?
    public private(set) var latestByBot: [String: TTSUtterance] = [:]

    private var pushedPlayingUntil: [String: Double] = [:]
    private var consumedKeys: [String: Double] = [:]
    private var firstSeenAtByKey: [String: Double] = [:]
    private var playbackStartedAtByKey: [String: Double] = [:]
    private var hardTTLByKey: [String: Double] = [:]

    public init() {}

    public static func normalizeDisplayText(_ raw: String, wasPreview: Bool) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !collapsed.isEmpty else { return "" }

        let chars = Array(collapsed)
        if chars.count > maxBubbleChars {
            return String(chars.prefix(maxBubbleChars - 1)) + "…"
        }

        if wasPreview && chars.count >= 48 {
            let last = chars.last!
            let terminalChars = Set<Character>(["。", "！", "？", "!", "?", ".", "…", "”", "」", "）", ")", "～", "~"])
            if !terminalChars.contains(last) {
                return collapsed + "…"
            }
        }
        return collapsed
    }

    public func firstSeenAt(for dedupKey: String) -> Double? {
        playbackStartedAtByKey[dedupKey] ?? firstSeenAtByKey[dedupKey]
    }

    public func hardTTL(for dedupKey: String) -> Double {
        hardTTLByKey[dedupKey] ?? Self.hardUtteranceTTLSec
    }

    public func isKeyExpiredByHardTTL(_ dedupKey: String, now: Double, maxTTL: Double? = nil) -> Bool {
        let limit = maxTTL ?? hardTTL(for: dedupKey)
        if let playStart = playbackStartedAtByKey[dedupKey] {
            return (now - playStart) >= limit
        }
        guard let seen = firstSeenAtByKey[dedupKey] else { return false }
        return (now - seen) >= limit
    }

    public func markOffline(now: Double = Date().timeIntervalSince1970) {
        daemonOnline = false
        if let cur = currentPlaying, !cur.isPushed {
            currentPlaying = nil
        }
        for (botId, utt) in latestByBot where !utt.isPushed && (utt.isPlaying || utt.isSynthesizing) {
            latestByBot[botId] = TTSUtterance(
                botId: utt.botId,
                text: utt.text,
                source: utt.source,
                groupId: utt.groupId,
                chunkIndex: utt.chunkIndex,
                at: utt.at,
                audioStartedAt: utt.audioStartedAt,
                isPlaying: false,
                isSynthesizing: false,
                isPushed: false,
                durationSec: utt.durationSec
            )
        }
        prune(now: now)
        isPlayingAny = (currentPlaying != nil) || !pushedPlayingUntil.isEmpty
    }

    public func prune(now: Double) {
        for (botId, until) in pushedPlayingUntil where now >= until {
            pushedPlayingUntil.removeValue(forKey: botId)
            if let existing = latestByBot[botId], existing.isPushed, existing.isPlaying {
                latestByBot[botId] = TTSUtterance(
                    botId: existing.botId,
                    text: existing.text,
                    source: existing.source,
                    groupId: existing.groupId,
                    chunkIndex: existing.chunkIndex,
                    at: existing.at,
                    audioStartedAt: existing.audioStartedAt,
                    isPlaying: false,
                    isSynthesizing: false,
                    isPushed: true,
                    durationSec: existing.durationSec
                )
            }
            if currentPlaying?.botId == botId && currentPlaying?.isPushed == true {
                currentPlaying = nil
            }
        }

        if let cur = currentPlaying {
            if consumedKeys[cur.dedupKey] != nil || isKeyExpiredByHardTTL(cur.dedupKey, now: now) {
                consumedKeys[cur.dedupKey] = now
                currentPlaying = nil
            }
        }

        if currentPlaying == nil {
            isPlayingAny = !pushedPlayingUntil.isEmpty
        }

        consumedKeys = consumedKeys.filter { now - $0.value < 600.0 }
        firstSeenAtByKey = firstSeenAtByKey.filter { now - $0.value < 600.0 }
        playbackStartedAtByKey = playbackStartedAtByKey.filter { now - $0.value < 600.0 }
        hardTTLByKey = hardTTLByKey.filter { firstSeenAtByKey[$0.key] != nil || playbackStartedAtByKey[$0.key] != nil }
    }

    public func ingest(status: TTSStatusPayload, now: Double) {
        daemonOnline = (status.status == "ok" || status.status == nil)
        prune(now: now)

        var playingUtterance: TTSUtterance? = nil
        let curStateLower = (status.current?.state ?? status.state ?? "").lowercased()
        let isSynthesizing = (status.synthesizing ?? false)
            || (status.current?.synthesizing ?? false)
            || curStateLower == "synthesizing"
        let isActivelyPlaying = (status.playing ?? false) || curStateLower == "playing"
        let activePlay = isActivelyPlaying || isSynthesizing

        if activePlay, let cur = status.current, let botId = resolveBotId(from: cur), let text = cur.resolvedText {
            let effectiveAt = cur.audioStartedAt ?? cur.at ?? now
            let utt = TTSUtterance(
                botId: botId,
                text: text,
                source: cur.source ?? "tts",
                groupId: cur.groupId,
                chunkIndex: cur.chunkIndex,
                at: effectiveAt,
                audioStartedAt: cur.audioStartedAt,
                isPlaying: isActivelyPlaying || isSynthesizing,
                isSynthesizing: isSynthesizing && !isActivelyPlaying,
                isPushed: false,
                durationSec: cur.durationS
            )
            let key = utt.dedupKey
            if firstSeenAtByKey[key] == nil {
                firstSeenAtByKey[key] = now
            }
            // Anchor playback hard-TTL clock to actual audio start time once playback begins
            if isActivelyPlaying {
                if let reportedAudioStart = cur.audioStartedAt, abs(now - reportedAudioStart) <= 60.0 {
                    playbackStartedAtByKey[key] = reportedAudioStart
                } else if playbackStartedAtByKey[key] == nil {
                    playbackStartedAtByKey[key] = now
                }
            }
            hardTTLByKey[key] = max(hardTTLByKey[key] ?? 0.0, utt.effectiveHardTTLSec)

            if consumedKeys[key] == nil && !isKeyExpiredByHardTTL(key, now: now) {
                playingUtterance = utt
                storeCandidate(utt)
            } else {
                consumedKeys[key] = now
            }
        }

        if let recent = status.recent {
            for item in recent {
                guard let botId = resolveBotId(from: item),
                      let text = item.resolvedText else { continue }
                let itemAt = item.audioStartedAt ?? item.at ?? now
                if now - itemAt > Self.recentWindowSec * 2.0 { continue }
                let utt = TTSUtterance(
                    botId: botId,
                    text: text,
                    source: item.source ?? "tts",
                    groupId: item.groupId,
                    chunkIndex: item.chunkIndex,
                    at: itemAt,
                    audioStartedAt: item.audioStartedAt,
                    isPlaying: false,
                    isSynthesizing: false,
                    isPushed: false,
                    durationSec: item.durationS
                )
                if firstSeenAtByKey[utt.dedupKey] == nil {
                    firstSeenAtByKey[utt.dedupKey] = min(now, itemAt)
                }
                hardTTLByKey[utt.dedupKey] = max(hardTTLByKey[utt.dedupKey] ?? 0.0, utt.effectiveHardTTLSec)
                storeCandidate(utt)
            }
        }

        if let playingUtterance {
            currentPlaying = playingUtterance
            isPlayingAny = true
        } else if currentPlaying?.isPushed != true {
            currentPlaying = nil
            isPlayingAny = !pushedPlayingUntil.isEmpty
            for (botId, utt) in latestByBot where !utt.isPushed && (utt.isPlaying || utt.isSynthesizing) {
                latestByBot[botId] = TTSUtterance(
                    botId: utt.botId,
                    text: utt.text,
                    source: utt.source,
                    groupId: utt.groupId,
                    chunkIndex: utt.chunkIndex,
                    at: utt.at,
                    audioStartedAt: utt.audioStartedAt,
                    isPlaying: false,
                    isSynthesizing: false,
                    isPushed: false,
                    durationSec: utt.durationSec
                )
            }
        }
    }

    @discardableResult
    public func ingestBubble(
        botId rawBotId: String,
        text: String,
        source: String = "bubble",
        groupId: String? = nil,
        chunkIndex: Int? = nil,
        playing: Bool = false,
        durationSec: Double = 7.0,
        now: Double
    ) -> TTSUtterance? {
        guard let botId = StageStateMachine.normalizeEntityId(rawBotId) else { return nil }
        let clean = Self.normalizeDisplayText(text, wasPreview: false)
        guard !clean.isEmpty else { return nil }

        let gid = groupId ?? "bubble-\(botId)-\(Int(now * 1000))"
        let clampedDuration = StageConfig.clampBubbleDuration(durationSec)
        let utt = TTSUtterance(
            botId: botId,
            text: clean,
            source: source,
            groupId: gid,
            chunkIndex: chunkIndex,
            at: now,
            audioStartedAt: playing ? now : nil,
            isPlaying: playing,
            isSynthesizing: false,
            isPushed: true,
            durationSec: clampedDuration
        )
        if firstSeenAtByKey[utt.dedupKey] == nil {
            firstSeenAtByKey[utt.dedupKey] = now
        }
        hardTTLByKey[utt.dedupKey] = max(hardTTLByKey[utt.dedupKey] ?? 0.0, utt.effectiveHardTTLSec)
        latestByBot[botId] = utt
        if playing {
            playbackStartedAtByKey[utt.dedupKey] = playbackStartedAtByKey[utt.dedupKey] ?? now
            let maxEnd = min(now + max(0.5, clampedDuration), (firstSeenAt(for: utt.dedupKey) ?? now) + utt.effectiveHardTTLSec)
            if maxEnd > now {
                pushedPlayingUntil[botId] = maxEnd
                currentPlaying = utt
                isPlayingAny = true
            }
        } else {
            pushedPlayingUntil.removeValue(forKey: botId)
            if currentPlaying?.botId == botId && currentPlaying?.isPushed == true {
                currentPlaying = nil
            }
        }
        return utt
    }

    public func isPlaying(botId: String, now: Double) -> Bool {
        prune(now: now)
        if let cur = currentPlaying, cur.botId == botId, (cur.isPlaying || cur.isSynthesizing) {
            if consumedKeys[cur.dedupKey] == nil && !isKeyExpiredByHardTTL(cur.dedupKey, now: now) {
                return true
            }
        }
        if let until = pushedPlayingUntil[botId], now < until {
            return true
        }
        return false
    }

    public func bestUtterance(for botId: String, taskStartedAt: Double?, now: Double) -> TTSUtterance? {
        prune(now: now)
        if let cur = currentPlaying, cur.botId == botId,
           consumedKeys[cur.dedupKey] == nil,
           !isKeyExpiredByHardTTL(cur.dedupKey, now: now) {
            return cur
        }
        guard let candidate = latestByBot[botId] else { return nil }
        if consumedKeys[candidate.dedupKey] != nil {
            return nil
        }
        if isKeyExpiredByHardTTL(candidate.dedupKey, now: now) {
            return nil
        }
        if now - candidate.at > Self.recentWindowSec {
            return nil
        }
        if let started = taskStartedAt, candidate.at < started - 4.0 {
            return nil
        }
        return candidate
    }

    public func markConsumed(_ utterance: TTSUtterance, now: Double) {
        markConsumedKey(utterance.dedupKey, now: now)
    }

    public func markConsumedKey(_ key: String, now: Double) {
        consumedKeys[key] = now
        if currentPlaying?.dedupKey == key {
            currentPlaying = nil
            isPlayingAny = !pushedPlayingUntil.isEmpty
        }
    }

    public func clearAll() {
        currentPlaying = nil
        latestByBot.removeAll()
        pushedPlayingUntil.removeAll()
        isPlayingAny = false
    }

    private func resolveBotId(from item: TTSRawItem) -> String? {
        if let source = item.source?.lowercased(), source.hasPrefix("mcp:") {
            let suffix = String(source.dropFirst(4))
            if let fromSource = BotIdNormalizer.normalize(suffix) {
                return fromSource
            }
        }
        return StageStateMachine.normalizeEntityId(item.bot)
    }

    private func storeCandidate(_ candidate: TTSUtterance) {
        if let existing = latestByBot[candidate.botId] {
            if existing.isPushed && existing.at > candidate.at {
                return
            }
            if candidate.isPlaying || candidate.isSynthesizing {
                latestByBot[candidate.botId] = candidate
                return
            }
            if candidate.at + 0.5 < existing.at {
                return
            }
            if abs(candidate.at - existing.at) < 1.5 && existing.isBotMCP && !candidate.isBotMCP {
                return
            }
        }
        latestByBot[candidate.botId] = candidate
    }
}

// MARK: - Voice Mode, Safe Custom TTS Validation & Local Trust Binding (v0.5.0)

/// Simplified three-way voice mode exposed in the native Settings window.
/// Persisted in `StageConfig.unknownFields["voiceMode"]` while keeping legacy `ttsSpeakEnabled` synchronized.
public enum VoiceMode: String, Codable, Equatable, CaseIterable, Sendable {
    case off = "off"
    case system = "system"
    case custom = "custom"

    public static let storageKey = "voiceMode"

    /// Resolves the effective voice mode from config without presenting an empty "on" state
    /// when legacy configs enable `ttsSpeakEnabled` without any URL or command configured.
    public static func resolve(from config: StageConfig) -> VoiceMode {
        if case let .string(raw)? = config.unknownFields[storageKey],
           let stored = VoiceMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            switch stored {
            case .off:
                return .off
            case .system:
                return config.ttsSpeakEnabled ? .system : .off
            case .custom:
                return config.ttsSpeakEnabled ? .custom : .off
            }
        }
        guard config.ttsSpeakEnabled else { return .off }
        if config.ttsSpeakUrl != nil || config.ttsSpeakCommand != nil {
            return .custom
        }
        return .off
    }
}

public extension StageConfig {
    /// Returns a copy with `voiceMode` stored under `unknownFields["voiceMode"]` and `ttsSpeakEnabled` synchronized.
    /// Existing `ttsSpeakUrl` / `ttsSpeakCommand` values are preserved so toggling modes never discards them.
    func settingVoiceMode(_ mode: VoiceMode) -> StageConfig {
        var next = self
        next.unknownFields[VoiceMode.storageKey] = .string(mode.rawValue)
        next.ttsSpeakEnabled = (mode != .off)
        return next
    }

    var effectiveVoiceMode: VoiceMode {
        VoiceMode.resolve(from: self)
    }
}

/// Identifies why speech was requested. Untrusted events can never execute custom commands.
public enum TTSSpeechInvocationSource: String, Equatable, Sendable {
    case userClick = "user_click"
    case settingsPreview = "settings_preview"
    case untrustedEvent = "untrusted_event"

    public var mayExecuteConfirmedCommand: Bool {
        self == .userClick || self == .settingsPreview
    }
}

/// Centralized authorization gate for custom TTS command execution.
/// Dynamic verification always takes precedence over legacy static flags,
/// and untrusted events are unconditionally denied.
public enum TTSCommandAuthorization {
    public static func canExecute(
        command: ValidatedTTSCommand?,
        invocationSource: TTSSpeechInvocationSource = .userClick,
        trustValidator: ((String) -> Bool)?,
        legacyStaticConfirmed: Bool = false
    ) -> Bool {
        _ = legacyStaticConfirmed // Legacy static flags can never bypass live verification.
        guard invocationSource.mayExecuteConfirmedCommand,
              let command,
              case .success = TTSCommandValidator.validateCommand(command.rawTemplate),
              let trustValidator else {
            return false
        }
        return trustValidator(command.rawTemplate)
    }

    /// Creates a thread-safe live trust validator backed by `ConfigStore` and `TTSCommandTrustStoring`.
    /// Safe to invoke off the main thread right before executing a queued command.
    public static func makeLiveTrustValidator(
        configStore: ConfigStore,
        trustStore: TTSCommandTrustStoring
    ) -> @Sendable (String) -> Bool {
        { rawCommand in
            let load = configStore.loadResult()
            guard let storedCommand = load.config.ttsSpeakCommand,
                  storedCommand == rawCommand else {
                return false
            }
            return trustStore.isTrusted(command: rawCommand, configRevision: load.revision)
        }
    }
}

public enum TTSValidationError: Error, Equatable, Sendable {
    case empty
    case tooLong(max: Int)
    case controlCharacters
    case nonLoopbackOrInvalidURL
    case urlUserInfoForbidden
    case urlFragmentForbidden
    case shellMetacharacter(String)
    case unterminatedQuote
    case danglingEscape
    case invalidExecutableToken
    case forbiddenExecutable(String)
    case placeholderInExecutable
    case tooManyArguments(max: Int)

    public func message(language: StageLanguage) -> String {
        switch self {
        case .empty:
            return language == .zh ? "请输入本地地址或命令。" : "Enter a loopback URL or command."
        case .tooLong(let max):
            return language == .zh ? "内容过长（最多 \(max) 个字符）。" : "Input is too long (max \(max) characters)."
        case .controlCharacters:
            return language == .zh ? "不允许包含换行或控制字符。" : "Newlines and control characters are not allowed."
        case .nonLoopbackOrInvalidURL:
            return language == .zh
                ? "仅支持本机回环 http/https 地址（127.0.0.1 / localhost / ::1）。"
                : "Only loopback http/https URLs (127.0.0.1 / localhost / ::1) are allowed."
        case .urlUserInfoForbidden:
            return language == .zh ? "地址不能包含用户名或密码。" : "URLs must not include embedded credentials."
        case .urlFragmentForbidden:
            return language == .zh ? "地址不能包含 # 片段。" : "URLs must not include a # fragment."
        case .shellMetacharacter(let token):
            return language == .zh
                ? "禁止 shell 拼接或重定向符号（\(token)）。"
                : "Shell chaining or redirection (\(token)) is forbidden."
        case .unterminatedQuote:
            return language == .zh ? "命令引号未闭合。" : "Command has an unterminated quote."
        case .danglingEscape:
            return language == .zh ? "命令末尾有悬空转义符。" : "Command ends with a dangling escape."
        case .invalidExecutableToken:
            return language == .zh
                ? "可执行程序须为命令名或绝对路径，禁止相对路径。"
                : "Executable must be a bare command name or absolute path (no relative paths)."
        case .forbiddenExecutable(let name):
            return language == .zh
                ? "不允许直接调用解释器或包装器（\(name)）。"
                : "Shells, interpreters, and wrappers (\(name)) are forbidden."
        case .placeholderInExecutable:
            return language == .zh
                ? "可执行程序名不能包含占位符。"
                : "Executable path cannot contain placeholders."
        case .tooManyArguments(let max):
            return language == .zh ? "参数过多（最多 \(max) 个）。" : "Too many arguments (max \(max))."
        }
    }
}

public struct ValidatedTTSCommand: Equatable, Sendable {
    public let rawTemplate: String
    public let sha256: String
    public let executableToken: String
    public let argumentTemplates: [String]

    public init(
        rawTemplate: String,
        sha256: String,
        executableToken: String,
        argumentTemplates: [String]
    ) {
        self.rawTemplate = rawTemplate
        self.sha256 = sha256
        self.executableToken = executableToken
        self.argumentTemplates = argumentTemplates
    }

    /// Performs single-pass literal placeholder substitution inside already-split argv tokens.
    /// Substituted text is never re-tokenized and never passed through a shell.
    public func buildArguments(
        botId: String,
        text: String,
        language: String,
        emotion: String
    ) -> [String] {
        let safeBot = Self.stripControlChars(botId)
        let safeText = Self.stripControlChars(text)
        let safeLang = Self.stripControlChars(language)
        let safeEmotion = Self.stripControlChars(emotion)
        return argumentTemplates.map { token in
            Self.substitutePlaceholders(
                in: token,
                replacements: [
                    "{bot}": safeBot,
                    "{text}": safeText,
                    "{lang}": safeLang,
                    "{emotion}": safeEmotion
                ]
            )
        }
    }

    private static func stripControlChars(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F
        })
    }

    private static func substitutePlaceholders(
        in token: String,
        replacements: [String: String]
    ) -> String {
        var result = ""
        result.reserveCapacity(token.count)
        var idx = token.startIndex
        while idx < token.endIndex {
            var matched = false
            for (placeholder, value) in replacements {
                if token[idx...].hasPrefix(placeholder) {
                    result.append(value)
                    idx = token.index(idx, offsetBy: placeholder.count)
                    matched = true
                    break
                }
            }
            if !matched {
                result.append(token[idx])
                idx = token.index(after: idx)
            }
        }
        return result
    }
}

public enum TTSCustomTarget: Equatable, Sendable {
    case loopbackURL(URL)
    case command(ValidatedTTSCommand)
}

/// Validates custom TTS URLs and command templates strictly without invoking a shell.
public enum TTSCommandValidator {
    public static let maxInputLength: Int = 1024
    public static let maxArgumentCount: Int = 24
    public static let defaultExecutableSearchDirs: [String] = [
        "/usr/bin",
        "/bin",
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]

    public static let forbiddenExecutables: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "csh", "tcsh", "ksh", "ash",
        "env", "sudo", "su", "osascript", "eval", "exec", "xargs",
        "python", "python2", "python3", "perl", "ruby", "node", "deno", "bun",
        "php", "lua", "awk", "sed", "curl", "wget", "nc", "ncat", "socat", "ssh", "open"
    ]

    private static let forbiddenMetacharacters: [Character] = [
        "|", "&", ";", "<", ">", "`", "$", "(", ")"
    ]

    public static func classifyCustomInput(
        _ raw: String,
        allowNonLoopback: Bool = false
    ) -> Result<TTSCustomTarget, TTSValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.count <= maxInputLength else { return .failure(.tooLong(max: maxInputLength)) }
        if containsControlChars(trimmed) {
            return .failure(.controlCharacters)
        }

        if looksLikeURL(trimmed) {
            return validateURL(trimmed, allowNonLoopback: allowNonLoopback).map { .loopbackURL($0) }
        }
        return validateCommand(trimmed).map { .command($0) }
    }

    public static func validateURL(
        _ raw: String,
        allowNonLoopback: Bool = false
    ) -> Result<URL, TTSValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.count <= maxInputLength else { return .failure(.tooLong(max: maxInputLength)) }
        if containsControlChars(trimmed) {
            return .failure(.controlCharacters)
        }
        if trimmed.contains("\\") || trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) {
            return .failure(.nonLoopbackOrInvalidURL)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure(.nonLoopbackOrInvalidURL)
        }
        if components.user != nil || components.password != nil {
            return .failure(.urlUserInfoForbidden)
        }
        if components.fragment != nil {
            return .failure(.urlFragmentForbidden)
        }
        guard let validated = LoopbackURLValidator.validateTTSURL(trimmed, allowNonLoopback: allowNonLoopback) else {
            return .failure(.nonLoopbackOrInvalidURL)
        }
        return .success(validated)
    }

    public static func validateCommand(_ raw: String) -> Result<ValidatedTTSCommand, TTSValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.count <= maxInputLength else { return .failure(.tooLong(max: maxInputLength)) }
        if containsControlChars(trimmed) {
            return .failure(.controlCharacters)
        }

        for char in forbiddenMetacharacters where trimmed.contains(char) {
            return .failure(.shellMetacharacter(String(char)))
        }

        let tokens: [String]
        switch tokenizeNoShell(trimmed) {
        case .success(let parsed):
            tokens = parsed
        case .failure(let err):
            return .failure(err)
        }

        guard let execToken = tokens.first, !execToken.isEmpty else {
            return .failure(.empty)
        }
        let args = Array(tokens.dropFirst())
        guard args.count <= maxArgumentCount else {
            return .failure(.tooManyArguments(max: maxArgumentCount))
        }

        if execToken.contains("{") || execToken.contains("}") {
            return .failure(.placeholderInExecutable)
        }

        let isAbsolute = execToken.hasPrefix("/")
        let isTildePath = execToken.hasPrefix("~/")
        if execToken.contains("/") && !isAbsolute && !isTildePath {
            return .failure(.invalidExecutableToken)
        }
        if isAbsolute || isTildePath {
            let parts = execToken.split(separator: "/")
            if parts.contains("..") || parts.contains(".") {
                return .failure(.invalidExecutableToken)
            }
        } else if execToken == "." || execToken == ".." || execToken.hasPrefix("~") {
            return .failure(.invalidExecutableToken)
        }

        let execName = URL(fileURLWithPath: execToken).lastPathComponent.lowercased()
        if execName.isEmpty || forbiddenExecutables.contains(execName) {
            return .failure(.forbiddenExecutable(execName.isEmpty ? execToken : execName))
        }

        return .success(
            ValidatedTTSCommand(
                rawTemplate: trimmed,
                sha256: StageConfig.commandFingerprint(trimmed),
                executableToken: execToken,
                argumentTemplates: args
            )
        )
    }

    /// Resolves a validated executable token directly without invoking `/usr/bin/env`.
    public static func resolveExecutableURL(
        for executableToken: String,
        searchDirectories: [String] = defaultExecutableSearchDirs,
        fileExistsAndExecutable: (String) -> Bool = TTSCommandValidator.isExecutableRegularFile
    ) -> URL? {
        guard !executableToken.isEmpty else { return nil }
        if executableToken.hasPrefix("/") || executableToken.hasPrefix("~/") {
            let expanded = (executableToken as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return nil }
            let parts = expanded.split(separator: "/")
            guard !parts.contains("..") else { return nil }
            return fileExistsAndExecutable(expanded) ? URL(fileURLWithPath: expanded) : nil
        }
        guard !executableToken.contains("/") else { return nil }
        for dir in searchDirectories {
            let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                .appendingPathComponent(executableToken)
                .path
            if fileExistsAndExecutable(candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    public static func isExecutableRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    private static func looksLikeURL(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("http:") || lower.hasPrefix("https:")
            || lower.hasPrefix("file:") || lower.hasPrefix("ftp:")
            || lower.hasPrefix("javascript:") || lower.hasPrefix("data:") {
            return true
        }
        return raw.contains("://")
    }

    private static func containsControlChars(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v < 0x20 || v == 0x7F
        }
    }

    private static func tokenizeNoShell(_ input: String) -> Result<[String], TTSValidationError> {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var quote: Character? = nil
        var escaping = false

        for ch in input {
            if escaping {
                current.append(ch)
                inToken = true
                escaping = false
                continue
            }

            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                } else if activeQuote == "\"" && ch == "\\" {
                    escaping = true
                } else {
                    current.append(ch)
                }
                continue
            }

            if ch == "\\" {
                escaping = true
                inToken = true
            } else if ch == "'" || ch == "\"" {
                quote = ch
                inToken = true
            } else if ch.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
            } else {
                current.append(ch)
                inToken = true
            }
        }

        if escaping { return .failure(.danglingEscape) }
        if quote != nil { return .failure(.unterminatedQuote) }
        if inToken { tokens.append(current) }
        return .success(tokens)
    }
}

public enum TTSResponseSafety {
    public static let maxStatusResponseBytes: Int = 256 * 1024

    /// Ensures the final HTTP response URL did not drift away from the validated target host/scheme/port.
    public static func isAllowedFinalURL(
        _ responseURL: URL?,
        expectedURL: URL,
        allowNonLoopback: Bool
    ) -> Bool {
        guard let responseURL else { return true }
        guard let scheme = responseURL.scheme?.lowercased(),
              scheme == expectedURL.scheme?.lowercased(),
              let host = responseURL.host?.lowercased(),
              host == expectedURL.host?.lowercased(),
              responseURL.port == expectedURL.port else {
            return false
        }
        return LoopbackURLValidator.validateTTSURL(responseURL.absoluteString, allowNonLoopback: allowNonLoopback) != nil
    }
}

// MARK: - Local TTS Command Trust Receipt (Never Trusts config.json Self-Reported Hashes Alone)

/// Separate local receipt binding an explicitly user-confirmed TTS command SHA-256
/// to the exact `config.json` file revision displayed during confirmation.
public struct TTSCommandTrustRecord: Codable, Equatable, Sendable {
    public let commandSHA256: String
    public let configFileSHA256: String
    public let configFileInode: UInt64
    public let configFileDevice: UInt64
    public let configFileSize: Int64
    public let confirmedAtMs: Int64

    public init(
        commandSHA256: String,
        configFileSHA256: String,
        configFileInode: UInt64,
        configFileDevice: UInt64,
        configFileSize: Int64,
        confirmedAtMs: Int64
    ) {
        self.commandSHA256 = commandSHA256.lowercased()
        self.configFileSHA256 = configFileSHA256.lowercased()
        self.configFileInode = configFileInode
        self.configFileDevice = configFileDevice
        self.configFileSize = configFileSize
        self.confirmedAtMs = confirmedAtMs
    }

    public init(commandSHA256: String, configRevision: FileRevision, confirmedAtMs: Int64) {
        self.init(
            commandSHA256: commandSHA256,
            configFileSHA256: configRevision.sha256,
            configFileInode: configRevision.inode,
            configFileDevice: configRevision.device,
            configFileSize: configRevision.size,
            confirmedAtMs: confirmedAtMs
        )
    }

    /// Returns `true` strictly when the command template passes validation AND both the command digest
    /// and live `config.json` revision match the locally stored confirmation receipt.
    public func matches(command: String, configRevision: FileRevision?) -> Bool {
        guard let configRevision,
              case .success(let validated) = TTSCommandValidator.validateCommand(command) else {
            return false
        }
        return AuthTokenManager.constantTimeEqual(commandSHA256, validated.sha256.lowercased())
            && AuthTokenManager.constantTimeEqual(configFileSHA256, configRevision.sha256.lowercased())
            && configFileInode == configRevision.inode
            && configFileDevice == configRevision.device
            && configFileSize == configRevision.size
    }
}

public protocol TTSCommandTrustStoring: AnyObject, Sendable {
    func loadRecord() -> TTSCommandTrustRecord?
    func saveRecord(_ record: TTSCommandTrustRecord) throws
    func clearRecord() throws
}

public extension TTSCommandTrustStoring {
    func isTrusted(command: String?, configRevision: FileRevision?) -> Bool {
        guard let command, !command.isEmpty, let record = loadRecord() else {
            return false
        }
        return record.matches(command: command, configRevision: configRevision)
    }

    /// Rebinds the receipt revision strictly after an in-process app write that kept `command` unchanged.
    func rebindRevisionIfCommandUnchanged(
        previousRevision: FileRevision?,
        newRevision: FileRevision,
        command: String?,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) {
        guard let command,
              let record = loadRecord(),
              record.matches(command: command, configRevision: previousRevision) else {
            return
        }
        let rebound = TTSCommandTrustRecord(
            commandSHA256: record.commandSHA256,
            configRevision: newRevision,
            confirmedAtMs: record.confirmedAtMs > 0 ? record.confirmedAtMs : nowMs
        )
        try? saveRecord(rebound)
    }
}

public final class InMemoryTTSCommandTrustStore: TTSCommandTrustStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var record: TTSCommandTrustRecord?

    public init(initialRecord: TTSCommandTrustRecord? = nil) {
        self.record = initialRecord
    }

    public func loadRecord() -> TTSCommandTrustRecord? {
        lock.lock()
        defer { lock.unlock() }
        return record
    }

    public func saveRecord(_ record: TTSCommandTrustRecord) throws {
        lock.lock()
        self.record = record
        lock.unlock()
    }

    public func clearRecord() throws {
        lock.lock()
        self.record = nil
        lock.unlock()
    }
}

/// Private `0600` receipt store isolated from `config.json` (rejects symlinks, hardlinks, and writable perms).
public final class LocalTTSCommandTrustStore: TTSCommandTrustStoring, @unchecked Sendable {
    public static let relativeStatePath = ".local/share/orca-pet-stage/state/tts-command-trust.json"
    private static let maxBytes: Int = 16 * 1024

    public let fileURL: URL
    private let expectedUID: uid_t

    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relativeStatePath)
    }

    public init(fileURL: URL = LocalTTSCommandTrustStore.defaultFileURL, expectedUID: uid_t = getuid()) {
        self.fileURL = fileURL
        self.expectedUID = expectedUID
    }

    public func loadRecord() -> TTSCommandTrustRecord? {
        let dirURL = fileURL.deletingLastPathComponent()
        guard let dirFD = try? SecureConfigFileIO.openSecureParentDirectory(
            dirURL,
            createIfMissing: false,
            hardenTo0700: false,
            expectedUID: expectedUID
        ) else {
            return nil
        }
        defer { close(dirFD) }

        guard let outcome = try? SecureConfigFileIO.readSecureFile(
            dirFD: dirFD,
            fileName: fileURL.lastPathComponent,
            displayPath: fileURL.path,
            maxBytes: Self.maxBytes,
            hardenModeTo0600: false,
            expectedUID: expectedUID
        ) else {
            return nil
        }
        return try? JSONDecoder().decode(TTSCommandTrustRecord.self, from: outcome.data)
    }

    public func saveRecord(_ record: TTSCommandTrustRecord) throws {
        let data = try JSONEncoder().encode(record)
        let dirURL = fileURL.deletingLastPathComponent()
        guard let dirFD = try SecureConfigFileIO.openSecureParentDirectory(
            dirURL,
            createIfMissing: true,
            hardenTo0700: true,
            expectedUID: expectedUID
        ) else {
            throw ConfigStoreError.ioFailure(operation: "open_trust_dir", errnoCode: ENOENT)
        }
        defer { close(dirFD) }

        try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
            _ = try SecureConfigFileIO.atomicWritePrivateFile(
                dirFD: dirFD,
                fileName: fileURL.lastPathComponent,
                displayPath: fileURL.path,
                data: data,
                expectedUID: expectedUID
            )
        }
    }

    public func clearRecord() throws {
        let dirURL = fileURL.deletingLastPathComponent()
        guard let dirFD = try SecureConfigFileIO.openSecureParentDirectory(
            dirURL,
            createIfMissing: false,
            hardenTo0700: false,
            expectedUID: expectedUID
        ) else {
            return
        }
        defer { close(dirFD) }

        try SecureConfigFileIO.withDirectoryLock(dirFD: dirFD) {
            let fileName = fileURL.lastPathComponent
            var st = stat()
            let exists = fileName.withCString { cName in
                fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW) == 0
            }
            guard exists else { return }
            try SecureConfigFileIO.validateExistingTargetForReplace(
                dirFD: dirFD,
                fileName: fileName,
                displayPath: fileURL.path,
                expectedUID: expectedUID
            )
            let rc = fileName.withCString { cName in unlinkat(dirFD, cName, 0) }
            if rc != 0 && errno != ENOENT {
                throw ConfigStoreError.ioFailure(operation: "unlink_trust_record", errnoCode: errno)
            }
            _ = fsync(dirFD)
        }
    }
}

// MARK: - Pure Alert Sound Gate (Dedupe, Throttle & Single-Channel Mutual Exclusion)

public enum AlertCueKind: String, Equatable, Sendable {
    case asking
    case done
}

/// Pure gating state machine shared by `AlertSoundPlayer` and offline unit tests.
public final class AlertSoundGate: @unchecked Sendable {
    public let throttleIntervalSec: TimeInterval
    public let maxDedupeEntries: Int

    private var lastPlayedAt: [AlertCueKind: Date] = [:]
    private var seenDedupeKeys: Set<String> = []
    private var dedupeQueue: [String] = []
    public private(set) var activeCue: AlertCueKind?

    public init(throttleIntervalSec: TimeInterval = 1.0, maxDedupeEntries: Int = 128) {
        self.throttleIntervalSec = max(0.0, throttleIntervalSec)
        self.maxDedupeEntries = max(1, maxDedupeEntries)
    }

    /// Checks dedupe, throttle, and single-channel mutual exclusion without mutating state yet.
    public func canPlay(cue: AlertCueKind, dedupeKey: String, now: Date) -> Bool {
        if !dedupeKey.isEmpty && seenDedupeKeys.contains(dedupeKey) {
            return false
        }
        if let last = lastPlayedAt[cue] {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0.0 && elapsed < throttleIntervalSec {
                return false
            }
        }
        // Active `.asking` cue must never be cut off by `.done`.
        if activeCue == .asking && cue == .done {
            return false
        }
        return true
    }

    /// Records that playback actually started for `cue`.
    public func recordStarted(cue: AlertCueKind, dedupeKey: String, now: Date) {
        activeCue = cue
        lastPlayedAt[cue] = now
        guard !dedupeKey.isEmpty, !seenDedupeKeys.contains(dedupeKey) else { return }
        if dedupeQueue.count >= maxDedupeEntries {
            let evicted = dedupeQueue.removeFirst()
            seenDedupeKeys.remove(evicted)
        }
        dedupeQueue.append(dedupeKey)
        seenDedupeKeys.insert(dedupeKey)
    }

    public func markStopped() {
        activeCue = nil
    }

    public func reset() {
        activeCue = nil
        lastPlayedAt.removeAll()
        seenDedupeKeys.removeAll()
        dedupeQueue.removeAll()
    }
}

// MARK: - Optional TTS Status Polling Backoff

/// Lightweight stepped offline backoff policy for the optional external TTS `/status` endpoint.
/// Keeps idle polling at `850ms` and active/boosted polling at `450ms` when healthy, then backs
/// off across `2s -> 5s -> 10s` (capped) on consecutive failures until a poll succeeds or resets.
public struct TTSPollBackoffPolicy: Equatable, Sendable {
    public static let activeIntervalMs: Int = 450
    public static let idleIntervalMs: Int = 850
    public static let failureStepsMs: [Int] = [2_000, 5_000, 10_000]

    public private(set) var consecutiveFailures: Int

    public init(consecutiveFailures: Int = 0) {
        self.consecutiveFailures = max(0, consecutiveFailures)
    }

    public var isBackingOff: Bool {
        consecutiveFailures > 0
    }

    /// Records a failed `/status` poll and returns the next polling interval in milliseconds.
    @discardableResult
    public mutating func recordFailure() -> Int {
        let cap = Self.failureStepsMs.count
        if consecutiveFailures < cap {
            consecutiveFailures += 1
        }
        return intervalMs(isFastPolling: false)
    }

    /// Resets failure backoff immediately after a successful poll or explicit refresh/reset.
    public mutating func reset() {
        consecutiveFailures = 0
    }

    /// Returns the effective polling interval in milliseconds.
    /// Offline stepped backoff (`2s -> 5s -> 10s`) overrides fast polling until recovery or reset.
    public func intervalMs(isFastPolling: Bool) -> Int {
        if consecutiveFailures > 0 {
            let idx = min(consecutiveFailures - 1, Self.failureStepsMs.count - 1)
            return Self.failureStepsMs[idx]
        }
        return isFastPolling ? Self.activeIntervalMs : Self.idleIntervalMs
    }
}
