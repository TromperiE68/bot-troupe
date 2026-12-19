import Foundation

public enum AppearanceScope: String, Codable, Equatable, Sendable, CaseIterable {
    case engaged
    case focused
    case all

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "engaged", "recent", "recent_and_focused", "recent-and-focused":
            self = .engaged
        case "focused", "focused_only", "focused-only", "current":
            self = .focused
        case "all", "all_activity", "all-activity", "background":
            self = .all
        default:
            return nil
        }
    }
}

public enum DockEdge: String, Codable, Equatable, Sendable, CaseIterable {
    case auto = "auto"
    case bottomLeft = "bottom-left"
    case bottomRight = "bottom-right"
    case aboveComposer = "above-composer"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "smart":
            self = .auto
        case "bottom-left", "bottom_left", "left":
            self = .bottomLeft
        case "bottom-right", "bottom_right", "right":
            self = .bottomRight
        case "above-composer", "above_composer", "composer", "center":
            self = .aboveComposer
        default:
            return nil
        }
    }
}

public enum HostMode: String, Codable, Equatable, Sendable, CaseIterable {
    case hosts = "hosts"
    case orca = "orca"
    case standalone = "standalone"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hosts", "multi-host", "multi_host", "auto", "desktop-agents", "desktop_agents":
            self = .hosts
        case "orca", "orca-only", "orca_only":
            self = .orca
        case "standalone", "desktop", "always":
            self = .standalone
        default:
            return nil
        }
    }
}

public enum ConfigPatchSource: Equatable, Sendable {
    case localFile
    case httpAPI
}

public struct HTTPConfigPatchResult: Sendable {
    public let patch: StageConfigPatch
    public let rejectedFields: [String]

    public var hasRejections: Bool { !rejectedFields.isEmpty }
}

