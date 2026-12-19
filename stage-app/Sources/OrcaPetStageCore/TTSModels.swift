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
        self.botId = BotIdNormalizer.normalize(botId) ?? botId.lowercased()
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
        guard let botId = BotIdNormalizer.normalize(rawBotId) else { return nil }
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
        return BotIdNormalizer.normalize(item.bot)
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
