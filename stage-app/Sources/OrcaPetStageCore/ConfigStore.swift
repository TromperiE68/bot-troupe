import Foundation

public struct StageConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var dutyBot: String?
    public var spriteScale: Double
    public var bubbleDurationSec: Double
    public var language: StageLanguage
    public var petsDirs: [String]
    public var botPets: [String: String]
    public var botColors: [String: String]
    public var statusMessages: StatusMessageBank
    public var ttsStatusUrl: String?
    public var trackAllWorkspaces: Bool

    public static let defaultPetsDirs: [String] = [
        "~/.config/orca-pet-stage/pets"
    ]

    public static let `default` = StageConfig(
        enabled: true,
        dutyBot: nil,
        spriteScale: 1.0,
        bubbleDurationSec: 7.0,
        language: .en,
        petsDirs: defaultPetsDirs,
        botPets: [:],
        botColors: [:],
        statusMessages: .empty,
        ttsStatusUrl: nil,
        trackAllWorkspaces: false
    )

    public init(
        enabled: Bool = true,
        dutyBot: String? = nil,
        spriteScale: Double = 1.0,
        bubbleDurationSec: Double = 7.0,
        language: StageLanguage = .en,
        petsDirs: [String] = StageConfig.defaultPetsDirs,
        botPets: [String: String] = [:],
        botColors: [String: String] = [:],
        statusMessages: StatusMessageBank = .empty,
        ttsStatusUrl: String? = nil,
        trackAllWorkspaces: Bool = false
    ) {
        self.enabled = enabled
        self.dutyBot = BotIdNormalizer.normalize(dutyBot)
        self.spriteScale = Self.clampScale(spriteScale)
        self.bubbleDurationSec = Self.clampBubbleDuration(bubbleDurationSec)
        self.language = language
        self.petsDirs = petsDirs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var normalizedPets: [String: String] = [:]
        for (rawBot, rawPet) in botPets {
            guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
            let trimmedPet = rawPet.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPet.isEmpty {
                normalizedPets[botId] = trimmedPet
            }
        }
        self.botPets = normalizedPets

        var normalizedColors: [String: String] = [:]
        for (rawBot, rawHex) in botColors {
            guard let botId = BotIdNormalizer.normalize(rawBot),
                  let rgb = BotRGB(hexString: rawHex) else { continue }
            normalizedColors[botId] = rgb.hexString
        }
        self.botColors = normalizedColors

        self.statusMessages = statusMessages
        let trimmedURL = ttsStatusUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsStatusUrl = (trimmedURL?.isEmpty == false) ? trimmedURL : nil
        self.trackAllWorkspaces = trackAllWorkspaces
    }

    public static func clampScale(_ value: Double) -> Double {
        min(max(value, 0.5), 2.0)
    }

    public static func clampBubbleDuration(_ value: Double) -> Double {
        min(max(value, 3.0), 15.0)
    }

    public func effectiveTTSStatusURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsStatusUrl
    }

    public func jsonObject() -> [String: Any] {
        [
            "enabled": enabled,
            "duty_bot": dutyBot as Any? ?? NSNull(),
            "dutyBot": dutyBot as Any? ?? NSNull(),
            "sprite_scale": spriteScale,
            "spriteScale": spriteScale,
            "bubble_duration_sec": bubbleDurationSec,
            "bubbleDurationSec": bubbleDurationSec,
            "language": language.rawValue,
            "pets_dirs": petsDirs,
            "petsDirs": petsDirs,
            "bot_pets": botPets,
            "botPets": botPets,
            "bot_colors": botColors,
            "botColors": botColors,
            "status_messages": statusMessages.jsonObject(),
            "statusMessages": statusMessages.jsonObject(),
            "tts_status_url": ttsStatusUrl as Any? ?? NSNull(),
            "ttsStatusUrl": ttsStatusUrl as Any? ?? NSNull(),
            "track_all_workspaces": trackAllWorkspaces,
            "trackAllWorkspaces": trackAllWorkspaces
        ]
    }
}

public enum OptionalPatch<T: Sendable>: Sendable {
    case unchanged
    case set(T?)
}

public struct StageConfigPatch: Sendable {
    public var enabled: Bool?
    public var dutyBot: OptionalPatch<String>
    public var spriteScale: Double?
    public var bubbleDurationSec: Double?
    public var language: StageLanguage?
    public var petsDirs: [String]?
    public var botPetsUpdates: [String: String?]?
    public var botColorsUpdates: [String: String?]?
    public var statusMessages: StatusMessageBank?
    public var ttsStatusUrl: OptionalPatch<String>
    public var trackAllWorkspaces: Bool?

    public init(
        enabled: Bool? = nil,
        dutyBot: OptionalPatch<String> = .unchanged,
        spriteScale: Double? = nil,
        bubbleDurationSec: Double? = nil,
        language: StageLanguage? = nil,
        petsDirs: [String]? = nil,
        botPetsUpdates: [String: String?]? = nil,
        botColorsUpdates: [String: String?]? = nil,
        statusMessages: StatusMessageBank? = nil,
        ttsStatusUrl: OptionalPatch<String> = .unchanged,
        trackAllWorkspaces: Bool? = nil
    ) {
        self.enabled = enabled
        self.dutyBot = dutyBot
        self.spriteScale = spriteScale
        self.bubbleDurationSec = bubbleDurationSec
        self.language = language
        self.petsDirs = petsDirs
        self.botPetsUpdates = botPetsUpdates
        self.botColorsUpdates = botColorsUpdates
        self.statusMessages = statusMessages
        self.ttsStatusUrl = ttsStatusUrl
        self.trackAllWorkspaces = trackAllWorkspaces
    }