public struct StageConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var dutyBot: String?
    public var spriteScale: Double
    public var bubbleDurationSec: Double
    /// Explicit language override (`"en"` or `"zh"`). When `nil`, resolves automatically from system locale.
    public var languageOverride: StageLanguage?
    public var petsDirs: [String]
    public var botPets: [String: String]
    public var botColors: [String: String]
    public var statusMessages: StatusMessageBank
    public var ttsStatusUrl: String?
    public var ttsSpeakUrl: String?
    public var ttsSpeakCommand: String?
    public var allowNonLoopbackTts: Bool
    public var ttsSpeakEnabled: Bool
    public var ttsSpeakEmotion: String
    public var clickCooldownSec: Double
    public var clickPhrases: [String]?
    public var botClickPhrases: [String: [String]]
    public var trackAllWorkspaces: Bool
    /// When `true`, all discovered bots in `~/.orca/bots/*/bot.json` roam on screen as interactive desktop pets.
    public var showDiscoveredBots: Bool
    /// Controls which bots may appear automatically on stage (`all` by default).
    public var appearanceScope: AppearanceScope
    /// Rolling engagement window (seconds) for `engaged` scope (default 600s = 10 min).
    public var engagedWindowSec: Double
    /// Maximum number of concurrent non-resident pets on stage (default 3).
    public var maxConcurrentPets: Int
    /// Smart edge docking mode (`auto`, `bottom-left`, `bottom-right`, `above-composer`).
    public var dockEdge: DockEdge
    /// Default bottom safety margin (pt) above Orca's bottom edge when using `above-composer` / narrow windows.
    public var bottomSafeInset: Double
    /// Horizontal roam radius (pt) around a user-dropped home anchor.
    public var roamRadiusPt: Double
    /// Desktop host tracking mode (`hosts`, `orca`, `standalone`).
    public var hostMode: HostMode
    /// Additional user-configured desktop host bundle IDs or app names (local `config.json` only).
    public var customHostApps: [String]
    /// Snap pets dragged to the left/right screen edge into half-body peek mode.
    public var edgePeekEnabled: Bool
    /// Hide pets when a non-host foreground window enters fullscreen on the same display.
    public var hideInFullscreen: Bool
    /// Temporarily pass clicks through hovered pets while holding Option alone.
    public var optionPassthroughEnabled: Bool
    /// Play a light native tap chime when a bot enters `asking` state.
    public var askingSoundEnabled: Bool
    /// Play a soft native double chime when a bot finishes a task (off by default to avoid competing with TTS).
    public var doneSoundEnabled: Bool
    /// Show cross-bot handoff/collab animations, links, and facing choreography.
    public var interactionEffectsEnabled: Bool
    /// Optional read-only listener for CrossPet state files (local `config.json` only).
    public var crosspetBridgeEnabled: Bool
    /// CrossPet state directory path (local `config.json` only; validated non-symlink directory).
    public var crosspetStateDir: String

    public static let defaultPetsDirs: [String] = [
        "~/.config/orca-pet-stage/pets"
    ]
    public static let defaultCrosspetStateDir: String = "/tmp/crosspet"

    enum CodingKeys: String, CodingKey {
        case enabled
        case dutyBot
        case spriteScale
        case bubbleDurationSec
        case languageOverride
        case petsDirs
        case botPets
        case botColors
        case statusMessages
        case ttsStatusUrl
        case ttsSpeakUrl
        case ttsSpeakCommand
        case allowNonLoopbackTts
        case ttsSpeakEnabled
        case ttsSpeakEmotion
        case clickCooldownSec
        case clickPhrases
        case botClickPhrases
        case trackAllWorkspaces
        case showDiscoveredBots
        case appearanceScope
        case engagedWindowSec
        case maxConcurrentPets
        case dockEdge
        case bottomSafeInset
        case roamRadiusPt
        case hostMode
        case customHostApps
        case edgePeekEnabled
        case hideInFullscreen
        case optionPassthroughEnabled
        case askingSoundEnabled
        case doneSoundEnabled
        case interactionEffectsEnabled
        case crosspetBridgeEnabled
        case crosspetStateDir
    }

    public var language: StageLanguage {
        languageOverride ?? StageLanguage.systemPreferred()
    }

    public static let `default` = StageConfig(
        enabled: true,
        dutyBot: nil,
        spriteScale: 1.0,
        bubbleDurationSec: 7.0,
        languageOverride: nil,
        petsDirs: defaultPetsDirs,
        botPets: [:],
        botColors: [:],
        statusMessages: .empty,
        ttsStatusUrl: nil,
        ttsSpeakUrl: nil,
        ttsSpeakCommand: nil,
        allowNonLoopbackTts: false,
        ttsSpeakEnabled: true,
        ttsSpeakEmotion: "neutral",
        clickCooldownSec: 3.5,
        clickPhrases: nil,
        botClickPhrases: [:],
        trackAllWorkspaces: false,
        showDiscoveredBots: false,
        appearanceScope: .all,
        engagedWindowSec: 600.0,
        maxConcurrentPets: 3,
        dockEdge: .auto,
        bottomSafeInset: 156.0,
        roamRadiusPt: 75.0,
        hostMode: .hosts,
        customHostApps: [],
        edgePeekEnabled: true,
        hideInFullscreen: true,
        optionPassthroughEnabled: true,
        askingSoundEnabled: true,
        doneSoundEnabled: false,
        interactionEffectsEnabled: true,
        crosspetBridgeEnabled: false,
        crosspetStateDir: defaultCrosspetStateDir
    )

    public init(
        enabled: Bool = true,
        dutyBot: String? = nil,
        spriteScale: Double = 1.0,
        bubbleDurationSec: Double = 7.0,
        languageOverride: StageLanguage? = nil,
        language: StageLanguage? = nil,
        petsDirs: [String] = StageConfig.defaultPetsDirs,
        botPets: [String: String] = [:],
        botColors: [String: String] = [:],
        statusMessages: StatusMessageBank = .empty,
        ttsStatusUrl: String? = nil,
        ttsSpeakUrl: String? = nil,
        ttsSpeakCommand: String? = nil,
        allowNonLoopbackTts: Bool = false,
        ttsSpeakEnabled: Bool = true,
        ttsSpeakEmotion: String = "neutral",
        clickCooldownSec: Double = 3.5,
        clickPhrases: [String]? = nil,
        botClickPhrases: [String: [String]] = [:],
        trackAllWorkspaces: Bool = false,
        showDiscoveredBots: Bool = false,
        appearanceScope: AppearanceScope = .all,
        engagedWindowSec: Double = 600.0,
        maxConcurrentPets: Int = 3,
        dockEdge: DockEdge = .auto,
        bottomSafeInset: Double = 156.0,
        roamRadiusPt: Double = 75.0,
        hostMode: HostMode = .hosts,
        customHostApps: [String] = [],
        edgePeekEnabled: Bool = true,
        hideInFullscreen: Bool = true,
        optionPassthroughEnabled: Bool = true,
        askingSoundEnabled: Bool = true,
        doneSoundEnabled: Bool = false,
        interactionEffectsEnabled: Bool = true,
        crosspetBridgeEnabled: Bool = false,
        crosspetStateDir: String = StageConfig.defaultCrosspetStateDir
    ) {
        self.enabled = enabled
        self.dutyBot = BotIdNormalizer.normalize(dutyBot)
        self.spriteScale = Self.clampScale(spriteScale)
        self.bubbleDurationSec = Self.clampBubbleDuration(bubbleDurationSec)
        self.languageOverride = languageOverride ?? language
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
        let trimmedStatus = ttsStatusUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsStatusUrl = (trimmedStatus?.isEmpty == false) ? trimmedStatus : nil
        let trimmedSpeak = ttsSpeakUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsSpeakUrl = (trimmedSpeak?.isEmpty == false) ? trimmedSpeak : nil
        let trimmedCmd = ttsSpeakCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsSpeakCommand = (trimmedCmd?.isEmpty == false) ? trimmedCmd : nil
        self.allowNonLoopbackTts = allowNonLoopbackTts
        self.ttsSpeakEnabled = ttsSpeakEnabled
        let trimmedEmotion = ttsSpeakEmotion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ttsSpeakEmotion = trimmedEmotion.isEmpty ? "neutral" : trimmedEmotion
        self.clickCooldownSec = Self.clampClickCooldown(clickCooldownSec)
        self.clickPhrases = Self.cleanPhraseList(clickPhrases)

        var normalizedBotPhrases: [String: [String]] = [:]
        for (rawBot, phrases) in botClickPhrases {
            guard let botId = BotIdNormalizer.normalize(rawBot),
                  let cleaned = Self.cleanPhraseList(phrases) else { continue }
            normalizedBotPhrases[botId] = cleaned
        }
        self.botClickPhrases = normalizedBotPhrases

        self.trackAllWorkspaces = trackAllWorkspaces
        self.showDiscoveredBots = showDiscoveredBots
        self.appearanceScope = appearanceScope
        self.engagedWindowSec = Self.clampEngagedWindowSec(engagedWindowSec)
        self.maxConcurrentPets = Self.clampMaxConcurrentPets(maxConcurrentPets)
        self.dockEdge = dockEdge
        self.bottomSafeInset = Self.clampBottomSafeInset(bottomSafeInset)
        self.roamRadiusPt = Self.clampRoamRadius(roamRadiusPt)
        self.hostMode = hostMode
        self.customHostApps = Self.cleanHostAppList(customHostApps)
        self.edgePeekEnabled = edgePeekEnabled
        self.hideInFullscreen = hideInFullscreen
        self.optionPassthroughEnabled = optionPassthroughEnabled
        self.askingSoundEnabled = askingSoundEnabled
        self.doneSoundEnabled = doneSoundEnabled
        self.interactionEffectsEnabled = interactionEffectsEnabled
        self.crosspetBridgeEnabled = crosspetBridgeEnabled
        let trimmedCrosspetDir = crosspetStateDir.trimmingCharacters(in: .whitespacesAndNewlines)
        self.crosspetStateDir = trimmedCrosspetDir.isEmpty ? Self.defaultCrosspetStateDir : trimmedCrosspetDir
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StageConfig.default
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled,
            dutyBot: try c.decodeIfPresent(String.self, forKey: .dutyBot),
            spriteScale: try c.decodeIfPresent(Double.self, forKey: .spriteScale) ?? d.spriteScale,
            bubbleDurationSec: try c.decodeIfPresent(Double.self, forKey: .bubbleDurationSec) ?? d.bubbleDurationSec,
            languageOverride: try c.decodeIfPresent(StageLanguage.self, forKey: .languageOverride),
            petsDirs: try c.decodeIfPresent([String].self, forKey: .petsDirs) ?? d.petsDirs,
            botPets: try c.decodeIfPresent([String: String].self, forKey: .botPets) ?? d.botPets,
            botColors: try c.decodeIfPresent([String: String].self, forKey: .botColors) ?? d.botColors,
            statusMessages: try c.decodeIfPresent(StatusMessageBank.self, forKey: .statusMessages) ?? d.statusMessages,
            ttsStatusUrl: try c.decodeIfPresent(String.self, forKey: .ttsStatusUrl),
            ttsSpeakUrl: try c.decodeIfPresent(String.self, forKey: .ttsSpeakUrl),
            ttsSpeakCommand: try c.decodeIfPresent(String.self, forKey: .ttsSpeakCommand),
            allowNonLoopbackTts: try c.decodeIfPresent(Bool.self, forKey: .allowNonLoopbackTts) ?? d.allowNonLoopbackTts,
            ttsSpeakEnabled: try c.decodeIfPresent(Bool.self, forKey: .ttsSpeakEnabled) ?? d.ttsSpeakEnabled,
            ttsSpeakEmotion: try c.decodeIfPresent(String.self, forKey: .ttsSpeakEmotion) ?? d.ttsSpeakEmotion,
            clickCooldownSec: try c.decodeIfPresent(Double.self, forKey: .clickCooldownSec) ?? d.clickCooldownSec,
            clickPhrases: try c.decodeIfPresent([String].self, forKey: .clickPhrases),
            botClickPhrases: try c.decodeIfPresent([String: [String]].self, forKey: .botClickPhrases) ?? d.botClickPhrases,
            trackAllWorkspaces: try c.decodeIfPresent(Bool.self, forKey: .trackAllWorkspaces) ?? d.trackAllWorkspaces,
            showDiscoveredBots: try c.decodeIfPresent(Bool.self, forKey: .showDiscoveredBots) ?? d.showDiscoveredBots,
            appearanceScope: try c.decodeIfPresent(AppearanceScope.self, forKey: .appearanceScope) ?? d.appearanceScope,
            engagedWindowSec: try c.decodeIfPresent(Double.self, forKey: .engagedWindowSec) ?? d.engagedWindowSec,
            maxConcurrentPets: try c.decodeIfPresent(Int.self, forKey: .maxConcurrentPets) ?? d.maxConcurrentPets,
            dockEdge: try c.decodeIfPresent(DockEdge.self, forKey: .dockEdge) ?? d.dockEdge,
            bottomSafeInset: try c.decodeIfPresent(Double.self, forKey: .bottomSafeInset) ?? d.bottomSafeInset,
            roamRadiusPt: try c.decodeIfPresent(Double.self, forKey: .roamRadiusPt) ?? d.roamRadiusPt,
            hostMode: try c.decodeIfPresent(HostMode.self, forKey: .hostMode) ?? d.hostMode,
            customHostApps: try c.decodeIfPresent([String].self, forKey: .customHostApps) ?? d.customHostApps,
            edgePeekEnabled: try c.decodeIfPresent(Bool.self, forKey: .edgePeekEnabled) ?? d.edgePeekEnabled,
            hideInFullscreen: try c.decodeIfPresent(Bool.self, forKey: .hideInFullscreen) ?? d.hideInFullscreen,
            optionPassthroughEnabled: try c.decodeIfPresent(Bool.self, forKey: .optionPassthroughEnabled) ?? d.optionPassthroughEnabled,
            askingSoundEnabled: try c.decodeIfPresent(Bool.self, forKey: .askingSoundEnabled) ?? d.askingSoundEnabled,
            doneSoundEnabled: try c.decodeIfPresent(Bool.self, forKey: .doneSoundEnabled) ?? d.doneSoundEnabled,
            interactionEffectsEnabled: try c.decodeIfPresent(Bool.self, forKey: .interactionEffectsEnabled) ?? d.interactionEffectsEnabled,
            crosspetBridgeEnabled: try c.decodeIfPresent(Bool.self, forKey: .crosspetBridgeEnabled) ?? d.crosspetBridgeEnabled,
            crosspetStateDir: try c.decodeIfPresent(String.self, forKey: .crosspetStateDir) ?? d.crosspetStateDir
        )
    }

    public static func cleanHostAppList(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public static func cleanPhraseList(_ list: [String]?) -> [String]? {
        guard let list else { return nil }
        let cleaned = list
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func clampScale(_ value: Double) -> Double {
        min(max(value, 0.5), 2.0)
    }

    public static func clampBubbleDuration(_ value: Double) -> Double {
        min(max(value, 3.0), 15.0)
    }

    public static func clampClickCooldown(_ value: Double) -> Double {
        min(max(value, 0.5), 15.0)
    }

    public static func clampBottomSafeInset(_ value: Double) -> Double {
        min(max(value, 0.0), 320.0)
    }

    public static func clampRoamRadius(_ value: Double) -> Double {
        min(max(value, 24.0), 240.0)
    }

    public static func clampEngagedWindowSec(_ value: Double) -> Double {
        min(max(value, 30.0), 7200.0)
    }

    public static func clampMaxConcurrentPets(_ value: Int) -> Int {
        min(max(value, 1), 20)
    }

    public func effectiveTTSStatusURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsStatusUrl
    }

    public func effectiveTTSSpeakURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_SPEAK_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsSpeakUrl
    }

    public func effectiveTTSSpeakCommand(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let env = environment["ORCA_PET_STAGE_TTS_SPEAK_COMMAND"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return ttsSpeakCommand
    }

    public func jsonObject(sanitized: Bool = false) -> [String: Any] {
        let outPetsDirs = sanitized ? petsDirs.map { PathRedactor.redact($0) } : petsDirs
        let outBotPets: [String: String] = sanitized
            ? botPets.mapValues { val in
                if val.hasPrefix("/") || val.hasPrefix("~") {
                    return PathRedactor.redact(val)
                }
                return val
            }
            : botPets
        let outSpeakCmd: Any = sanitized ? NSNull() : (ttsSpeakCommand as Any? ?? NSNull())
        let outStatusUrl: Any = {
            if sanitized { return ttsStatusUrl != nil ? "[configured]" : NSNull() }
            if let url = ttsStatusUrl { return url }
            return NSNull()
        }()
        let outSpeakUrl: Any = {
            if sanitized { return ttsSpeakUrl != nil ? "[configured]" : NSNull() }
            if let url = ttsSpeakUrl { return url }
            return NSNull()
        }()

        return [
            "enabled": enabled,
            "duty_bot": dutyBot as Any? ?? NSNull(),
            "dutyBot": dutyBot as Any? ?? NSNull(),
            "sprite_scale": spriteScale,
            "spriteScale": spriteScale,
            "bubble_duration_sec": bubbleDurationSec,
            "bubbleDurationSec": bubbleDurationSec,
            "language": language.rawValue,
            "language_override": languageOverride?.rawValue as Any? ?? NSNull(),
            "languageOverride": languageOverride?.rawValue as Any? ?? NSNull(),
            "pets_dirs": outPetsDirs,
            "petsDirs": outPetsDirs,
            "bot_pets": outBotPets,
            "botPets": outBotPets,
            "bot_colors": botColors,
            "botColors": botColors,
            "status_messages": statusMessages.jsonObject(),
            "statusMessages": statusMessages.jsonObject(),
            "tts_status_url": outStatusUrl,
            "ttsStatusUrl": outStatusUrl,
            "tts_speak_url": outSpeakUrl,
            "ttsSpeakUrl": outSpeakUrl,
            "tts_speak_command": outSpeakCmd,
            "ttsSpeakCommand": outSpeakCmd,
            "tts_speak_command_configured": ttsSpeakCommand != nil,
            "allow_non_loopback_tts": allowNonLoopbackTts,
            "allowNonLoopbackTts": allowNonLoopbackTts,
            "tts_speak_enabled": ttsSpeakEnabled,
            "ttsSpeakEnabled": ttsSpeakEnabled,
            "tts_speak_emotion": ttsSpeakEmotion,
            "ttsSpeakEmotion": ttsSpeakEmotion,
            "click_cooldown_sec": clickCooldownSec,
            "clickCooldownSec": clickCooldownSec,
            "click_phrases": clickPhrases as Any? ?? NSNull(),
            "clickPhrases": clickPhrases as Any? ?? NSNull(),
            "bot_click_phrases": botClickPhrases,
            "botClickPhrases": botClickPhrases,
            "track_all_workspaces": trackAllWorkspaces,
            "trackAllWorkspaces": trackAllWorkspaces,
            "show_discovered_bots": showDiscoveredBots,
            "showDiscoveredBots": showDiscoveredBots,
            "appearance_scope": appearanceScope.rawValue,
            "appearanceScope": appearanceScope.rawValue,
            "engaged_window_sec": engagedWindowSec,
            "engagedWindowSec": engagedWindowSec,
            "max_concurrent_pets": maxConcurrentPets,
            "maxConcurrentPets": maxConcurrentPets,
            "dock_edge": dockEdge.rawValue,
            "dockEdge": dockEdge.rawValue,
            "bottom_safe_inset": bottomSafeInset,
            "bottomSafeInset": bottomSafeInset,
            "roam_radius_pt": roamRadiusPt,
            "roamRadiusPt": roamRadiusPt,
            "host_mode": hostMode.rawValue,
            "hostMode": hostMode.rawValue,
            "custom_host_apps": sanitized ? customHostApps.map { ($0.hasPrefix("/") || $0.hasPrefix("~")) ? PathRedactor.redact($0) : $0 } : customHostApps,
            "customHostApps": sanitized ? customHostApps.map { ($0.hasPrefix("/") || $0.hasPrefix("~")) ? PathRedactor.redact($0) : $0 } : customHostApps,
            "edge_peek_enabled": edgePeekEnabled,
            "edgePeekEnabled": edgePeekEnabled,
            "hide_in_fullscreen": hideInFullscreen,
            "hideInFullscreen": hideInFullscreen,
            "option_passthrough_enabled": optionPassthroughEnabled,
            "optionPassthroughEnabled": optionPassthroughEnabled,
            "asking_sound_enabled": askingSoundEnabled,
            "askingSoundEnabled": askingSoundEnabled,
            "done_sound_enabled": doneSoundEnabled,
            "doneSoundEnabled": doneSoundEnabled,
            "interaction_effects_enabled": interactionEffectsEnabled,
            "interactionEffectsEnabled": interactionEffectsEnabled,
            "crosspet_bridge_enabled": crosspetBridgeEnabled,
            "crosspetBridgeEnabled": crosspetBridgeEnabled,
            "crosspet_state_dir": sanitized ? PathRedactor.redact(crosspetStateDir) : crosspetStateDir,
            "crosspetStateDir": sanitized ? PathRedactor.redact(crosspetStateDir) : crosspetStateDir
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
    public var languageOverride: OptionalPatch<StageLanguage>
    public var petsDirs: [String]?
    public var botPetsUpdates: [String: String?]?
    public var botColorsUpdates: [String: String?]?
    public var statusMessages: StatusMessageBank?
    public var ttsStatusUrl: OptionalPatch<String>
    public var ttsSpeakUrl: OptionalPatch<String>
    public var ttsSpeakCommand: OptionalPatch<String>
    public var allowNonLoopbackTts: Bool?
    public var ttsSpeakEnabled: Bool?
    public var ttsSpeakEmotion: String?
    public var clickCooldownSec: Double?
    public var clickPhrases: OptionalPatch<[String]>
    public var botClickPhrasesUpdates: [String: [String]?]?
    public var trackAllWorkspaces: Bool?
    public var showDiscoveredBots: Bool?
    public var appearanceScope: AppearanceScope?
    public var engagedWindowSec: Double?
    public var maxConcurrentPets: Int?
    public var dockEdge: DockEdge?
    public var bottomSafeInset: Double?
    public var roamRadiusPt: Double?
    public var hostMode: HostMode?
    public var customHostApps: [String]?
    public var edgePeekEnabled: Bool?
    public var hideInFullscreen: Bool?
    public var optionPassthroughEnabled: Bool?
    public var askingSoundEnabled: Bool?
    public var doneSoundEnabled: Bool?
    public var interactionEffectsEnabled: Bool?
    public var crosspetBridgeEnabled: Bool?
    public var crosspetStateDir: String?

    public init(
        enabled: Bool? = nil,
        dutyBot: OptionalPatch<String> = .unchanged,
        spriteScale: Double? = nil,
        bubbleDurationSec: Double? = nil,
        languageOverride: OptionalPatch<StageLanguage> = .unchanged,
        petsDirs: [String]? = nil,
        botPetsUpdates: [String: String?]? = nil,
        botColorsUpdates: [String: String?]? = nil,
        statusMessages: StatusMessageBank? = nil,
        ttsStatusUrl: OptionalPatch<String> = .unchanged,
        ttsSpeakUrl: OptionalPatch<String> = .unchanged,
        ttsSpeakCommand: OptionalPatch<String> = .unchanged,
        allowNonLoopbackTts: Bool? = nil,
        ttsSpeakEnabled: Bool? = nil,
        ttsSpeakEmotion: String? = nil,
        clickCooldownSec: Double? = nil,
        clickPhrases: OptionalPatch<[String]> = .unchanged,
        botClickPhrasesUpdates: [String: [String]?]? = nil,
        trackAllWorkspaces: Bool? = nil,
        showDiscoveredBots: Bool? = nil,
        appearanceScope: AppearanceScope? = nil,
        engagedWindowSec: Double? = nil,
        maxConcurrentPets: Int? = nil,
        dockEdge: DockEdge? = nil,
        bottomSafeInset: Double? = nil,
        roamRadiusPt: Double? = nil,
        hostMode: HostMode? = nil,
        customHostApps: [String]? = nil,
        edgePeekEnabled: Bool? = nil,
        hideInFullscreen: Bool? = nil,
        optionPassthroughEnabled: Bool? = nil,
        askingSoundEnabled: Bool? = nil,
        doneSoundEnabled: Bool? = nil,
        interactionEffectsEnabled: Bool? = nil,
        crosspetBridgeEnabled: Bool? = nil,
        crosspetStateDir: String? = nil
    ) {
        self.enabled = enabled
        self.dutyBot = dutyBot
        self.spriteScale = spriteScale
        self.bubbleDurationSec = bubbleDurationSec
        self.languageOverride = languageOverride
        self.petsDirs = petsDirs
        self.botPetsUpdates = botPetsUpdates
        self.botColorsUpdates = botColorsUpdates
        self.statusMessages = statusMessages
        self.ttsStatusUrl = ttsStatusUrl
        self.ttsSpeakUrl = ttsSpeakUrl
        self.ttsSpeakCommand = ttsSpeakCommand
        self.allowNonLoopbackTts = allowNonLoopbackTts
        self.ttsSpeakEnabled = ttsSpeakEnabled
        self.ttsSpeakEmotion = ttsSpeakEmotion
        self.clickCooldownSec = clickCooldownSec
        self.clickPhrases = clickPhrases
        self.botClickPhrasesUpdates = botClickPhrasesUpdates
        self.trackAllWorkspaces = trackAllWorkspaces
        self.showDiscoveredBots = showDiscoveredBots
        self.appearanceScope = appearanceScope
        self.engagedWindowSec = engagedWindowSec
        self.maxConcurrentPets = maxConcurrentPets
        self.dockEdge = dockEdge
        self.bottomSafeInset = bottomSafeInset
        self.roamRadiusPt = roamRadiusPt
        self.hostMode = hostMode
        self.customHostApps = customHostApps
        self.edgePeekEnabled = edgePeekEnabled
        self.hideInFullscreen = hideInFullscreen
        self.optionPassthroughEnabled = optionPassthroughEnabled
        self.askingSoundEnabled = askingSoundEnabled
        self.doneSoundEnabled = doneSoundEnabled
        self.interactionEffectsEnabled = interactionEffectsEnabled
        self.crosspetBridgeEnabled = crosspetBridgeEnabled
        self.crosspetStateDir = crosspetStateDir
    }

    public static let privilegedHTTPKeys: Set<String> = [
        "tts_status_url", "ttsStatusUrl",
        "tts_speak_url", "ttsSpeakUrl",
        "tts_speak_command", "ttsSpeakCommand",
        "pets_dirs", "petsDirs",
        "allow_non_loopback_tts", "allowNonLoopbackTts",
        "custom_host_apps", "customHostApps",
        "crosspet_bridge_enabled", "crosspetBridgeEnabled",
        "crosspet_state_dir", "crosspetStateDir"
    ]

    /// Strict parser for HTTP `POST /config`: rejects privileged local-only fields and arbitrary filesystem paths in `botPets`.
    public static func fromHTTPJSONObject(
        _ obj: [String: Any],
        allowedPackIds: Set<String>
    ) -> HTTPConfigPatchResult {
        var rejected: [String] = []
        for key in privilegedHTTPKeys where obj.keys.contains(key) {
            rejected.append(key)
        }

        // Validate botPets values when coming over HTTP: only discovered pack IDs, "__procedural__", or auto/null
        var sanitizedObj = obj
        if let rawBotPets = (obj["bot_pets"] ?? obj["botPets"]) as? [String: Any] {
            var allowedUpdates: [String: Any] = [:]
            for (rawBot, rawVal) in rawBotPets {
                if rawVal is NSNull {
                    allowedUpdates[rawBot] = rawVal
                } else if let str = rawVal as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = trimmed.lowercased()
                    if trimmed.isEmpty || lower == "__auto__" || lower == "auto" || lower == PetResolver.proceduralPackToken {
                        allowedUpdates[rawBot] = trimmed
                    } else if !trimmed.contains("/") && !trimmed.contains("\\") && !trimmed.hasPrefix("~") && allowedPackIds.contains(lower) {
                        allowedUpdates[rawBot] = trimmed
                    } else {
                        rejected.append("botPets.\(rawBot)")
                    }
                }
            }
            sanitizedObj.removeValue(forKey: "bot_pets")
            sanitizedObj["botPets"] = allowedUpdates
        }

        for key in privilegedHTTPKeys {
            sanitizedObj.removeValue(forKey: key)
        }

        let patch = fromJSONObject(sanitizedObj)
        return HTTPConfigPatchResult(patch: patch, rejectedFields: rejected.sorted())
    }

    public static func fromJSONObject(_ obj: [String: Any]) -> StageConfigPatch {
        var patch = StageConfigPatch()
        if let enabled = JSONTypeHelper.bool(obj["enabled"]) {
            patch.enabled = enabled
        }
        if obj.keys.contains("duty_bot") || obj.keys.contains("dutyBot") {
            let raw = obj["duty_bot"] ?? obj["dutyBot"]
            if raw == nil || raw is NSNull {
                patch.dutyBot = .set(nil)
            } else if let str = raw as? String {
                patch.dutyBot = .set(BotIdNormalizer.normalize(str))
            }
        }
        if let scale = JSONTypeHelper.double(obj["sprite_scale"] ?? obj["spriteScale"]) {
            patch.spriteScale = scale
        }
        if let dur = JSONTypeHelper.double(obj["bubble_duration_sec"] ?? obj["bubbleDurationSec"]) {
            patch.bubbleDurationSec = dur
        }

        // Prefer explicit `language_override` / `languageOverride` over `language` to prevent round-trip lock-in
        if obj.keys.contains("language_override") || obj.keys.contains("languageOverride") {
            let raw = obj["language_override"] ?? obj["languageOverride"]
            if raw == nil || raw is NSNull {
                patch.languageOverride = .set(nil)
            } else if let lang = raw as? String {
                let lower = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.isEmpty || lower == "auto" || lower == "system" {
                    patch.languageOverride = .set(nil)
                } else {
                    patch.languageOverride = .set(StageLanguage(fuzzy: lower))
                }
            }
        } else if obj.keys.contains("language") {
            let raw = obj["language"]
            if raw == nil || raw is NSNull {
                patch.languageOverride = .set(nil)
            } else if let lang = raw as? String {
                let lower = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.isEmpty || lower == "auto" || lower == "system" {
                    patch.languageOverride = .set(nil)
                } else {
                    patch.languageOverride = .set(StageLanguage(fuzzy: lower))
                }
            }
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
        if obj.keys.contains("tts_speak_url") || obj.keys.contains("ttsSpeakUrl") {
            let raw = obj["tts_speak_url"] ?? obj["ttsSpeakUrl"]
            if raw == nil || raw is NSNull {
                patch.ttsSpeakUrl = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsSpeakUrl = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if obj.keys.contains("tts_speak_command") || obj.keys.contains("ttsSpeakCommand") {
            let raw = obj["tts_speak_command"] ?? obj["ttsSpeakCommand"]
            if raw == nil || raw is NSNull {
                patch.ttsSpeakCommand = .set(nil)
            } else if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                patch.ttsSpeakCommand = .set(trimmed.isEmpty ? nil : trimmed)
            }
        }
        if let allowNonLoopback = JSONTypeHelper.bool(obj["allow_non_loopback_tts"] ?? obj["allowNonLoopbackTts"]) {
            patch.allowNonLoopbackTts = allowNonLoopback
        }
        if let speakEnabled = JSONTypeHelper.bool(obj["tts_speak_enabled"] ?? obj["ttsSpeakEnabled"]) {
            patch.ttsSpeakEnabled = speakEnabled
        }
        if let emotion = (obj["tts_speak_emotion"] ?? obj["ttsSpeakEmotion"]) as? String {
            let trimmed = emotion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                patch.ttsSpeakEmotion = trimmed
            }
        }
        if let cd = JSONTypeHelper.double(obj["click_cooldown_sec"] ?? obj["clickCooldownSec"]) {
            patch.clickCooldownSec = cd
        }
        if obj.keys.contains("click_phrases") || obj.keys.contains("clickPhrases") {
            let raw = obj["click_phrases"] ?? obj["clickPhrases"]
            if raw == nil || raw is NSNull {
                patch.clickPhrases = .set(nil)
            } else if let arr = raw as? [String] {
                patch.clickPhrases = .set(StageConfig.cleanPhraseList(arr))
            }
        }
        if let rawBotPhrases = (obj["bot_click_phrases"] ?? obj["botClickPhrases"]) as? [String: Any] {
            var updates: [String: [String]?] = [:]
            for (rawBot, rawVal) in rawBotPhrases {
                guard let botId = BotIdNormalizer.normalize(rawBot) else { continue }
                if rawVal is NSNull {
                    updates.updateValue(nil, forKey: botId)
                } else if let arr = rawVal as? [String] {
                    updates.updateValue(StageConfig.cleanPhraseList(arr), forKey: botId)
                }
            }
            patch.botClickPhrasesUpdates = updates
        }
        if let trackAll = JSONTypeHelper.bool(obj["track_all_workspaces"] ?? obj["trackAllWorkspaces"]) {
            patch.trackAllWorkspaces = trackAll
        }
        if let showDiscovered = JSONTypeHelper.bool(obj["show_discovered_bots"] ?? obj["showDiscoveredBots"]) {
            patch.showDiscoveredBots = showDiscovered
        }
        if let rawScope = (obj["appearance_scope"] ?? obj["appearanceScope"]) as? String,
           let parsedScope = AppearanceScope(fuzzy: rawScope) {
            patch.appearanceScope = parsedScope
        }
        if let engagedWin = JSONTypeHelper.double(obj["engaged_window_sec"] ?? obj["engagedWindowSec"]) {
            patch.engagedWindowSec = engagedWin
        }
        if let maxPets = JSONTypeHelper.int(obj["max_concurrent_pets"] ?? obj["maxConcurrentPets"]) {
            patch.maxConcurrentPets = maxPets
        }
        if let rawDock = (obj["dock_edge"] ?? obj["dockEdge"]) as? String,
           let parsedDock = DockEdge(fuzzy: rawDock) {
            patch.dockEdge = parsedDock
        }
        if let inset = JSONTypeHelper.double(obj["bottom_safe_inset"] ?? obj["bottomSafeInset"]) {
            patch.bottomSafeInset = inset
        }
        if let radius = JSONTypeHelper.double(obj["roam_radius_pt"] ?? obj["roamRadiusPt"]) {
            patch.roamRadiusPt = radius
        }
        if let rawHostMode = (obj["host_mode"] ?? obj["hostMode"]) as? String,
           let parsedHostMode = HostMode(fuzzy: rawHostMode) {
            patch.hostMode = parsedHostMode
        }
        if let apps = (obj["custom_host_apps"] ?? obj["customHostApps"]) as? [String] {
            patch.customHostApps = StageConfig.cleanHostAppList(apps)
        }
        if let val = JSONTypeHelper.bool(obj["edge_peek_enabled"] ?? obj["edgePeekEnabled"]) {
            patch.edgePeekEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["hide_in_fullscreen"] ?? obj["hideInFullscreen"]) {
            patch.hideInFullscreen = val
        }
        if let val = JSONTypeHelper.bool(obj["option_passthrough_enabled"] ?? obj["optionPassthroughEnabled"]) {
            patch.optionPassthroughEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["asking_sound_enabled"] ?? obj["askingSoundEnabled"]) {
            patch.askingSoundEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["done_sound_enabled"] ?? obj["doneSoundEnabled"]) {
            patch.doneSoundEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["interaction_effects_enabled"] ?? obj["interactionEffectsEnabled"]) {
            patch.interactionEffectsEnabled = val
        }
        if let val = JSONTypeHelper.bool(obj["crosspet_bridge_enabled"] ?? obj["crosspetBridgeEnabled"]) {
            patch.crosspetBridgeEnabled = val
        }
        if let rawDir = (obj["crosspet_state_dir"] ?? obj["crosspetStateDir"]) as? String {
            let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                patch.crosspetStateDir = trimmed
            }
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
        switch languageOverride {
        case .unchanged: break
        case .set(let lang): next.languageOverride = lang
        }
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
        switch ttsSpeakUrl {
        case .unchanged: break
        case .set(let url): next.ttsSpeakUrl = url
        }
        switch ttsSpeakCommand {
        case .unchanged: break
        case .set(let cmd): next.ttsSpeakCommand = cmd
        }
        if let allowNonLoopbackTts { next.allowNonLoopbackTts = allowNonLoopbackTts }
        if let ttsSpeakEnabled { next.ttsSpeakEnabled = ttsSpeakEnabled }
        if let ttsSpeakEmotion { next.ttsSpeakEmotion = ttsSpeakEmotion }
        if let clickCooldownSec { next.clickCooldownSec = StageConfig.clampClickCooldown(clickCooldownSec) }
        switch clickPhrases {
        case .unchanged: break
        case .set(let list): next.clickPhrases = StageConfig.cleanPhraseList(list)
        }
        if let botClickPhrasesUpdates {
            for (botId, phrasesOpt) in botClickPhrasesUpdates {
                if let cleaned = StageConfig.cleanPhraseList(phrasesOpt) {
                    next.botClickPhrases[botId] = cleaned
                } else {
                    next.botClickPhrases.removeValue(forKey: botId)
                }
            }
        }
        if let trackAllWorkspaces { next.trackAllWorkspaces = trackAllWorkspaces }
        if let showDiscoveredBots { next.showDiscoveredBots = showDiscoveredBots }
        if let appearanceScope { next.appearanceScope = appearanceScope }
        if let engagedWindowSec { next.engagedWindowSec = StageConfig.clampEngagedWindowSec(engagedWindowSec) }
        if let maxConcurrentPets { next.maxConcurrentPets = StageConfig.clampMaxConcurrentPets(maxConcurrentPets) }
        if let dockEdge { next.dockEdge = dockEdge }
        if let bottomSafeInset { next.bottomSafeInset = StageConfig.clampBottomSafeInset(bottomSafeInset) }
        if let roamRadiusPt { next.roamRadiusPt = StageConfig.clampRoamRadius(roamRadiusPt) }
        if let hostMode { next.hostMode = hostMode }
        if let customHostApps { next.customHostApps = StageConfig.cleanHostAppList(customHostApps) }
        if let edgePeekEnabled { next.edgePeekEnabled = edgePeekEnabled }
        if let hideInFullscreen { next.hideInFullscreen = hideInFullscreen }
        if let optionPassthroughEnabled { next.optionPassthroughEnabled = optionPassthroughEnabled }
        if let askingSoundEnabled { next.askingSoundEnabled = askingSoundEnabled }
        if let doneSoundEnabled { next.doneSoundEnabled = doneSoundEnabled }
        if let interactionEffectsEnabled { next.interactionEffectsEnabled = interactionEffectsEnabled }
        if let crosspetBridgeEnabled { next.crosspetBridgeEnabled = crosspetBridgeEnabled }
        if let crosspetStateDir {
            let trimmed = crosspetStateDir.trimmingCharacters(in: .whitespacesAndNewlines)
            next.crosspetStateDir = trimmed.isEmpty ? StageConfig.defaultCrosspetStateDir : trimmed
        }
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
        FilePermissions.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        FilePermissions.hardenExistingFile(fileURL)
        let patch = StageConfigPatch.fromJSONObject(raw)
        return patch.apply(to: .default)
    }

    public func save(_ config: StageConfig) {
        var payload: [String: Any] = [
            "enabled": config.enabled,
            "dutyBot": config.dutyBot as Any? ?? NSNull(),
            "spriteScale": config.spriteScale,
            "bubbleDurationSec": config.bubbleDurationSec,
            "language": config.languageOverride?.rawValue ?? "auto",
            "petsDirs": config.petsDirs,
            "botPets": config.botPets,
            "botColors": config.botColors,
            "statusMessages": config.statusMessages.jsonObject(),
            "ttsStatusUrl": config.ttsStatusUrl as Any? ?? NSNull(),
            "ttsSpeakUrl": config.ttsSpeakUrl as Any? ?? NSNull(),
            "ttsSpeakCommand": config.ttsSpeakCommand as Any? ?? NSNull(),
            "allowNonLoopbackTts": config.allowNonLoopbackTts,
            "ttsSpeakEnabled": config.ttsSpeakEnabled,
            "ttsSpeakEmotion": config.ttsSpeakEmotion,
            "clickCooldownSec": config.clickCooldownSec,
            "botClickPhrases": config.botClickPhrases,
            "trackAllWorkspaces": config.trackAllWorkspaces,
            "showDiscoveredBots": config.showDiscoveredBots,
            "appearanceScope": config.appearanceScope.rawValue,
            "engagedWindowSec": config.engagedWindowSec,
            "maxConcurrentPets": config.maxConcurrentPets,
            "dockEdge": config.dockEdge.rawValue,
            "bottomSafeInset": config.bottomSafeInset,
            "roamRadiusPt": config.roamRadiusPt,
            "hostMode": config.hostMode.rawValue,
            "customHostApps": config.customHostApps,
            "edgePeekEnabled": config.edgePeekEnabled,
            "hideInFullscreen": config.hideInFullscreen,
            "optionPassthroughEnabled": config.optionPassthroughEnabled,
            "askingSoundEnabled": config.askingSoundEnabled,
            "doneSoundEnabled": config.doneSoundEnabled,
            "interactionEffectsEnabled": config.interactionEffectsEnabled,
            "crosspetBridgeEnabled": config.crosspetBridgeEnabled,
            "crosspetStateDir": config.crosspetStateDir
        ]
        if let phrases = config.clickPhrases {
            payload["clickPhrases"] = phrases
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            _ = FilePermissions.writePrivateFile(data, to: fileURL)
        }
    }
}
