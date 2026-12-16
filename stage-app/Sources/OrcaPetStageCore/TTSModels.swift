import Foundation

public struct TTSUtterance: Equatable, Sendable {
    public let botId: String
    public let text: String
    public let source: String
    public let groupId: String?
    public let at: Double
    public let isPlaying: Bool
    public let isPushed: Bool
    public let durationSec: Double?

    public var isBotMCP: Bool {
        source.lowercased().hasPrefix("mcp:")
    }

    public var dedupKey: String {
        if let groupId, !groupId.isEmpty {
            return "\(botId)|\(groupId)"
        }
        let roundedAt = Int(at.rounded())
        return "\(botId)|\(roundedAt)|\(text.prefix(40))"
    }

    public init(
        botId: String,
        text: String,
        source: String,
        groupId: String?,
        at: Double,
        isPlaying: Bool,
        isPushed: Bool = false,
        durationSec: Double? = nil
    ) {
        self.botId = BotIdNormalizer.normalize(botId) ?? botId.lowercased()
        self.text = text
        self.source = source
        self.groupId = groupId
        self.at = at
        self.isPlaying = isPlaying
        self.isPushed = isPushed
        self.durationSec = durationSec
    }

    public func jsonObject() -> [String: Any] {
        [
            "bot": botId,
            "text": text,
            "source": source,
            "group_id": groupId as Any? ?? NSNull(),
            "at": at,
            "is_playing": isPlaying,
            "is_pushed": isPushed
        ]
    }
}

public struct TTSRawItem: Decodable, Sendable {
    public let bot: String?
    public let text: String?
    public let textPreview: String?
    public let source: String?
    public let groupId: String?
    public let at: Double?

    enum CodingKeys: String, CodingKey {
        case bot
        case text
        case textPreview = "text_preview"
        case source
        case groupId = "group_id"
        case at
    }

    public init(
        bot: String?,
        text: String? = nil,
        textPreview: String? = nil,
        source: String? = nil,
        groupId: String? = nil,
        at: Double? = nil
    ) {
        self.bot = bot
        self.text = text
        self.textPreview = textPreview
        self.source = source
        self.groupId = groupId
        self.at = at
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
    public let current: TTSRawItem?
    public let recent: [TTSRawItem]?

    public init(
        status: String? = "ok",
        playing: Bool? = false,
        synthesizing: Bool? = false,
        current: TTSRawItem? = nil,
        recent: [TTSRawItem]? = []
    ) {
        self.status = status
        self.playing = playing
        self.synthesizing = synthesizing
        self.current = current
        self.recent = recent
    }
}

public final class TTSMatcher: @unchecked Sendable {
    public static let recentWindowSec: Double = 35.0
    public static let maxBubbleChars: Int = 96

    public private(set) var daemonOnline: Bool = false
    public private(set) var isPlayingAny: Bool = false
    public private(set) var currentPlaying: TTSUtterance?
    public private(set) var latestByBot: [String: TTSUtterance] = [:]

    private var pushedPlayingUntil: [String: Double] = [:]
    private var consumedKeys: [String: Double] = [:]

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

        // If it came from a truncated text_preview without ending punctuation, append a graceful ellipsis
        if wasPreview && chars.count >= 48 {
            let last = chars.last!
            let terminalChars = Set<Character>(["。", "！", "？", "!", "?", ".", "…", "”", "」", "）", ")", "～", "~"])
            if !terminalChars.contains(last) {
                return collapsed + "…"
            }
        }
        return collapsed
    }

    public func markOffline() {
        daemonOnline = false
        isPlayingAny = !pushedPlayingUntil.isEmpty
        if currentPlaying?.isPushed != true {
            currentPlaying = nil
        }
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
                    at: existing.at,
                    isPlaying: false,
                    isPushed: true,
                    durationSec: existing.durationSec
                )
            }
            if currentPlaying?.botId == botId && currentPlaying?.isPushed == true {
                currentPlaying = nil
            }
        }
        if currentPlaying == nil {
            isPlayingAny = !pushedPlayingUntil.isEmpty
        }
        consumedKeys = consumedKeys.filter { now - $0.value < 600.0 }
    }

    public func ingest(status: TTSStatusPayload, now: Double) {
        daemonOnline = (status.status == "ok" || status.status == nil)
        prune(now: now)

        var playingUtterance: TTSUtterance? = nil
        let activePlay = (status.playing ?? false) || (status.synthesizing ?? false)

        if activePlay, let cur = status.current, let botId = resolveBotId(from: cur), let text = cur.resolvedText {
            let utt = TTSUtterance(
                botId: botId,
                text: text,
                source: cur.source ?? "tts",
                groupId: cur.groupId,
                at: cur.at ?? now,
                isPlaying: true,
                isPushed: false
            )
            playingUtterance = utt
            storeCandidate(utt)
        }

        if let recent = status.recent {
            for item in recent {
                guard let botId = resolveBotId(from: item),
                      let text = item.resolvedText else { continue }
                let itemAt = item.at ?? now
                if now - itemAt > Self.recentWindowSec * 2.0 { continue }
                let utt = TTSUtterance(
                    botId: botId,
                    text: text,
                    source: item.source ?? "tts",
                    groupId: item.groupId,
                    at: itemAt,
                    isPlaying: false,
                    isPushed: false
                )
                storeCandidate(utt)
            }
        }

        if let playingUtterance {
            currentPlaying = playingUtterance
            isPlayingAny = true
        } else if currentPlaying?.isPushed != true {
            currentPlaying = nil
            isPlayingAny = !pushedPlayingUntil.isEmpty
        }
    }

    @discardableResult
    public func ingestBubble(
        botId rawBotId: String,
        text: String,
        source: String = "bubble",
        groupId: String? = nil,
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
            at: now,
            isPlaying: playing,
            isPushed: true,
            durationSec: clampedDuration
        )
        latestByBot[botId] = utt
        if playing {
            pushedPlayingUntil[botId] = now + max(0.5, clampedDuration)
            currentPlaying = utt
            isPlayingAny = true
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
        if let cur = currentPlaying, cur.botId == botId, cur.isPlaying {
            return true
        }
        if let until = pushedPlayingUntil[botId], now < until {
            return true
        }
        return false
    }

    public func bestUtterance(for botId: String, taskStartedAt: Double?, now: Double) -> TTSUtterance? {
        prune(now: now)
        if let cur = currentPlaying, cur.botId == botId {
            return cur
        }
        guard let candidate = latestByBot[botId] else { return nil }
        if consumedKeys[candidate.dedupKey] != nil {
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
        consumedKeys[utterance.dedupKey] = now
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
            if candidate.isPlaying {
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