    public static func fromJSONObject(_ obj: [String: Any]) -> StageConfigPatch {
        var patch = StageConfigPatch()
        if let enabled = obj["enabled"] as? Bool {
            patch.enabled = enabled
        }
        if obj.keys.contains("duty_bot") || obj.keys.contains("dutyBot") {
            let raw = obj["duty_bot"] ?? obj["dutyBot"]
            if raw == nil || raw is NSNull {
                patch.dutyBot = .set(nil)
            } else if let str = raw as? String {
                let normalized = BotIdNormalizer.normalize(str)
                patch.dutyBot = .set(normalized)
            }
        }
        if let scale = (obj["sprite_scale"] ?? obj["spriteScale"]) as? NSNumber {
            patch.spriteScale = scale.doubleValue
        }
        if let dur = (obj["bubble_duration_sec"] ?? obj["bubbleDurationSec"]) as? NSNumber {
            patch.bubbleDurationSec = dur.doubleValue
        }
        if let lang = obj["language"] as? String {
            patch.language = StageLanguage(fuzzy: lang)
        }
        if let dirs = (obj["pets_dirs"] ?? obj["petsDirs"]) as? [String] {
            patch.petsDirs = dirs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let rawBotPets = (obj["bot_pets"] ?? obj["botPets"]) as? [String: Any] {
            var updates: [String: String?] = [:]
            for (rawBot, rawVal) in rawBotPets {
                guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed == "__auto__" || trimmed.lowercased() == "auto" {
                        updates.updateValue(nil, forKey: botId)
                    } else {
                        updates.updateValue(trimmed, forKey: botId)
                    }
                }
            }
            patch.botPetsUpdates = updates
        }
        if let rawBotColors = (obj["bot_colors"] ?? obj["botColors"]) as? [String: Any] {
            var updates: [String: String?] = [:]
            for (rawBot, rawVal) in rawBotColors {
                guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        updates.updateValue(nil, forKey: botId)
                    } else if let rgb = BotRGB(hexString: trimmed) {
                        updates.updateValue(rgb.hexString, forKey: botId)
                    }
                }
            }
            patch.botColorsUpdates = updates
        }
        if let rawMessages = (obj["status_messages"] ?? obj["statusMessages"]) as? [String: Any] {
            patch.statusMessages = StatusMessageBank.fromJSONObject(rawMessages)
        }
        if obj.keys.contains("tts_status_url") || obj.keys.contains("ttsStatusUrl") {
            let raw = obj["tts_status_url"] ?? obj["ttsStatusUrl"]
            if raw == nil || raw is NSNull {
                patch.ttsStatusUrl = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsStatusUrl = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if let trackAll = (obj["track_all_workspaces"] ?? obj["trackAllWorkspaces"]) as? Bool {
            patch.trackAllWorkspaces = trackAll
        }
        return patch
    }

    public func apply(to config: StageConfig) -> StageConfig {
        var next = config
        if let enabled { next.enabled = enabled }
        switch dutyBot {
        case .unchanged: break
        case .set(let botId): next.dutyBot = BotIdNormalizer.normalize(botId)
        }
        if let spriteScale { next.spriteScale = StageConfig.clampScale(spriteScale) }
        if let bubbleDurationSec { next.bubbleDurationSec = StageConfig.clampBubbleDuration(bubbleDurationSec) }
        if let language { next.language = language }
        if let petsDirs { next.petsDirs = petsDirs }
        if let botPetsUpdates {
            for (botId, petOpt) in botPetsUpdates {
                if let pet = petOpt, !pet.isEmpty {
                    next.botPets[botId] = pet
                } else {
                    next.botPets.removeValue(forKey: botId)
                }
            }
        }
        if let botColorsUpdates {
            for (botId, colorOpt) in botColorsUpdates {
                if let hex = colorOpt, let rgb = BotRGB(hexString: hex) {
                    next.botColors[botId] = rgb.hexString
                } else {
                    next.botColors.removeValue(forKey: botId)
                }
            }
        }
        if let statusMessages { next.statusMessages = statusMessages }
        switch ttsStatusUrl {
        case .unchanged: break
        case .set(let url): next.ttsStatusUrl = url
        }
        if let trackAllWorkspaces { next.trackAllWorkspaces = trackAllWorkspaces }
        return next
    }
}

public final class ConfigStore: @unchecked Sendable {
    public let fileURL: URL

    public static var defaultFileURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["ORCA_PET_STAGE_CONFIG_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        if let path = env["ORCA_PET_STAGE_CONFIG"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/orca-pet-stage/config.json")
    }

    public init(fileURL: URL = ConfigStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func load() -> StageConfig {
        guard let data = try? Data(contentsOf: fileURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .default
        }
        let patch = StageConfigPatch.fromJSONObject(raw)
        return patch.apply(to: .default)
    }

    public func save(_ config: StageConfig) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "enabled": config.enabled,
            "dutyBot": config.dutyBot as Any? ?? NSNull(),
            "spriteScale": config.spriteScale,
            "bubbleDurationSec": config.bubbleDurationSec,
            "language": config.language.rawValue,
            "petsDirs": config.petsDirs,
            "botPets": config.botPets,
            "botColors": config.botColors,
            "statusMessages": config.statusMessages.jsonObject(),
            "ttsStatusUrl": config.ttsStatusUrl as Any? ?? NSNull(),
            "trackAllWorkspaces": config.trackAllWorkspaces
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
